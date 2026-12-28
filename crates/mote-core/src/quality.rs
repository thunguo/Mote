//! Connection-local, read-only path comparison. No addresses or traffic are retained.
use iroh::endpoint::{PathId, PathStats};
use std::time::{Duration, Instant};

const INTERVAL: Duration = Duration::from_millis(500);
const STALE: Duration = Duration::from_secs(4);
const COOLDOWN: Duration = Duration::from_secs(15);

#[derive(Debug, Clone, Default)]
pub struct PathQuality {
    /// Zero means there is no recommendation. Never passed into a path selector.
    pub suggested_kind: u8,
    /// Since the last observed two-way transport progress, not since the last poll.
    pub sample_age_ms: u32,
    /// Absolute difference between consecutive RTT estimates.
    pub jitter_ms: u32,
    pub lost_delta: u64,
    pub congestion_delta: u64,
    /// Observed UDP rate, both directions, only with application frame activity.
    /// Not a bandwidth estimate or a measure of application goodput.
    pub throughput_kbps: Option<u32>,
}

#[derive(Clone, Copy)]
pub(crate) struct Sample {
    id: PathId,
    kind: u8,
    rtt_ms: u32,
    sent: u64,
    received: u64,
    lost: u64,
    congestion: u64,
    bytes: u64,
    data: u64,
}

impl Sample {
    pub fn new(id: PathId, kind: u8, stats: PathStats) -> Self {
        Self {
            id,
            kind,
            rtt_ms: stats
                .rtt
                .as_millis()
                .clamp(u128::from(!stats.rtt.is_zero()), u32::MAX as u128)
                as u32,
            sent: stats.sent_packets.saturating_sub(stats.sent_plpmtud_probes),
            received: stats.udp_rx.datagrams,
            lost: stats.lost_packets.saturating_sub(stats.lost_plpmtud_probes),
            congestion: stats.congestion_events,
            bytes: stats.udp_tx.bytes.saturating_add(stats.udp_rx.bytes),
            // DATAGRAM is reserved for relay probes. Application data uses streams.
            data: stats.frame_tx.stream.saturating_add(stats.frame_rx.stream),
        }
    }

    fn delta(self, previous: &Self) -> Option<Delta> {
        if self.id != previous.id || self.kind != previous.kind || self.rtt_ms == 0 {
            return None;
        }
        Some(Delta {
            sent: self.sent.checked_sub(previous.sent)?,
            received: self.received.checked_sub(previous.received)?,
            lost: self.lost.checked_sub(previous.lost)?,
            congestion: self.congestion.checked_sub(previous.congestion)?,
            bytes: self.bytes.checked_sub(previous.bytes)?,
            data: self.data.checked_sub(previous.data)?,
            jitter: self.rtt_ms.abs_diff(previous.rtt_ms),
        })
    }
}

struct Delta {
    sent: u64,
    received: u64,
    lost: u64,
    congestion: u64,
    bytes: u64,
    data: u64,
    jitter: u32,
}

impl Delta {
    fn cost(&self, rtt_ms: u32) -> Option<u64> {
        if self.sent == 0 || self.received == 0 {
            return None;
        }
        // Experimental proximity score. Cap penalties for tiny samples and
        // delayed loss accounting. Never assign the active link's load to a peer.
        let loss = self.lost.saturating_mul(500) / self.sent.max(20);
        Some(
            u64::from(rtt_ms)
                + u64::from(self.jitter)
                + loss.min(100)
                + self.congestion.min(2) * 25,
        )
    }
}

#[derive(Default)]
pub(crate) struct Observer {
    route: Option<(u64, PathId)>,
    last_poll: Option<Instant>,
    progress: Option<Instant>,
    samples: Vec<Sample>,
    latest: Option<PathQuality>,
    candidate: Option<(PathId, u8)>,
    last_change: Option<Instant>,
    lag: Option<(u64, Instant, u32)>,
}

impl Observer {
    pub fn from_env() -> Option<Self> {
        (std::env::var("MOTE_PATH_SHADOW").as_deref() != Ok("0")).then(Self::default)
    }

    pub fn record_lag(&mut self, revision: u64, ms: u32) {
        self.lag = Some((revision, Instant::now(), ms));
    }

    fn recent(&self, now: Instant) -> Option<PathQuality> {
        let age = now.saturating_duration_since(self.progress?);
        if age >= STALE {
            return None;
        }
        let mut report = self.latest.clone()?;
        report.sample_age_ms = age.as_millis() as u32;
        Some(report)
    }

