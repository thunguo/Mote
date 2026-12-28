//! Local relay policy. Never include raw configuration in diagnostics or errors.
use iroh::{Endpoint, RelayMap};

/// Re-evaluate a multi-home outage without adding any address, replacing
/// authorization or creating a second Mote control connection.
pub async fn refresh_candidates(endpoint: &Endpoint, map: &RelayMap) -> bool {
    if map.len() < 2 {
        return false;
    }
    let Some(url) = map.urls::<Vec<_>>().into_iter().next() else {
        return false;
    };
    let Some(config) = map.get(&url) else {
        return false;
    };
    endpoint.insert_relay(url, config).await;
    true
}

use bytes::Bytes;
use iroh::endpoint::{Connection, PathId, RelayStatus};
use iroh::{
    EndpointAddr, RelayMode, RelayUrl, TransportAddr, Watcher,
    endpoint::{Builder, presets},
};
use std::{sync::Arc, time::Duration};
use tokio::{
    sync::{Notify, mpsc},
    time::Instant,
};
use tokio_stream::StreamExt;

// RelayMap::clone shares its mutable entries. Never let a local, temporary
// withdrawal change the configured allowlist or a second endpoint.
pub(crate) fn live_map(map: &RelayMap) -> RelayMap {
    map.relays::<Vec<_>>().into_iter().collect()
}

use crate::MoteError;

#[derive(serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
struct SavedPolicy {
    mode: u8,
    urls: String,
}

/// Preserve the old single-URL bridge and let a client validate before replacing a working config.
pub fn make_config(mode: u8, urls: String) -> Result<Option<String>, MoteError> {
    if mode == 0 {
        return Ok(None);
    }
    let saved = SavedPolicy { mode, urls };
    Policy::validated(&saved)?;
    serde_json::to_string(&saved)
        .map(Some)
        .map_err(|_| invalid())
}

fn invalid() -> MoteError {
    MoteError::Transport("invalid relay configuration".into())
}

pub(crate) enum Policy {
    Disabled,
    Default,
    Fallback(RelayMap),
    Private(RelayMap),
}

