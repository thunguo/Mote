use bytes::Bytes;
use iroh::endpoint::{Connection, ReadExactError, RecvStream, SendStream, VarInt};
use mote_proto::{
    AUDIO_FRAME_HEADER_LEN, AudioFramePacket, Message, QuicStreamTag, VIDEO_FRAME_HEADER_LEN,
    VideoFramePacket,
};

use crate::MoteError;

const MAX_PROTO_FRAME_BYTES: usize = 16 * 1024 * 1024;
const MAX_VIDEO_FRAME_BYTES: usize = 8 * 1024 * 1024;
const MAX_AUDIO_FRAME_BYTES: usize = 64 * 1024;

/// Error code passed to QUIC `RESET_STREAM` when a newer GOP supersedes an older stalled GOP.
pub const VIDEO_GOP_SUPERSEDED_CODE: u32 = 1;

pub async fn write_stream_tag(send: &mut SendStream, tag: QuicStreamTag) -> Result<(), MoteError> {
    send.write_all(&[tag as u8])
        .await
        .map_err(|e| MoteError::Transport(format!("write stream tag: {e}")))
}

pub async fn read_stream_tag(recv: &mut RecvStream) -> Result<QuicStreamTag, MoteError> {
    let mut b = [0u8; 1];
    recv.read_exact(&mut b)
        .await
        .map_err(|e| MoteError::Transport(format!("read stream tag: {e}")))?;
    QuicStreamTag::try_from(b[0]).map_err(MoteError::Frame)
}

pub async fn write_proto_msg<M: Message>(send: &mut SendStream, msg: &M) -> Result<(), MoteError> {
    let encoded = msg.encode_to_vec();
    let len = u32::try_from(encoded.len())
        .map_err(|_| MoteError::Protocol("protobuf message exceeds u32::MAX".into()))?;
    send.write_all(&len.to_be_bytes())
        .await
        .map_err(|e| MoteError::Transport(format!("write proto len: {e}")))?;
    send.write_all(&encoded)
        .await
        .map_err(|e| MoteError::Transport(format!("write proto body: {e}")))?;
    Ok(())
}

pub async fn read_proto_msg<M: Message + Default>(
    recv: &mut RecvStream,
) -> Result<Option<M>, MoteError> {
    let mut len_buf = [0u8; 4];
    match recv.read_exact(&mut len_buf).await {
        Ok(_) => {}
        Err(ReadExactError::FinishedEarly(_)) => return Ok(None),
        Err(e) => return Err(MoteError::Transport(format!("read proto len: {e}"))),
    }
    let len = u32::from_be_bytes(len_buf) as usize;
    if len > MAX_PROTO_FRAME_BYTES {
        return Err(MoteError::Protocol(format!(
            "protobuf frame too large: {len} bytes"
        )));
    }
    let mut body = vec![0u8; len];
    recv.read_exact(&mut body)
        .await
        .map_err(|e| MoteError::Transport(format!("read proto body: {e}")))?;
    let msg = M::decode(body.as_slice())
        .map_err(|e| MoteError::Protocol(format!("decode protobuf: {e}")))?;
    Ok(Some(msg))
}

/// MoQ-inspired Per-GOP unidirectional video stream sender.
///
/// Every new keyframe / GOP opens a fresh unidirectional QUIC stream. If the previous GOP
/// stream is still open or stalled, we cleanly finish (normal GOP rollover) or `reset`
/// (congestion cancellation) it so old frames never block new frames.
pub struct VideoGopSender {
    conn: Connection,
    active_stream: Option<(u16, SendStream)>,
    cancelled_gops: u32,
}

impl VideoGopSender {
    pub fn new(conn: Connection) -> Self {
        Self {
            conn,
            active_stream: None,
            cancelled_gops: 0,
        }
    }

    pub fn take_cancelled_gops(&mut self) -> u32 {
        std::mem::take(&mut self.cancelled_gops)
    }

