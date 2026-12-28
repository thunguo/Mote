//! Bounded video delivery. Every instance belongs to just one connection.
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

use mote_proto::VideoFramePacket;
use tokio::sync::mpsc;
use tracing::{debug, warn};

use crate::MoteError;
use crate::framing::is_newer_gop;

pub(crate) const VIDEO_CAPACITY: usize = 6;
/// Apply only to an in-progress write. An idle screen can stay quiet indefinitely.
pub(crate) const WRITE_LIMIT: Duration = Duration::from_secs(6);

/// Cumulative transport counters. Written means accepted by QUIC, not displayed.
#[derive(Default, Debug, Clone, Copy, PartialEq, Eq)]
pub struct VideoSendStats {
    pub enqueued: u64,
    pub written: u64,
    pub keyframes_written: u64,
    pub queue_drops: u64,
    pub dependency_drops: u64,
    pub write_errors: u64,
    pub write_timeouts: u64,
    pub waiting_for_keyframe: bool,
}

#[derive(Default)]
pub(crate) struct VideoDelivery {
    needs_keyframe: AtomicBool,
    enqueued: AtomicU64,
    written: AtomicU64,
    keyframes_written: AtomicU64,
    queue_drops: AtomicU64,
    dependency_drops: AtomicU64,
    write_errors: AtomicU64,
    write_timeouts: AtomicU64,
}

impl VideoDelivery {
    pub fn snapshot(&self) -> VideoSendStats {
        VideoSendStats {
            enqueued: self.enqueued.load(Ordering::Relaxed),
            written: self.written.load(Ordering::Relaxed),
            keyframes_written: self.keyframes_written.load(Ordering::Relaxed),
            queue_drops: self.queue_drops.load(Ordering::Relaxed),
            dependency_drops: self.dependency_drops.load(Ordering::Relaxed),
            write_errors: self.write_errors.load(Ordering::Relaxed),
            write_timeouts: self.write_timeouts.load(Ordering::Relaxed),
            waiting_for_keyframe: self.needs_keyframe(),
        }
    }

    pub fn needs_keyframe(&self) -> bool {
        self.needs_keyframe.load(Ordering::Acquire)
    }

    pub fn enqueue(
        &self,
        tx: &mpsc::Sender<VideoFramePacket>,
        packet: VideoFramePacket,
    ) -> Result<(), MoteError> {
        let key = packet.header.is_keyframe;
        if tx.is_closed() {
            return Err(MoteError::NotConnected);
        }
        if !key && self.needs_keyframe() {
            self.dependency_drops.fetch_add(1, Ordering::Relaxed);
            return Ok(());
        }
        // Leave room for a recovery IDR even while a large frame is being written.
        match tx.try_reserve() {
            Ok(permit) if key || tx.capacity() > 0 => self.enqueue_reserved(permit, packet),
            Ok(_) | Err(mpsc::error::TrySendError::Full(_)) => {
                self.needs_keyframe.store(true, Ordering::Release);
                self.queue_drops.fetch_add(1, Ordering::Relaxed);
                debug!(stats = ?self.snapshot(), key, "video queue pressure");
            }
            Err(mpsc::error::TrySendError::Closed(_)) => return Err(MoteError::NotConnected),
        }
        Ok(())
    }

    pub fn enqueue_reserved(
        &self,
        permit: mpsc::Permit<'_, VideoFramePacket>,
        packet: VideoFramePacket,
    ) {
        if packet.header.is_keyframe {
            self.needs_keyframe.store(false, Ordering::Release);
        } else if self.needs_keyframe() {
            self.dependency_drops.fetch_add(1, Ordering::Relaxed);
            return;
        }
        self.enqueued.fetch_add(1, Ordering::Relaxed);
        permit.send(packet);
    }

    /// Once a delta has been skipped no following delta is independently usable.
    /// A queued keyframe is always decodable, even if a *later* delta was lost.
    pub fn should_write(&self, key: bool, gap: &mut bool) -> bool {
        if !key && (*gap || self.needs_keyframe()) {
            self.dependency_drops.fetch_add(1, Ordering::Relaxed);
            *gap = true;
            return false;
        }
        *gap = false;
        true
    }

    pub async fn write(
        &self,
        key: bool,
        limit: Duration,
        write: impl std::future::Future<Output = Result<(), MoteError>>,
    ) -> bool {
        match tokio::time::timeout(limit, write).await {
            Ok(Ok(())) => {
                if key {
                    self.keyframes_written.fetch_add(1, Ordering::Relaxed);
                }
                let total = self.written.fetch_add(1, Ordering::Relaxed) + 1;
                if total == 1 || total.is_multiple_of(120) {
                    debug!(stats = ?self.snapshot(), "video transport progress");
                }
                true
            }
            Ok(Err(_)) => {
                self.write_errors.fetch_add(1, Ordering::Relaxed);
                warn!(stats = ?self.snapshot(), "video write failed");
                false
            }
            Err(_) => {
                self.write_timeouts.fetch_add(1, Ordering::Relaxed);
                warn!(stats = ?self.snapshot(), "video write timed out");
                false
            }
        }
    }
}

/// A stream header can arrive several round trips before its first complete IDR.
/// Keep delivering the preceding GOP until its replacement can be published.
#[derive(Default)]
pub(crate) struct VideoReceiver {
    current: std::sync::Mutex<Option<u16>>,
}