impl Policy {
    pub fn parse(enabled: bool, raw: Option<&str>) -> Result<Self, MoteError> {
        if !enabled {
            return Ok(Self::Disabled);
        }
        let Some(raw) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
            return Ok(Self::Default);
        };
        // Legacy single-node installs must never silently expand to public relays.
        let saved = if raw.starts_with('{') {
            serde_json::from_str(raw).map_err(|_| invalid())?
        } else {
            SavedPolicy {
                mode: 2,
                urls: raw.to_owned(),
            }
        };
        Self::validated(&saved)
    }

    fn validated(saved: &SavedPolicy) -> Result<Self, MoteError> {
        let mut urls = Vec::new();
        for raw in saved
            .urls
            .split([',', '\n'])
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if raw.contains(char::is_whitespace)
                || raw.contains('\\')
                || !(raw.starts_with("https://") || raw.starts_with("http://"))
            {
                return Err(invalid());
            }
            let url: RelayUrl = raw.parse().map_err(|_| invalid())?;
            if url.host_str().is_none()
                || !url.username().is_empty()
                || url.password().is_some()
                || url.query().is_some()
                || url.fragment().is_some()
                || url.port() == Some(0)
            {
                return Err(invalid());
            }
            urls.push(url);
        }
        if urls.is_empty() {
            return Err(invalid());
        }
        let map = urls.into_iter().collect::<RelayMap>();
        match saved.mode {
            1 => {
                map.extend(&RelayMode::Default.relay_map());
                Ok(Self::Fallback(map))
            }
            2 => Ok(Self::Private(map)),
            _ => Err(invalid()),
        }
    }

    pub fn builder(&self) -> Builder {
        match self {
            Self::Disabled => Endpoint::builder(presets::Minimal).relay_mode(RelayMode::Disabled),
            Self::Default => Endpoint::builder(presets::N0),
            Self::Fallback(map) => {
                Endpoint::builder(presets::N0).relay_mode(RelayMode::Custom(live_map(map)))
            }
            // No unfiltered third-party DNS/Pkarr resolvers. A custom RelayMap alone
            // does not constrain remote relay URLs learned through discovery.
            Self::Private(map) => {
                Endpoint::builder(presets::Minimal).relay_mode(RelayMode::Custom(live_map(map)))
            }
        }
    }

    pub fn allow_mdns(&self) -> bool {
        !matches!(self, Self::Private(_))
    }

    pub fn destination(&self, mut addr: EndpointAddr) -> EndpointAddr {
        match self {
            Self::Private(map) => {
                addr.addrs.retain(TransportAddr::is_ip);
                addr.addrs
                    .extend(map.urls::<Vec<_>>().into_iter().map(TransportAddr::Relay));
            }
            Self::Disabled => addr.addrs.retain(|a| !a.is_relay()),
            _ => (),
        }
        addr
    }

    // On a trusted reconnect the saved address may refer only to the failed
    // relay. Private mode already added every permitted candidate.
    pub fn include_online_relay(&self, ep: &Endpoint, addr: &mut EndpointAddr) {
        if !matches!(self, Self::Private(_))
            && let Some(map) = self.alternatives()
        {
            for status in ep.home_relay_status().get() {
                if status.is_connected() && map.contains(status.url()) {
                    addr.addrs
                        .insert(TransportAddr::Relay(status.url().clone()));
                }
            }
        }
    }

    // A remote host can register on C while our endpoint picks B. Only
    // expand a trusted failover attempt, never a normal or first-time dial.
    pub(crate) fn retry_after_silence(&self, addr: &mut EndpointAddr, failed: &RelayUrl) {
        addr.addrs.remove(&TransportAddr::Relay(failed.clone()));
        if !matches!(self, Self::Private(_))
            && let Some(map) = self.alternatives()
        {
            addr.addrs.extend(
                map.urls::<Vec<_>>()
                    .into_iter()
                    .filter(|u| u != failed)
                    .take(4)
                    .map(TransportAddr::Relay),
            );
        }
    }

    pub fn alternatives(&self) -> Option<RelayMap> {
        match self {
            // Match presets::N0 exactly, including an explicitly selected staging map.
            Self::Default => Some(iroh::endpoint::default_relay_mode().relay_map()),
            Self::Private(map) | Self::Fallback(map) if map.len() > 1 => Some(map.clone()),
            _ => None,
        }
    }

    pub fn watch(&self, ep: &Endpoint) -> NetworkWatch {
        self.watch_with_signal(ep, Arc::default())
    }

    pub fn watch_with_signal(&self, ep: &Endpoint, changed: Arc<Notify>) -> NetworkWatch {
        NetworkWatch::spawn(
            ep.clone(),
            changed,
            self.alternatives(),
            !matches!(self, Self::Default),
        )
    }
}

#[derive(Clone)]
pub(crate) struct Failover {
    ep: Endpoint,
    allowed: RelayMap,
    avoid: mpsc::Sender<Withdrawal>,
}

/// One worker per endpoint. Interface notices coalesce while a probe is in flight.
/// Relay outage probing is independent of interface changes (e.g. server exit).
pub struct NetworkWatch {
    pub(crate) failover: Option<Failover>,
    pub changed: Arc<Notify>,
    task: tokio::task::JoinHandle<()>,
}

impl Drop for NetworkWatch {
    fn drop(&mut self) {
        self.task.abort();
    }
}

pub(crate) fn online(ep: &Endpoint) -> bool {
    ep.home_relay_status()
        .get()
        .iter()
        .any(|s| s.is_connected())
}

impl NetworkWatch {
    pub fn start(ep: Endpoint, map: Option<RelayMap>) -> Self {
        Self::spawn(ep, Arc::default(), map, true)
    }