    /// The iterator is evaluated only for an eligible sample. UI polling
    /// frequency must not promote an alternative or manufacture throughput.
    pub fn observe(
        &mut self,
        now: Instant,
        revision: u64,
        active: Option<Sample>,
        others: impl Iterator<Item = Sample>,
    ) -> Option<PathQuality> {
        let Some(active) = active.filter(|s| s.kind != 0) else {
            *self = Self {
                last_change: Some(now),
                ..Self::default()
            };
            return None;
        };
        let route = (revision, active.id);
        let elapsed = self
            .last_poll
            .map(|t| now.saturating_duration_since(t))
            .unwrap_or_default();
        if self.route != Some(route) || elapsed >= STALE {
            if self.route.is_some() {
                self.last_change = Some(now);
            }
            self.route = Some(route);
            self.samples.clear();
            self.candidate = None;
            self.progress = None;
            self.latest = None;
            self.lag = None;
        } else if elapsed < INTERVAL {
            return self.recent(now);
        }
        self.last_poll = Some(now);
        let previous = std::mem::replace(
            &mut self.samples,
            std::iter::once(active).chain(others).collect(),
        );
        let Some(delta) = previous.first().and_then(|p| active.delta(p)) else {
            if !previous.is_empty() {
                self.lag = None;
                self.last_change = Some(now);
            }
            self.latest = None;
            self.progress = None;
            self.candidate = None;
            return None;
        };
        let cost = delta.cost(active.rtt_ms);
        if cost.is_some() {
            self.progress = Some(now);
        }
        let mut suggested_kind = 0;
        let cooling = self
            .last_change
            .is_some_and(|t| now.saturating_duration_since(t) < COOLDOWN);
        let mut best = None;
        if !cooling
            && delta.data > 0
            && let Some(cost) = cost
        {
            // Delayed video on the active path can tighten the threshold only
            // with independent congestion evidence. It cannot score a candidate.
            let lagged = self.lag.is_some_and(|(epoch, t, ms)| {
                epoch == revision && now.saturating_duration_since(t) < STALE && ms >= 250
            });
            let margin = if lagged && (delta.lost > 0 || delta.congestion > 0) {
                15
            } else {
                25
            };
            best = self
                .samples
                .iter()
                .skip(1)
                .filter_map(|s| {
                    if s.kind == 0 || s.kind == active.kind {
                        return None;
                    }
                    let d = s.delta(previous.iter().find(|p| p.id == s.id)?)?;
                    if d.lost != 0 || d.congestion != 0 {
                        return None;
                    }
                    let score = d.cost(s.rtt_ms)?;
                    (score + margin <= cost && score * 5 <= cost * 4)
                        .then_some((score, s.id, s.kind))
                })
                .min();
        }
        if let Some((_, id, kind)) = best {
            let streak = self
                .candidate
                .filter(|(old, _)| *old == id)
                .map_or(1, |(_, n)| n + 1);
            if streak >= 3 {
                suggested_kind = kind;
                self.last_change = Some(now);
                self.candidate = None;
            } else {
                self.candidate = Some((id, streak));
            }
        } else {
            self.candidate = None;
        }
        self.latest = Some(PathQuality {
            suggested_kind,
            jitter_ms: delta.jitter,
            lost_delta: delta.lost,
            congestion_delta: delta.congestion,
            throughput_kbps: (delta.data > 0 && delta.bytes > 0 && cost.is_some()).then(|| {
                (u128::from(delta.bytes) * 8 / elapsed.as_millis()).clamp(1, u32::MAX as u128)
                    as u32
            }),
            ..PathQuality::default()
        });
        self.recent(now)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(kind: u8, t: u64, rtt_ms: u32) -> Sample {
        Sample {
            id: PathId::from(u32::from(kind)),
            kind,
            rtt_ms,
            sent: t * 100,
            received: t * 90,
            bytes: t * 125_000,
            data: if kind == 3 { 0 } else { t * 2 },
            lost: 0,
            congestion: 0,
        }
    }

    #[test]
    fn only_independent_samples_count_and_recommendations_cool_down() {
        let mut observer = Observer::default();
        let start = Instant::now();
        for t in 0..=20 {
            let now = start + Duration::from_secs(t);
            let primary = Some(sample(1, t, 120));
            let alt = sample(3, t, 30);
            let result = observer.observe(now, 1, primary, std::iter::once(alt));
            if t == 0 {
                assert!(result.is_none());
                continue;
            }
            let report = result.unwrap();
            assert_eq!(report.suggested_kind, if t == 3 || t == 20 { 3 } else { 0 });
            assert_eq!(report.throughput_kbps, Some(1000));
            let cached = observer
                .observe(
                    now + Duration::from_millis(30),
                    1,
                    primary,
                    std::iter::from_fn(|| panic!("polled too soon")),
                )
                .unwrap();
            assert_eq!(cached.sample_age_ms, 30);
            assert_eq!(cached.suggested_kind, report.suggested_kind);
        }
    }

    #[test]
    fn idle_or_stalled_path_does_not_inherit_goodput_or_freshness() {
        let mut observer = Observer::default();
        let start = Instant::now();
        for t in 0..=5 {
            let primary = Some(sample(3, t.min(1), 160));
            let result = observer.observe(
                start + Duration::from_secs(t),
                1,
                primary,
                std::iter::once(sample(1, t, 5)),
            );
            match t {
                0 | 5 => assert!(result.is_none()),
                _ => {
                    let report = result.unwrap();
                    assert_eq!(u64::from(report.sample_age_ms), (t - 1) * 1000);
                    assert_eq!(report.throughput_kbps, None);
                    assert_eq!(report.suggested_kind, 0);
                }
            }
        }
    }

    #[test]
    fn weak_or_missing_alternative_evidence_interrupts_confirmation() {
        for problem in 0..7 {
            let start = Instant::now();
            let mut observer = Observer::default();
            for t in 0..=4 {
                let mut alt = sample(3, t, 40);
                if t == 2 {
                    match problem {
                        0 => alt.sent = 100,
                        1 => alt.received = 90,
                        2 => alt.rtt_ms = 0,
                        3 => alt.id = PathId::from(8u32),
                        4 => alt.lost = 1,
                        5 => alt.congestion = 1,
                        _ => alt.rtt_ms = 115,
                    }
                }
                let result = observer.observe(
                    start + Duration::from_secs(t),
                    1,
                    Some(sample(1, t, 120)),
                    std::iter::once(alt),
                );
                if t > 0 {
                    assert_eq!(result.unwrap().suggested_kind, 0);
                }
            }
        }
    }

    #[test]
    fn missing_selection_revision_counter_reset_and_sleep_discard_baselines() {
        let start = Instant::now();
        let mut observer = Observer::default();
        let mut poll = |t, revision, primary| {
            observer.observe(
                start + Duration::from_secs(t),
                revision,
                primary,
                std::iter::empty(),
            )
        };
        assert!(poll(0, 1, Some(sample(1, 0, 40))).is_none());
        let report = poll(1, 1, Some(sample(1, 1, 55))).unwrap();
        assert_eq!(report.jitter_ms, 15);
        assert!(poll(2, 2, Some(sample(1, 2, 60))).is_none());
        assert!(poll(3, 2, Some(sample(1, 0, 60))).is_none());
        assert!(poll(7, 2, Some(sample(1, 7, 60))).is_none());
        assert!(poll(8, 2, None).is_none());
        assert!(poll(9, 2, Some(sample(1, 9, 60))).is_none());
    }

    #[test]
    fn lag_only_relaxes_absolute_margin_with_recent_route_specific_congestion() {
        let run = |age: u64, revision, congested: bool, other_rtt| {
            let mut observer = Observer::default();
            let start = Instant::now();
            let mut suggestion = 0;
            for t in 0..=3 {
                let mut primary = sample(1, t, if congested { 75 } else { 100 });
                primary.congestion = if congested { t } else { 0 };
                let result = observer.observe(
                    start + Duration::from_secs(t),
                    1,
                    Some(primary),
                    std::iter::once(sample(3, t, other_rtt)),
                );
                if let Some(report) = result {
                    suggestion = report.suggested_kind;
                } else {
                    observer.lag = Some((revision, start - Duration::from_secs(age), 300));
                }
            }
            suggestion
        };
        assert_eq!(run(0, 1, true, 80), 3);
        assert_eq!(run(0, 1, true, 81), 0);
        assert_eq!(run(0, 1, false, 80), 0);
        assert_eq!(run(0, 2, true, 80), 0);
        assert_eq!(run(1, 1, true, 80), 0);
    }

    #[test]
    fn excludes_mtu_probes_and_uses_deltas_not_lifetime_losses() {
        let mut stats = PathStats::default();
        stats.rtt = Duration::from_micros(900);
        stats.sent_packets = 50;
        stats.lost_packets = 5;
        stats.congestion_events = 7;
        let initial = Sample::new(PathId::from(1u32), 1, stats);
        assert_eq!(initial.rtt_ms, 1);
        stats.sent_packets += 101;
        stats.sent_plpmtud_probes += 1;
        stats.lost_packets += 3;
        stats.lost_plpmtud_probes += 1;
        stats.udp_rx.datagrams += 20;
        stats.frame_rx.datagram += 2;
        stats.frame_tx.datagram += 3;
        let probes = Sample::new(initial.id, 1, stats).delta(&initial).unwrap();
        assert_eq!(probes.data, 0);
        stats.frame_rx.stream += 2;
        stats.congestion_events += 1;
        let delta = Sample::new(initial.id, 1, stats).delta(&initial).unwrap();
        assert_eq!(
            (delta.sent, delta.lost, delta.congestion, delta.data),
            (100, 2, 1, 2)
        );
        assert_eq!(delta.cost(1), Some(36));
    }
}
