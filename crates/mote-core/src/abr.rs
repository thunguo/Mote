use mote_proto::v1::{BitrateCommand, MediaStats};

/// Configuration bounds for Mote's closed-loop Adaptive Bitrate (ABR) controller.
///
/// Specifically enforces a tight `max_bitrate_kbps` ceiling (`target * peak_ratio`)
/// to mitigate Apple `hevc_videotoolbox` transient bitrate spikes on sudden desktop scrolls.
#[derive(Debug, Clone, Copy)]
pub struct AbrConfig {
    pub min_bitrate_kbps: u32,
    pub max_bitrate_kbps: u32,
    pub initial_bitrate_kbps: u32,
    pub peak_ratio: f32,
    pub high_rtt_threshold_ms: u32,
    pub high_render_delay_ms: u32,
}

impl Default for AbrConfig {
    fn default() -> Self {
        Self {
            min_bitrate_kbps: 1_200,
            max_bitrate_kbps: 24_000,
            initial_bitrate_kbps: 8_000,
            peak_ratio: 1.30,
            high_rtt_threshold_ms: 85,
            high_render_delay_ms: 45,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BitrateDecision {
    pub target_bitrate_kbps: u32,
    pub max_bitrate_kbps: u32,
    pub force_idr: bool,
    pub fps_limit: u32,
    pub stream_id: u64,
    pub session_id: u64,
}

impl From<BitrateDecision> for BitrateCommand {
    fn from(d: BitrateDecision) -> Self {
        Self {
            target_bitrate_kbps: d.target_bitrate_kbps,
            max_bitrate_kbps: d.max_bitrate_kbps,
            force_idr: d.force_idr,
        }
    }
}

/// Thin AIMD-inspired adaptive bitrate controller driven by client `MediaStats`
/// and host-side QUIC congestion / GOP cancellation signals.
#[derive(Debug, Clone)]
pub struct AbrController {
    cfg: AbrConfig,
    current_kbps: u32,
    stable_ticks: u32,
    path_kind: u8,
    base_rtt: u32,
    base_delay: u32,
    session_id: u64,
    stream_id: u64,
    route_revision: u64,
    adaptive: bool,
    slow_ticks: u8,
    recovery_ticks: u8,
    idr_cooldown: u8,
}

impl AbrController {
    pub fn new(cfg: AbrConfig) -> Self {
        let initial = cfg
            .initial_bitrate_kbps
            .clamp(cfg.min_bitrate_kbps, cfg.max_bitrate_kbps);
        Self {
            cfg,
            current_kbps: initial,
            stable_ticks: 0,
            path_kind: 0,
            base_rtt: 0,
            base_delay: 0,
            session_id: 0,
            stream_id: 0,
            route_revision: 0,
            adaptive: false,
            slow_ticks: 0,
            recovery_ticks: 0,
            idr_cooldown: 0,
        }
    }

    pub fn current_decision(&self, force_idr: bool) -> BitrateDecision {
        let peak = ((self.current_kbps as f32) * self.cfg.peak_ratio)
            .round()
            .min(self.cfg.max_bitrate_kbps as f32 * self.cfg.peak_ratio) as u32;
        BitrateDecision {
            target_bitrate_kbps: self.current_kbps,
            max_bitrate_kbps: peak.max(self.current_kbps),
            force_idr,
            fps_limit: 0,
            stream_id: self.stream_id,
            session_id: self.session_id,
        }
    }

    /// Do not mix baselines across control sessions, windows or path changes.
    /// Zero or unrecognised activity keeps old clients on the legacy controller.
    pub fn on_session_feedback(
        &mut self,
        session: u64,
        stats: &MediaStats,
        cancelled: u32,
        kind: u8,
    ) -> BitrateDecision {
        let adaptive = (1..=5).contains(&stats.activity) && stats.stream_id != 0;
        let new_scope = self.session_id != session
            || self.stream_id != stats.stream_id
            || self.route_revision != stats.route_revision
            || self.path_kind != kind
            || self.adaptive != adaptive;
        if new_scope {
            *self = Self::new(self.cfg);
            self.session_id = session;
            self.stream_id = stats.stream_id;
            self.route_revision = stats.route_revision;
            self.adaptive = adaptive;
            self.path_kind = kind;
        }
        if !adaptive {
            return self.on_feedback_with_path(stats, cancelled, kind);
        }

        let rtt = stats.estimated_rtt_ms;
        let relay = kind == 3;
        let unknown = kind == 0 || rtt == 0;
        let slow = rtt > 160 || relay || unknown;
        let mut ceiling = match (kind, rtt) {
            (3, 221..) => 1_800,
            (3, _) => 3_200,
            (_, 251..) => 3_600,
            _ if slow => 5_000,
            (_, 81..) => 8_000,
            _ => self.cfg.max_bitrate_kbps,
        };
        ceiling = ceiling
            .min(self.cfg.max_bitrate_kbps)
            .min(match stats.network_cost {
                2 => 2_400,
                1 => 5_000,
                _ => u32::MAX,
            });
        let floor = self.cfg.min_bitrate_kbps.min(ceiling);
        if new_scope {
            self.current_kbps = if rtt > 250 {
                1_800
            } else if slow {
                2_800
            } else {
                4_000
            };
        }
        self.current_kbps = self.current_kbps.clamp(floor, ceiling);
        let reading = stats.activity == 1;
        let decode_bound = stats.bottleneck == 2;
        let source_bound = stats.bottleneck == 3;
        let busy = stats.decoded_fps.is_finite() && stats.decoded_fps > 0.0;
        // A slow decoder or a stopped capture does not by itself prove network
        // congestion. Reduce delivery cadence for decoding, leave source recovery
        // to the capture supervisor. Trust actual blocked writes in either case.
        let queue = !decode_bound
            && !source_bound
            && (stats.bottleneck == 1
                || stats.video_lag_ms > 350.max(rtt.saturating_mul(2))
                || stats.dropped_frames > 0
                || (self.base_rtt > 0
                    && rtt > self.cfg.high_rtt_threshold_ms
                    && rtt.saturating_sub(self.base_rtt) > self.cfg.high_rtt_threshold_ms / 2));
        if rtt != 0 && !source_bound {
            self.base_rtt = if self.base_rtt == 0 {
                rtt
            } else {
                self.base_rtt.saturating_add(1).min(rtt)
            };
        }
        self.slow_ticks = if queue {
            self.slow_ticks.saturating_add(1)
        } else {
            0
        };
        let dropping = cancelled > 0 || self.slow_ticks >= 2;
        if dropping {
            self.stable_ticks = 0;
            if self.recovery_ticks == 0 {
                let factor = if cancelled > 0 || stats.dropped_frames > 2 {
                    70
                } else {
                    85
                };
                self.current_kbps = ((self.current_kbps as u64 * factor / 100) as u32).max(floor);
                self.recovery_ticks = 3;
            }
        } else if !queue && !reading && !source_bound && !decode_bound && busy {
            self.stable_ticks = self.stable_ticks.saturating_add(1);
            if self.stable_ticks >= 4 && self.recovery_ticks == 0 {
                let step = if slow {
                    200
                } else if stats.activity == 3 {
                    800
                } else {
                    450
                };
                self.current_kbps = self.current_kbps.saturating_add(step).min(ceiling);
                self.stable_ticks = 2;
            }
        } else {
            self.stable_ticks = 0;
        }
        let mut fps: u32 = match stats.activity {
            1 => 8,  // sparse updates during reading
            2 => 60, // scrolling: favour fresh frames
            3 => 30, // settle: more bits per frame for text
            4 => 45, // cursor/typing response
            _ => 60,
        };
        if slow || stats.network_cost == 1 {
            fps = fps.min(30);
        }
        if stats.network_cost == 2 || rtt > 250 || decode_bound {
            fps = fps.min(20);
        }
        if dropping || self.recovery_ticks > 0 {
            fps = fps.min(if slow { 15 } else { 24 });
        }
        self.recovery_ticks = self.recovery_ticks.saturating_sub(1);
        self.idr_cooldown = self.idr_cooldown.saturating_sub(1);
        let force_idr = (stats.request_idr || cancelled > 0) && self.idr_cooldown == 0;
        if force_idr {
            self.idr_cooldown = 3;
        }
        let mut result = self.current_decision(force_idr);
        result.fps_limit = fps;
        result
    }

    /// Compatibility path for pre-feedback clients.
    pub fn on_feedback_with_path(
        &mut self,
        stats: &MediaStats,
        cancelled_gops: u32,
        path_kind: u8,
    ) -> BitrateDecision {
        let effective_max = match path_kind {
            3 => {
                // Relay path (TCP/WSS): strict anti-bufferbloat ceiling so interactive control never queues!
                if stats.estimated_rtt_ms > 220 {
                    1_800
                } else {
                    3_200
                }
            }
            2 => 10_000.min(self.cfg.max_bitrate_kbps), // historic ceiling for IP class 2
            _ => self.cfg.max_bitrate_kbps,             // historic default
        };

        // A stable long route should still recover. Use a slowly rising floor on each
        // path so persistent changes (including a new route of the same kind) age out.
        let effective_max = effective_max.min(self.cfg.max_bitrate_kbps);
        let effective_min = self.cfg.min_bitrate_kbps.min(effective_max);
        self.current_kbps = self.current_kbps.min(effective_max);
        if self.path_kind != path_kind {
            self.path_kind = path_kind;
            self.base_rtt = 0;
            self.base_delay = 0;
            self.stable_ticks = 0;
        }
        fn elevated(sample: u32, floor: &mut u32, threshold: u32) -> bool {
            if sample == 0 {
                return false;
            }
            if *floor == 0 || sample < *floor {
                *floor = sample;
            }
            let excess = sample.saturating_sub(*floor);
            if excess > 0 {
                *floor += 1;
            }
            sample > threshold && excess > threshold / 2
        }
        let busy = stats.decoded_fps > 0.0 || stats.render_delay_ms > 0;
        let rtt_high = elevated(
            stats.estimated_rtt_ms,
            &mut self.base_rtt,
            self.cfg.high_rtt_threshold_ms,
        );
        let delay_high = elevated(
            stats.render_delay_ms,
            &mut self.base_delay,
            self.cfg.high_render_delay_ms,
        );
        let congested =
            stats.dropped_frames > 0 || cancelled_gops > 0 || (busy && (rtt_high || delay_high));

        if congested {
            self.stable_ticks = 0;
            let factor = if stats.dropped_frames > 2 || cancelled_gops > 0 {
                0.70
            } else {
                0.85
            };
            let next = ((self.current_kbps as f32) * factor).round() as u32;
            self.current_kbps = next.clamp(effective_min, effective_max);
        } else if busy {
            self.stable_ticks = self.stable_ticks.saturating_add(1);
            if self.stable_ticks >= 2 {
                let step = if stats.estimated_rtt_ms <= 20 {
                    1_200
                } else {
                    450
                };
                self.current_kbps = self.current_kbps.saturating_add(step).min(effective_max);
            } else {
                self.current_kbps = self.current_kbps.min(effective_max);
            }
        }

        self.current_decision(stats.request_idr || cancelled_gops > 0)
    }

    /// Backwards-compatible feedback helper (defaults to LAN ceiling).
    pub fn on_feedback(&mut self, stats: &MediaStats, cancelled_gops: u32) -> BitrateDecision {
        self.on_feedback_with_path(stats, cancelled_gops, 1)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ramps_up_on_clean_lan_and_backs_off_on_congestion() {
        let mut abr = AbrController::new(AbrConfig::default());
        let healthy = MediaStats {
            decoded_fps: 60.0,
            render_delay_ms: 8,
            dropped_frames: 0,
            request_idr: false,
            estimated_rtt_ms: 10,
            ..Default::default()
        };
        let d1 = abr.on_feedback(&healthy, 0);
        assert_eq!(d1.target_bitrate_kbps, 8_000);
        let d2 = abr.on_feedback(&healthy, 0);
        assert!(d2.target_bitrate_kbps > 8_000);
        assert!(!d2.force_idr);

        let congested = MediaStats {
            decoded_fps: 42.0,
            render_delay_ms: 70,
            dropped_frames: 4,
            request_idr: false,
            estimated_rtt_ms: 110,
            ..Default::default()
        };
        let d3 = abr.on_feedback(&congested, 1);
        assert!(d3.target_bitrate_kbps < d2.target_bitrate_kbps);
        assert!(d3.force_idr);
        assert!(d3.max_bitrate_kbps >= d3.target_bitrate_kbps);
    }

    #[test]
    fn long_route_recovers_but_a_queue_spike_and_real_drops_cut_rate() {
        let mut abr = AbrController::new(AbrConfig::default());
        let mut stats = MediaStats {
            decoded_fps: 30.0,
            estimated_rtt_ms: 122,
            render_delay_ms: 95,
            ..Default::default()
        };
        for _ in 0..10 {
            abr.on_feedback_with_path(&stats, 0, 2);
        }
        assert_eq!(abr.current_kbps, 10_000);
        stats.render_delay_ms = 175;
        assert_eq!(
            abr.on_feedback_with_path(&stats, 0, 2).target_bitrate_kbps,
            8_500
        );
        stats.render_delay_ms = 95;
        stats.dropped_frames = 3;
        assert_eq!(
            abr.on_feedback_with_path(&stats, 0, 2).target_bitrate_kbps,
            5_950
        );
        stats.dropped_frames = 0;
        for _ in 0..3 {
            abr.on_feedback_with_path(&stats, 0, 2);
        }
        assert!(abr.current_kbps > 5_950);
    }

    #[test]
    fn no_idle_ramp_or_stale_floor_on_path_change() {
        let mut abr = AbrController::new(AbrConfig {
            min_bitrate_kbps: 2_400,
            ..Default::default()
        });
        for _ in 0..10 {
            abr.on_feedback(&MediaStats::default(), 0);
        }
        assert_eq!(abr.current_kbps, 8_000);
        let stats = MediaStats {
            estimated_rtt_ms: 260,
            decoded_fps: 24.0,
            ..Default::default()
        };
        assert_eq!(
            abr.on_feedback_with_path(&stats, 1, 3).target_bitrate_kbps,
            1_800
        );
        abr.on_feedback_with_path(&stats, 0, 2);
        assert_eq!(abr.base_rtt, 260);
        assert_eq!(abr.stable_ticks, 1);
    }
}

#[cfg(test)]
mod adaptive_tests {
    use super::*;

    fn report(activity: u32) -> MediaStats {
        MediaStats {
            decoded_fps: 60.0,
            estimated_rtt_ms: 15,
            stream_id: 5,
            route_revision: 2,
            activity,
            ..Default::default()
        }
    }

    #[test]
    fn reading_scroll_settle_and_input_share_one_stream_without_idr_bursts() {
        let mut abr = AbrController::new(AbrConfig::default());
        let rates = [1, 2, 3, 4, 5].map(|activity| {
            let d = abr.on_session_feedback(9, &report(activity), 0, 2);
            assert!(!d.force_idr);
            assert_eq!((d.session_id, d.stream_id), (9, 5));
            d.fps_limit
        });
        assert_eq!(rates, [8, 60, 30, 45, 60]);
        let before = abr.current_kbps;
        for _ in 0..50 {
            abr.on_session_feedback(9, &report(1), 0, 2);
        }
        assert_eq!(abr.current_kbps, before);
        let mut s = report(2);
        s.request_idr = true;
        let refreshes = (0..12)
            .filter(|_| abr.on_session_feedback(9, &s, 1, 2).force_idr)
            .count();
        assert_eq!(refreshes, 4);
        assert_eq!(abr.current_kbps, 1_200);
    }

    #[test]
    fn source_and_decoder_pressure_do_not_masquerade_as_network_loss() {
        for issue in [1, 2, 3] {
            let mut abr = AbrController::new(AbrConfig::default());
            let mut s = report(5);
            let before = abr.on_session_feedback(9, &s, 0, 1);
            s.bottleneck = issue;
            s.video_lag_ms = 980;
            s.dropped_frames = 5;
            let first = abr.on_session_feedback(9, &s, 0, 1);
            let next = abr.on_session_feedback(9, &s, 0, 1);
            assert_eq!(first.target_bitrate_kbps, before.target_bitrate_kbps);
            if issue == 1 {
                assert_eq!(next.target_bitrate_kbps, 2_800);
                assert_eq!(next.fps_limit, 24);
            } else {
                assert_eq!(next.target_bitrate_kbps, before.target_bitrate_kbps);
                assert_eq!(next.fps_limit, if issue == 2 { 20 } else { 60 });
            }
        }
    }

    #[test]
    fn scoped_ramp_costs_and_legacy_fallback() {
        let mut abr = AbrController::new(AbrConfig::default());
        let mut s = report(2);
        for _ in 0..30 {
            abr.on_session_feedback(1, &s, 0, 2);
        }
        assert!(abr.current_kbps > 4_000);
        s.route_revision += 1;
        assert_eq!(
            abr.on_session_feedback(1, &s, 0, 2).target_bitrate_kbps,
            4_000
        );
        s.network_cost = 2;
        let cheap = abr.on_session_feedback(1, &s, 0, 2);
        assert_eq!((cheap.target_bitrate_kbps, cheap.fps_limit), (2_400, 20));
        s.estimated_rtt_ms = 300;
        let relay = abr.on_session_feedback(2, &s, 0, 3);
        assert_eq!(relay.target_bitrate_kbps, 1_800);
        assert_eq!(relay.session_id, 2);
        // Both activity values share the same legacy controller. Two clean
        // reports should ramp up exactly as they would on an older client.
        let mut reference = AbrController::new(AbrConfig::default());
        for mode in [0, 99] {
            let legacy = abr.on_session_feedback(2, &report(mode), 0, 1);
            let expected = reference.on_feedback_with_path(&report(mode), 0, 1);
            assert_eq!(legacy.fps_limit, 0);
            assert_eq!(legacy.target_bitrate_kbps, expected.target_bitrate_kbps);
        }
        let mut s = report(5);
        s.stream_id = 0;
        assert_eq!(abr.on_session_feedback(2, &s, 0, 1).fps_limit, 0);
    }

    #[test]
    fn alternating_one_tick_lag_does_not_pump_the_bitrate() {
        let mut abr = AbrController::new(AbrConfig::default());
        let mut s = report(2);
        for i in 0..120 {
            s.video_lag_ms = if i % 2 == 0 { 900 } else { 0 };
            let decision = abr.on_session_feedback(1, &s, 0, 1);
            assert_eq!(decision.target_bitrate_kbps, 4000);
            assert!(!decision.force_idr);
        }
    }
}
