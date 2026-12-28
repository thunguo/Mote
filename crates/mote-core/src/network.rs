//! Transport selection is distinct from the OS interface, reachability and cost.
//! Never put an address, interface name or relay hostname in these diagnostics.
use crate::quality::Sample;
use std::{
    net::IpAddr,
    time::{Duration, Instant},
};

use iroh::{
    TransportAddr,
    endpoint::{Connection, PathEvent},
};
use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
};
use tokio_stream::StreamExt;

#[derive(Debug, Clone, Default)]
pub struct ConnectionPathInfo {
    /// 0 negotiating, 1 non-public IP, 2 other IP, 3 relay. Neither IP class proves locality.
    pub path_kind: u8,
    pub rtt_ms: u32,
    pub detail: String,
    pub route_revision: u64,
    pub relay_online: bool,
    pub sent_packets: u64,
    pub received_packets: u64,
    pub quality: Option<crate::quality::PathQuality>,
}

fn private_or_shared(ip: IpAddr) -> bool {
    match ip.to_canonical() {
        IpAddr::V4(v) => {
            v.is_private()
                || v.is_loopback()
                || v.is_link_local()
                || (v.octets()[0] == 100 && v.octets()[1] & 0xc0 == 64)
        }
        IpAddr::V6(v) => v.is_loopback() || v.is_unique_local() || v.is_unicast_link_local(),
    }
}

fn classify(addr: &TransportAddr) -> u8 {
    match addr {
        TransportAddr::Relay(_) => 3,
        TransportAddr::Ip(addr) if private_or_shared(addr.ip()) => 1,
        TransportAddr::Ip(_) => 2,
        _ => 0,
    }
}

fn describe(selected: Option<(&TransportAddr, Duration)>) -> ConnectionPathInfo {
    let path_kind = selected.map_or(0, |(addr, _)| classify(addr));
    let detail = match path_kind {
        1 => "IP direct (private/shared address)",
        2 => "IP direct",
        3 => "Relay",
        _ => "Negotiating",
    };
    let rtt = selected
        .filter(|_| path_kind != 0)
        .map_or(Duration::ZERO, |(_, rtt)| rtt);
    ConnectionPathInfo {
        path_kind,
        // Zero is the wire sentinel for no measurement.
        rtt_ms: if rtt.is_zero() {
            0
        } else {
            rtt.as_millis().clamp(1, u32::MAX as u128) as u32
        },
        detail: detail.into(),
        ..Default::default()
    }
}

pub fn inspect_connection_path(conn: &Connection) -> ConnectionPathInfo {
    snapshot(conn, 0, None)
}

fn snapshot(
    conn: &Connection,
    revision: u64,
    observer: Option<&std::sync::Mutex<crate::quality::Observer>>,
) -> ConnectionPathInfo {
    let paths = conn.paths();
    let selected = paths.iter().find(|path| path.is_selected());
    let (mut info, sample) = if let Some(path) = selected {
        let stats = path.stats();
        let mut info = describe(Some((path.remote_addr(), stats.rtt)));
        info.sent_packets = stats.udp_tx.datagrams;
        info.received_packets = stats.udp_rx.datagrams;
        let sample = observer.map(|_| Sample::new(path.id(), info.path_kind, stats));
        (info, sample)
    } else {
        (describe(None), None)
    };
    info.route_revision = revision;
    if let Some(mut observer) = observer.and_then(|o| o.try_lock().ok()) {
        let rest = paths
            .iter()
            .filter(|p| !p.is_selected())
            .map(|p| Sample::new(p.id(), classify(p.remote_addr()), p.stats()));
        info.quality = observer.observe(Instant::now(), revision, sample, rest);
    }
    info
}

/// The event stream holds no strong Connection. Each session owns its
/// revision. Missing a broadcast invalidates the baseline, never invents
/// a route. Selection comes from one path list. QUIC counters are live,
/// so a concurrent route change invalidates that comparison.
pub(crate) struct Monitored {
    pub conn: Connection,
    pub retry: Arc<std::sync::OnceLock<crate::relay::Retry>>,
    revision: Arc<AtomicU64>,
    observer: Option<std::sync::Mutex<crate::quality::Observer>>,
    task: tokio::task::JoinHandle<()>,
}

impl Monitored {
    pub fn new(conn: Connection) -> Self {
        let mut events = conn.path_events();
        let revision = Arc::new(AtomicU64::new(1));
        let generation = revision.clone();
        let task = tokio::spawn(async move {
            while let Some(event) = events.next().await {
                if matches!(event, PathEvent::Selected { .. } | PathEvent::Lagged { .. }) {
                    generation.fetch_add(1, Ordering::Relaxed);
                }
            }
        });
        Self {
            conn,
            retry: Arc::default(),
            revision,
            observer: crate::quality::Observer::from_env().map(std::sync::Mutex::new),
            task,
        }
    }

    pub fn record_video_lag(&self, ms: u32) {
        if let Some(mut observer) = self.observer.as_ref().and_then(|s| s.try_lock().ok()) {
            observer.record_lag(self.revision.load(Ordering::Relaxed), ms);
        }
    }

    pub fn snapshot(&self) -> ConnectionPathInfo {
        let revision = self.revision.load(Ordering::Relaxed);
        let info = snapshot(&self.conn, revision, self.observer.as_ref());
        let latest = self.revision.load(Ordering::Relaxed);
        if latest != revision {
            // Return current transport only. The next poll rebuilds the baseline.
            return snapshot(&self.conn, latest, None);
        }
        info
    }
}

impl Drop for Monitored {
    fn drop(&mut self) {
        self.task.abort();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selection_is_required_and_addresses_never_leave_diagnostics() {
        assert_eq!(describe(None).path_kind, 0);
        assert_eq!(describe(None).rtt_ms, 0);
        for (ip, expected) in [
            ("10.2.3.4", 1),
            ("100.64.0.1", 1),
            ("100.127.255.255", 1),
            ("100.128.0.1", 2),
            ("::ffff:192.168.1.9", 1),
            ("fd00::15", 1),
            ("fe80::1", 1),
            ("2001:db8::7", 2),
        ] {
            let addr = TransportAddr::Ip((ip.parse::<IpAddr>().unwrap(), 4000).into());
            let report = describe(Some((&addr, Duration::from_micros(40))));
            assert_eq!(report.path_kind, expected);
            assert_eq!(report.rtt_ms, 1);
            assert!(!report.detail.contains(ip) && !report.detail.contains("LAN"));
        }
        let relay = TransportAddr::Relay("https://example.invalid".parse().unwrap());
        let report = describe(Some((&relay, Duration::from_millis(143))));
        assert_eq!((report.path_kind, report.rtt_ms), (3, 143));
        assert_eq!(report.detail, "Relay");
    }
}