    fn spawn(
        ep: Endpoint,
        changed: Arc<Notify>,
        map: Option<RelayMap>,
        probe_at_start: bool,
    ) -> Self {
        let wake = changed.clone();
        let (avoid, mut requests) = mpsc::channel::<Withdrawal>(1);
        let failover = map.clone().map(|allowed| Failover {
            ep: ep.clone(),
            allowed,
            avoid,
        });
        let task = tokio::spawn(async move {
            let mut homes = ep.home_relay_status();
            let mut withheld = None;
            let mut restore = Instant::now();
            let mut reprobe = restore;
            let mut retry = restore;
            let mut previously_online = homes.get().iter().any(|s| s.is_connected());
            // Don't add startup probes on a public network which has never
            // been reachable. iroh already owns ordinary initial registration.
            let mut armed = probe_at_start || previously_online;
            let mut delay = Duration::from_secs(2);
            let mut deadline = tokio::time::Instant::now() + delay;
            loop {
                tokio::select! {
                    _ = ep.closed() => break,
                    // A relay can answer HTTP and keep its registration even
                    // when it no longer forwards a single packet. Temporarily
                    // exclude it from local selection, never from policy. This
                    // worker owns rollback even if the session is cancelled.
                    Some(request) = requests.recv(), if map.is_some() => {
                        let url = request.path.relay.clone();
                        if withheld.is_none() && Instant::now() >= retry
                            && map.as_ref().is_some_and(|m| m.len() > 1 && m.contains(&url))
                            && !homes.get().iter().any(|s| s.is_connected() && s.url() != &url)
                            && request.still_stalled()
                            && let Some(config) = ep.remove_relay(&url).await {
                            withheld = Some((url, config));
                            restore = Instant::now() + Duration::from_millis(1800);
                            retry = restore + Duration::from_secs(3);
                            reprobe = Instant::now() + Duration::from_millis(350);
                        }
                    }
                    // If the standby was also offline, recheck only a
                    // remaining candidate. Never reinsert the withdrawn URL.
                    _ = tokio::time::sleep_until(reprobe), if withheld.is_some() && !online(&ep) => {
                        if let (Some((bad, _)), Some(map)) = (&withheld, &map)
                            && let Some(url) = map.urls::<Vec<_>>().into_iter().find(|u| u != bad)
                            && let Some(config) = map.get(&url) {
                            ep.insert_relay(url, config).await;
                        }
                        reprobe = Instant::now() + Duration::from_millis(500);
                    }
                    _ = tokio::time::sleep_until(restore), if withheld.is_some() => {
                        if let Some((url, config)) = withheld.take() {
                            ep.insert_relay(url, config).await;
                        }
                    }
                    _ = wake.notified() => {
                        tokio::time::sleep(Duration::from_millis(150)).await;
                        ep.network_change().await;
                    }
                    event = homes.updated(), if map.is_some() => {
                        let Ok(homes) = event else { break };
                        let connected = homes.iter().any(|s| s.is_connected());
                        armed |= connected;
                        if previously_online && !connected {
                            // First recheck is relative to the outage, not to initial
                            // registration. Repeated failures cannot restart this timer.
                            deadline = tokio::time::Instant::now() + Duration::from_millis(150);
                            delay = Duration::from_millis(250);
                        }
                        previously_online = connected;
                    }
                    _ = tokio::time::sleep_until(deadline), if armed && map.is_some() && withheld.is_none() && !online(&ep) => {
                        if let Some(map) = &map {
                            if !online(&ep) {
                                refresh_candidates(&ep, map).await;
                            }
                        }
                        delay = (delay * 2).min(Duration::from_secs(60));
                        deadline = tokio::time::Instant::now() + delay;
                    }
                }
            }
        });
        Self {
            changed,
            task,
            failover,
        }
    }
}

#[derive(Clone)]
struct Route {
    relay: RelayUrl,
    id: PathId,
    rx: u64,
    acks: u64,
    sent: u64,
    rtt: Duration,
}

impl Route {
    // Never displace another open route or infer the chosen relay from home.
    fn only(conn: &Connection) -> Option<Self> {
        let paths = conn.paths();
        let mut paths = paths.iter();
        let path = paths.next()?;
        if paths.next().is_some() || !path.is_selected() {
            return None;
        }
        let TransportAddr::Relay(url) = path.remote_addr() else {
            return None;
        };
        let stats = path.stats();
        Some(Self {
            relay: url.clone(),
            id: path.id(),
            rx: stats.udp_rx.datagrams,
            acks: stats.frame_rx.acks.saturating_add(stats.frame_rx.path_acks),
            sent: stats.frame_tx.datagram,
            rtt: stats.rtt,
        })
    }

    fn same(&self, other: &Self) -> bool {
        self.id == other.id && self.relay == other.relay
    }
}

struct Withdrawal {
    conn: Connection,
    path: Route,
}

impl Withdrawal {
    fn still_stalled(&self) -> bool {
        self.conn.close_reason().is_none()
            && Route::only(&self.conn)
                .is_some_and(|p| self.path.same(&p) && self.path.acks == p.acks)
    }
}