    pub async fn send_frame(&mut self, packet: &VideoFramePacket) -> Result<(), MoteError> {
        let gop_id = packet.header.gop_id;
        let need_new_stream = match &self.active_stream {
            Some((active_gop, _)) => packet.header.is_keyframe || *active_gop != gop_id,
            None => true,
        };

        if need_new_stream {
            if let Some((_, mut prev)) = self.active_stream.take() {
                if packet.header.is_keyframe {
                    // Cleanly finish prior GOP stream; if Peer/QUIC buffer was stalled, reset to drop stale tail.
                    if prev.finish().is_err() {
                        let _ = prev.reset(VarInt::from_u32(VIDEO_GOP_SUPERSEDED_CODE));
                        self.cancelled_gops = self.cancelled_gops.saturating_add(1);
                    }
                } else {
                    let _ = prev.reset(VarInt::from_u32(VIDEO_GOP_SUPERSEDED_CODE));
                    self.cancelled_gops = self.cancelled_gops.saturating_add(1);
                }
            }

            let mut stream = self
                .conn
                .open_uni()
                .await
                .map_err(|e| MoteError::Transport(format!("open video uni stream: {e}")))?;
            write_stream_tag(&mut stream, QuicStreamTag::VideoGop).await?;
            stream
                .write_all(&gop_id.to_be_bytes())
                .await
                .map_err(|e| MoteError::Transport(format!("write gop id: {e}")))?;
            self.active_stream = Some((gop_id, stream));
        }

        let encoded = packet.encode();
        let len = u32::try_from(encoded.len())
            .map_err(|_| MoteError::Protocol("video frame exceeds u32::MAX".into()))?;

        if let Some((_, stream)) = &mut self.active_stream {
            stream
                .write_all(&len.to_be_bytes())
                .await
                .map_err(|e| MoteError::Transport(format!("write video frame len: {e}")))?;
            stream
                .write_all(&encoded)
                .await
                .map_err(|e| MoteError::Transport(format!("write video frame body: {e}")))?;
        }
        Ok(())
    }

    pub fn cancel_active_gop(&mut self) {
        if let Some((_, mut prev)) = self.active_stream.take() {
            let _ = prev.reset(VarInt::from_u32(VIDEO_GOP_SUPERSEDED_CODE));
            self.cancelled_gops = self.cancelled_gops.saturating_add(1);
        }
    }
}

/// Reads framed video packets from an accepted `VideoGop` unidirectional stream.
pub async fn read_next_video_frame(
    recv: &mut RecvStream,
) -> Result<Option<VideoFramePacket>, MoteError> {
    let mut len_buf = [0u8; 4];
    match recv.read_exact(&mut len_buf).await {
        Ok(_) => {}
        Err(ReadExactError::FinishedEarly(_)) => return Ok(None),
        Err(e) => return Err(MoteError::Transport(format!("read video frame len: {e}"))),
    }
    let len = u32::from_be_bytes(len_buf) as usize;
    if !(VIDEO_FRAME_HEADER_LEN..=MAX_VIDEO_FRAME_BYTES).contains(&len) {
        return Err(MoteError::Protocol(format!(
            "invalid video frame length: {len}"
        )));
    }
    let mut body = vec![0u8; len];
    recv.read_exact(&mut body)
        .await
        .map_err(|e| MoteError::Transport(format!("read video frame body: {e}")))?;
    let packet = VideoFramePacket::decode(Bytes::from(body)).map_err(MoteError::Frame)?;
    Ok(Some(packet))
}

pub async fn write_audio_frame(
    send: &mut SendStream,
    packet: &AudioFramePacket,
) -> Result<(), MoteError> {
    let encoded = packet.encode();
    let len = u16::try_from(encoded.len())
        .map_err(|_| MoteError::Protocol("audio frame exceeds u16::MAX".into()))?;
    send.write_all(&len.to_be_bytes())
        .await
        .map_err(|e| MoteError::Transport(format!("write audio len: {e}")))?;
    send.write_all(&encoded)
        .await
        .map_err(|e| MoteError::Transport(format!("write audio body: {e}")))?;
    Ok(())
}

pub async fn read_next_audio_frame(
    recv: &mut RecvStream,
) -> Result<Option<AudioFramePacket>, MoteError> {
    let mut len_buf = [0u8; 2];
    match recv.read_exact(&mut len_buf).await {
        Ok(_) => {}
        Err(ReadExactError::FinishedEarly(_)) => return Ok(None),
        Err(e) => return Err(MoteError::Transport(format!("read audio len: {e}"))),
    }
    let len = u16::from_be_bytes(len_buf) as usize;
    if !(AUDIO_FRAME_HEADER_LEN..=MAX_AUDIO_FRAME_BYTES).contains(&len) {
        return Err(MoteError::Protocol(format!(
            "invalid audio frame length: {len}"
        )));
    }
    let mut body = vec![0u8; len];
    recv.read_exact(&mut body)
        .await
        .map_err(|e| MoteError::Transport(format!("read audio body: {e}")))?;
    let packet = AudioFramePacket::decode(Bytes::from(body)).map_err(MoteError::Frame)?;
    Ok(Some(packet))
}

/// Wrapping u16 sequence comparison: returns true if `candidate` is newer than `current`.
pub fn is_newer_gop(candidate: u16, current: u16) -> bool {
    candidate != current && candidate.wrapping_sub(current) < 32_768
}