impl VideoReceiver {
    pub fn publish(
        &self,
        stream_gop: u16,
        first: bool,
        header: mote_proto::VideoFrameHeader,
        send: impl FnOnce(),
    ) -> bool {
        if header.gop_id != stream_gop || first != header.is_keyframe {
            debug!("invalid video GOP boundary");
            return false;
        }
        // The caller has already reserved a channel slot. Commit synchronously
        // so a delayed reader cannot insert an old frame behind the new IDR.
        let mut current = self.current.lock().unwrap_or_else(|e| e.into_inner());
        if first {
            if current.is_some_and(|old| !is_newer_gop(stream_gop, old)) {
                return false;
            }
            *current = Some(stream_gop);
        } else if *current != Some(stream_gop) {
            return false;
        }
        send();
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mote_proto::{ColorSpace, FrameCodec, VideoFrameHeader, VideoStreamKind};

    fn packet(gop_id: u16, is_keyframe: bool) -> VideoFramePacket {
        VideoFramePacket {
            header: VideoFrameHeader {
                frame_id: 0,
                gop_id,
                is_keyframe,
                codec: FrameCodec::Hevc,
                color_space: ColorSpace::DisplayP3,
                stream_kind: VideoStreamKind::Window,
                capture_ts_us: 1,
            },
            payload: bytes::Bytes::from_static(b"sample"),
        }
    }

    #[test]
    fn congestion_preserves_first_idr_and_one_recovery_slot() {
        let v = VideoDelivery::default();
        let (tx, mut rx) = mpsc::channel(VIDEO_CAPACITY);
        v.enqueue(&tx, packet(1, true)).unwrap();
        for _ in 1..VIDEO_CAPACITY {
            v.enqueue(&tx, packet(1, false)).unwrap();
        }
        assert!(v.needs_keyframe());
        assert_eq!(tx.capacity(), 1);
        let mut gap = false;
        let first = rx.try_recv().unwrap();
        assert!(first.header.is_keyframe && v.should_write(true, &mut gap));
        assert!(!v.should_write(rx.try_recv().unwrap().header.is_keyframe, &mut gap));
        v.enqueue(&tx, packet(1, false)).unwrap();
        v.enqueue(&tx, packet(2, true)).unwrap();
        assert!(!v.needs_keyframe());
        // Clearing the producer flag must not release skipped dependants.
        while let Ok(p) = rx.try_recv() {
            assert_eq!(
                v.should_write(p.header.is_keyframe, &mut gap),
                p.header.gop_id == 2
            );
        }
        assert!(!gap);
        let stats = v.snapshot();
        assert_eq!(stats.queue_drops, 1);
        assert_eq!(stats.enqueued, VIDEO_CAPACITY as u64);
        assert_eq!(stats.dependency_drops, VIDEO_CAPACITY as u64 - 1);
    }

    #[test]
    fn keyframe_overflow_remains_observable_until_replacement_is_enqueued() {
        let v = VideoDelivery::default();
        let (tx, mut rx) = mpsc::channel(2);
        for gop in 1..=3 {
            v.enqueue(&tx, packet(gop, true)).unwrap();
        }
        assert!(v.needs_keyframe());
        assert_eq!(v.snapshot().queue_drops, 1);
        rx.try_recv().unwrap();
        v.enqueue(&tx, packet(3, false)).unwrap();
        assert_eq!(tx.capacity(), 1);
        v.enqueue(&tx, packet(4, true)).unwrap();
        assert!(!v.needs_keyframe());
        drop(rx);
        assert!(v.enqueue(&tx, packet(5, true)).is_err());
    }

    #[test]
    fn new_gop_must_have_complete_matching_idr_before_replacing_old_one() {
        let v = VideoReceiver::default();
        let old = 65534;
        let next = 0;
        let mut delivered = Vec::new();
        let mut publish =
            |id, first, p: VideoFramePacket| v.publish(id, first, p.header, || delivered.push(id));
        assert!(publish(old, true, packet(old, true)));
        assert!(!publish(next, true, packet(next, false)));
        assert!(!publish(next, true, packet(12, true)));
        assert!(publish(old, false, packet(old, false)));
        assert!(publish(next, true, packet(next, true)));
        assert!(!publish(old, false, packet(old, false)));
        assert!(!publish(old, true, packet(old, true)));
        assert!(publish(next, false, packet(next, false)));
        assert_eq!(delivered, [old, old, next, next]);
    }

    #[tokio::test]
    async fn write_counters_distinguish_failure_timeout_and_success() {
        let delivery = VideoDelivery::default();
        let short = Duration::from_millis(10);
        assert!(!delivery.write(true, short, std::future::pending()).await);
        assert!(
            !delivery
                .write(false, short, async { Err(MoteError::NotConnected) })
                .await
        );
        assert!(delivery.write(true, short, async { Ok(()) }).await);
        assert_eq!(
            delivery.snapshot(),
            VideoSendStats {
                written: 1,
                keyframes_written: 1,
                write_errors: 1,
                write_timeouts: 1,
                ..Default::default()
            }
        );
        assert_eq!(
            VideoDelivery::default().snapshot(),
            VideoSendStats::default()
        );
    }
}