struct Interruption {
    received: u64,
    silent: bool,
    detected: Instant,
    quiet: Duration,
    ready: Option<(RelayUrl, tokio::time::Instant)>,
}

impl Interruption {
    fn new(received: u64, rtt: Duration, now: Instant) -> Self {
        let quiet = rtt
            .saturating_mul(4)
            .clamp(Duration::from_millis(450), Duration::from_millis(1400));
        Self {
            silent: false,
            received,
            detected: now,
            quiet,
            ready: None,
        }
    }

    // Even a packet before B registers cancels this fast path. Later
    // silence on a recovered, idle session must not trigger a redial.
    fn resumed(&self, rx: u64) -> bool {
        rx != self.received
    }

    // Both clocks run during candidate discovery. Never spend another full
    // timeout waiting for A after the endpoint has already attached to B.
    fn deadline(
        &mut self,
        standby: Option<RelayUrl>,
        client: bool,
        now: tokio::time::Instant,
    ) -> Option<tokio::time::Instant> {
        if self.ready.as_ref().map(|(url, _)| url) != standby.as_ref() {
            self.ready = standby.map(|url| (url, now));
        }
        let (_, since) = self.ready.as_ref()?;
        // Give the peer time to retire the old path. iroh shares the selection
        // across concurrent connections to the same peer.
        if client && self.silent {
            // The host is probing on a different clock. Overlap its grace
            // period with local registration instead of serialising them.
            return Some((self.detected + INTERVAL * 2).max(*since + INTERVAL));
        }
        let grace = if client { INTERVAL } else { Duration::ZERO };
        Some((self.detected + self.quiet).max(*since) + grace)
    }
}

// QUIC DATAGRAM is reserved for liveness here. One byte elicits a transport
// ACK even from an older peer. Ordinary stream traffic already produces ACKs.
// Do not send probes on other routes or interpret ACKs as an input receipt.
const INTERVAL: Duration = Duration::from_millis(180);

struct Probe {
    base: Route,
    since: Instant,
    next: Instant,
    attempts: u8,
}

impl Probe {
    fn start(base: Route, now: Instant) -> Self {
        Self {
            base,
            since: now,
            next: now + INTERVAL,
            attempts: 0,
        }
    }

    fn advanced(&self, path: &Route, now: Instant) -> bool {
        self.base.acks != path.acks
            || self.base.sent > path.sent
            || now.saturating_duration_since(self.next) > INTERVAL * 2
    }

    fn stalled(&self, path: &Route, now: Instant) -> bool {
        // Count actual QUIC frames as well as separate timer ticks. A full
        // queue, an app suspension, or an idle picture is not an outage.
        self.attempts >= 3
            && path.sent.saturating_sub(self.base.sent) >= 3
            && now.saturating_duration_since(self.since)
                >= path.rtt.saturating_mul(4).max(INTERVAL * 4)
    }
}

// This hint belongs to one retired control connection. It is consumed
// only by an immediate, trusted retry to the same endpoint identity.
pub(crate) struct Retry {
    at: Instant,
    pub stale: Option<RelayUrl>,
    measured: Duration,
}

impl Retry {
    fn initial_rtt(&self, now: Instant) -> Option<Duration> {
        // The new route is unknown. Only shorten the initial QUIC loss
        // timer on a recently responsive, low-latency peer. Leave ample
        // room above the last sample and let QUIC use real samples ASAP.
        (now.saturating_duration_since(self.at) <= Duration::from_secs(3)
            && !self.measured.is_zero()
            && self.measured <= Duration::from_millis(100))
        .then_some(Duration::from_millis(200))
    }

    pub(crate) fn options(&self) -> iroh::endpoint::ConnectOptions {
        use iroh::endpoint::{ConnectOptions, QuicTransportConfig};
        let opts = ConnectOptions::default();
        match self.initial_rtt(Instant::now()) {
            Some(rtt) => {
                opts.with_transport_config(QuicTransportConfig::builder().initial_rtt(rtt).build())
            }
            None => opts,
        }
    }
}

pub(crate) async fn failed_route(
    config: Option<Failover>,
    conn: &Connection,
    client: Option<&mpsc::Sender<crate::ClientEvent>>,
) -> Retry {
    // No DATAGRAM carries application data. Drain even on single-relay
    // endpoints which may be receiving a multi-relay peer's probes.
    let drain = async {
        while conn.read_datagram().await.is_ok() {}
        std::future::pending().await
    };
    tokio::select! {
        never = drain => never,
        failure = watch_route(config, conn, client) => failure,
    }
}

async fn watch_route(
    config: Option<Failover>,
    conn: &Connection,
    client: Option<&mpsc::Sender<crate::ClientEvent>>,
) -> Retry {
    let Some(Failover { ep, allowed, avoid }) = config else {
        return std::future::pending().await;
    };
    let mut homes = ep.home_relay_status();
    let mut paths = conn.path_events();
    let mut previous = homes.get();
    let mut loss: Option<Interruption> = None;
    let mut probe: Option<Probe> = None;
    let mut wake = Some(Instant::now());
    let mut warned = false;
    loop {
        let current = tokio::select! {
            event = homes.updated() => match event {
                Ok(status) => status,
                Err(_) => return std::future::pending().await,
            },
            event = paths.next() => {
                if event.is_none() { return std::future::pending().await; }
                probe = None;
                homes.get()
            }
            _ = tokio::time::sleep_until(wake.unwrap_or_else(Instant::now)), if wake.is_some() => homes.get(),
        };
        let Some(path) = Route::only(conn).filter(|s| allowed.contains(&s.relay)) else {
            previous = current;
            probe = None;
            loss = None;
            warned = false;
            wake = None;
            continue;
        };
        let now = Instant::now();
        if probe.as_ref().is_some_and(|p| !p.base.same(&path)) {
            probe = None;
        }
        let p = probe.get_or_insert_with(|| {
            loss = None;
            warned = false;
            Probe::start(path.clone(), now)
        });
        let here = |s: &RelayStatus| s.url() == &path.relay && s.is_connected();
        let standby = current
            .iter()
            .find(|s| s.is_connected() && s.url() != &path.relay && allowed.contains(s.url()))
            .map(|s| s.url().clone());
        if p.advanced(&path, now) {
            if path.acks > p.base.acks && (current.iter().any(here) || p.attempts > 0) {
                warned = false;
            }
            loss = None;
            *p = Probe::start(path.clone(), now);
        }
        if loss
            .as_ref()
            .is_some_and(|l| !l.silent && (l.resumed(path.rx) || current.iter().any(here)))
        {
            loss = None;
        }
        if loss.is_none()
            && previous.iter().any(here)
            && current
                .iter()
                .any(|s| s.url() == &path.relay && !s.is_connected())
        {
            // An explicit online -> offline edge starts a new episode,
            // even if the previous bounce was shorter than one probe tick.
            warned = false;
            loss = Some(Interruption::new(path.rx, path.rtt, now));
        }
        if now >= p.next {
            p.next = now + INTERVAL;
            if p.stalled(&path, now) {
                if loss.is_none() {
                    let mut l = Interruption::new(path.rx, path.rtt, now);
                    l.quiet = Duration::ZERO;
                    l.silent = true;
                    loss = Some(l);
                }
                if standby.is_none() {
                    let _ = avoid.try_send(Withdrawal {
                        conn: conn.clone(),
                        path: path.clone(),
                    });
                }
            }
            if conn.send_datagram(Bytes::from_static(b"M")).is_ok() {
                p.attempts = p.attempts.saturating_add(1);
            }
        }
        wake = Some(p.next);
        if let Some(l) = &mut loss {
            if !warned {
                if let Some(tx) = client {
                    let _ = tx.send(crate::ClientEvent::RelayInterrupted).await;
                }
                warned = true;
            }
            if let Some(deadline) = l.deadline(standby, client.is_some(), now) {
                if now >= deadline {
                    if conn.close_reason().is_some() {
                        return std::future::pending().await;
                    }
                    return Retry {
                        at: now,
                        stale: l.silent.then_some(path.relay),
                        measured: if path.acks > 0 {
                            path.rtt
                        } else {
                            Duration::ZERO
                        },
                    };
                }
                wake = Some(deadline.min(p.next));
            }
        }
        previous = current;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn route() -> Route {
        Route {
            relay: "https://a.invalid".parse().unwrap(),
            id: PathId::from(1u32),
            rx: 12,
            acks: 7,
            sent: 5,
            rtt: Duration::from_millis(10),
        }
    }

    #[test]
    fn faster_initial_probe_requires_recent_low_rtt() {
        let at = Instant::now();
        let mut retry = Retry {
            at,
            stale: None,
            measured: Duration::ZERO,
        };
        assert_eq!(retry.initial_rtt(at), None);
        retry.measured = Duration::from_millis(70);
        assert_eq!(retry.initial_rtt(at), Some(Duration::from_millis(200)));
        assert_eq!(retry.initial_rtt(at + Duration::from_secs(4)), None);
        retry.measured = Duration::from_millis(130);
        assert_eq!(retry.initial_rtt(at), None);
    }

    #[test]
    fn silence_requires_three_transmitted_datagrams_and_a_full_rtt_budget() {
        let t = Instant::now();
        let mut path = route();
        let mut p = Probe::start(path.clone(), t);
        p.attempts = 3;
        let now = t + INTERVAL * 4;
        assert!(!p.stalled(&path, now));
        path.sent += 3;
        assert!(!p.stalled(&path, now - Duration::from_millis(1)));
        assert!(p.stalled(&path, now));
        path.rtt = Duration::from_millis(400);
        assert!(!p.stalled(&path, now));
        assert!(p.stalled(&path, t + Duration::from_millis(1600)));
    }

    #[test]
    fn one_way_rx_is_not_an_ack_and_stale_evidence_is_discarded() {
        let t = Instant::now();
        let mut path = route();
        let p = Probe::start(path.clone(), t);
        path.rx += 44;
        assert!(!p.advanced(&path, t + INTERVAL));
        path.acks += 1;
        assert!(p.advanced(&path, t + INTERVAL));
        path = route();
        assert!(p.advanced(&path, t + Duration::from_secs(3)));
        path.sent -= 1;
        assert!(p.advanced(&path, t + INTERVAL));
        path.id = PathId::from(2u32);
        assert!(!p.base.same(&path));
    }

    #[test]
    fn withdrawal_is_local_to_one_live_endpoint() {
        let policy = RelayMap::try_from_iter(["https://a.invalid", "https://b.invalid"]).unwrap();
        let phone = live_map(&policy);
        let host = live_map(&policy);
        let a = route().relay;
        let old = phone.remove(&a).unwrap();
        assert!(!phone.contains(&a));
        assert!(host.contains(&a) && policy.contains(&a));
        phone.insert(a, old);
        assert_eq!(phone, policy);
    }

    #[test]
    fn trusted_retry_can_reach_a_different_home_without_reintroducing_a() {
        let map = RelayMap::try_from_iter([
            "https://a.invalid",
            "https://b.invalid",
            "https://c.invalid",
        ])
        .unwrap();
        let id = iroh::SecretKey::generate().public();
        let a = route().relay;
        let b: RelayUrl = "https://b.invalid".parse().unwrap();
        for policy in [Policy::Private(map.clone()), Policy::Fallback(map.clone())] {
            let mut addr = policy.destination(
                EndpointAddr::new(id)
                    .with_ip_addr("127.0.0.1:9876".parse().unwrap())
                    .with_relay_url(a.clone())
                    .with_relay_url(b.clone()),
            );
            policy.retry_after_silence(&mut addr, &a);
            assert_eq!(addr.id, id);
            assert_eq!(addr.ip_addrs().count(), 1);
            assert_eq!(addr.relay_urls().count(), 2);
            assert!(addr.relay_urls().all(|r| r != &a && map.contains(r)));
            assert!(map.contains(&a));
        }
    }

    #[test]
    fn silent_failure_allows_the_peer_to_catch_up_during_registration() {
        let t = Instant::now();
        let b: RelayUrl = "https://b.invalid".parse().unwrap();
        let mut l = Interruption::new(1, Duration::ZERO, t);
        l.silent = true;
        l.quiet = Duration::ZERO;
        assert_eq!(l.deadline(None, true, t), None);
        assert_eq!(l.deadline(Some(b.clone()), true, t), Some(t + INTERVAL * 2));
        assert_eq!(l.deadline(Some(b.clone()), false, t), Some(t));
        assert_eq!(l.deadline(None, true, t + INTERVAL), None);
        assert_eq!(
            l.deadline(Some(b), true, t + INTERVAL * 3),
            Some(t + INTERVAL * 4)
        );
    }

    #[test]
    fn outage_budget_overlaps_registration_and_requires_a_live_alternative() {
        let t = tokio::time::Instant::now();
        let b: RelayUrl = "https://b.invalid".parse().unwrap();
        let ms = Duration::from_millis;
        let mut loss = Interruption::new(7, ms(12), t);
        assert_eq!(loss.deadline(None, true, t + ms(500)), None);
        let online = t + ms(560);
        assert_eq!(
            loss.deadline(Some(b.clone()), true, online),
            Some(online + ms(180))
        );
        assert_eq!(
            loss.deadline(Some(b.clone()), true, online + ms(90)),
            Some(online + ms(180))
        );
        // The old relay cannot trigger a dial if the alternate also vanished.
        assert_eq!(loss.deadline(None, true, online + ms(110)), None);
        assert_eq!(
            loss.deadline(Some(b.clone()), false, t + ms(900)),
            Some(t + ms(900))
        );
        assert!(loss.resumed(8));
    }

    #[test]
    fn slow_paths_have_a_bounded_rtt_budget_and_early_progress_cancels_it() {
        let t = tokio::time::Instant::now();
        let b: RelayUrl = "https://b.invalid".parse().unwrap();
        let ms = Duration::from_millis;
        let mut loss = Interruption::new(42, ms(260), t);
        assert_eq!(loss.deadline(None, true, t + ms(150)), None);
        assert!(loss.resumed(43));
        assert!(!loss.resumed(42));
        assert_eq!(
            loss.deadline(Some(b), true, t + ms(600)),
            Some(t + ms(1220))
        );
        assert_eq!(Interruption::new(0, ms(2000), t).quiet, ms(1400));
    }

    #[test]
    fn only_multi_relay_policies_enable_failover() {
        assert!(Policy::Disabled.alternatives().is_none());
        assert!(
            Policy::parse(true, Some("https://a.invalid"))
                .unwrap()
                .alternatives()
                .is_none()
        );
        assert!(Policy::Default.alternatives().unwrap().len() > 1);
        let cfg = make_config(2, "https://a.invalid,https://b.invalid".into()).unwrap();
        assert_eq!(
            Policy::parse(true, cfg.as_deref())
                .unwrap()
                .alternatives()
                .unwrap()
                .len(),
            2
        );
    }

    #[test]
    fn invalid_or_empty_private_list_never_downgrades() {
        for raw in [
            "",
            "bogus",
            "https://a.invalid,\nnope",
            "https://name:secret@a.invalid",
            "https://a.invalid/?q=x",
            "ftp://a.invalid",
            "http://127.0.0.1:0",
        ] {
            assert!(make_config(2, raw.into()).is_err());
        }
        assert!(Policy::parse(true, Some("{broken")).is_err());
        assert!(make_config(3, "https://a.invalid".into()).is_err());
        assert_eq!(make_config(0, String::new()).unwrap(), None);
    }

    #[test]
    fn private_filters_qr_cached_and_bare_identity_addresses() {
        let id = iroh::SecretKey::generate().public();
        let cached = EndpointAddr::new(id)
            .with_ip_addr("127.0.0.1:4312".parse().unwrap())
            .with_relay_url("https://forbidden.invalid".parse().unwrap());
        let cfg = make_config(
            2,
            "https://a.invalid, https://b.invalid\nhttps://a.invalid/".into(),
        )
        .unwrap();
        let policy = Policy::parse(true, cfg.as_deref()).unwrap();
        assert!(!policy.allow_mdns());
        for input in [EndpointAddr::new(id), cached.clone()] {
            let n = input.ip_addrs().count();
            let actual = policy.destination(input);
            assert_eq!(n, actual.ip_addrs().count());
            assert_eq!(actual.relay_urls().count(), 2);
            assert!(
                !actual
                    .relay_urls()
                    .any(|x| x.to_string().contains("forbidden"))
            );
        }
        let legacy = Policy::parse(true, Some("https://a.invalid")).unwrap();
        assert!(!legacy.allow_mdns());
        assert_eq!(legacy.destination(cached).relay_urls().count(), 1);
        let cfg = make_config(1, "https://a.invalid".into()).unwrap();
        let Policy::Fallback(map) = Policy::parse(true, cfg.as_deref()).unwrap() else {
            panic!()
        };
        assert!(map.len() > 1);
        assert!(map.contains(&"https://a.invalid".parse().unwrap()));
    }
}
