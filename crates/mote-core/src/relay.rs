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

use iroh::{
    EndpointAddr, RelayMode, RelayUrl, TransportAddr, Watcher,
    endpoint::{Builder, presets},
};
use std::{sync::Arc, time::Duration};
use tokio::sync::Notify;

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
                Endpoint::builder(presets::N0).relay_mode(RelayMode::Custom(map.clone()))
            }
            // No unfiltered third-party DNS/Pkarr resolvers. A custom RelayMap alone
            // does not constrain remote relay URLs learned through discovery.
            Self::Private(map) => {
                Endpoint::builder(presets::Minimal).relay_mode(RelayMode::Custom(map.clone()))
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

    pub fn alternatives(&self) -> Option<RelayMap> {
        match self {
            // Match presets::N0 exactly, including an explicitly selected staging map.
            Self::Default => Some(iroh::endpoint::default_relay_mode().relay_map()),
            Self::Private(map) | Self::Fallback(map) if map.len() > 1 => Some(map.clone()),
            _ => None,
        }
    }

    pub fn watch(&self, ep: &Endpoint) -> NetworkWatch {
        NetworkWatch::spawn(
            ep.clone(),
            self.alternatives(),
            !matches!(self, Self::Default),
        )
    }
}

/// One worker per endpoint. Interface notices coalesce while a probe is in flight.
/// Relay outage probing is independent of interface changes (e.g. server exit).
pub struct NetworkWatch {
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
        Self::spawn(ep, map, true)
    }

    fn spawn(ep: Endpoint, map: Option<RelayMap>, probe_at_start: bool) -> Self {
        let changed = Arc::new(Notify::new());
        let wake = changed.clone();
        let task = tokio::spawn(async move {
            let mut homes = ep.home_relay_status();
            let mut previously_online = homes.get().iter().any(|s| s.is_connected());
            // Don't add startup probes on a public network which has never
            // been reachable. iroh already owns ordinary initial registration.
            let mut armed = probe_at_start || previously_online;
            let mut delay = Duration::from_secs(2);
            let mut deadline = tokio::time::Instant::now() + delay;
            loop {
                tokio::select! {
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
                    _ = tokio::time::sleep_until(deadline), if armed && map.is_some() && !online(&ep) => {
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
        Self { changed, task }
    }
}

/// Only consider a known, selected relay with no other open path. A local
/// home change alone says nothing about the route the peer is using.
fn single_relay(conn: &iroh::endpoint::Connection) -> Option<(RelayUrl, u64, Duration)> {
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
    Some((url.clone(), stats.udp_rx.datagrams, stats.rtt))
}

struct Interruption {
    relay: RelayUrl,
    received: u64,
    detected: tokio::time::Instant,
    quiet: Duration,
    ready: Option<(RelayUrl, tokio::time::Instant)>,
}

impl Interruption {
    fn new(relay: RelayUrl, received: u64, rtt: Duration, now: tokio::time::Instant) -> Self {
        let quiet = rtt
            .saturating_mul(4)
            .clamp(Duration::from_millis(450), Duration::from_millis(1400));
        Self {
            relay,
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
        let grace = if client {
            Duration::from_millis(180)
        } else {
            Duration::ZERO
        };
        Some((self.detected + self.quiet).max(*since) + grace)
    }
}

pub(crate) async fn failed_route(
    config: Option<(Endpoint, RelayMap)>,
    conn: &iroh::endpoint::Connection,
    client: Option<&tokio::sync::mpsc::Sender<crate::ClientEvent>>,
) {
    let Some((ep, map)) = config else {
        return std::future::pending().await;
    };
    let mut homes = ep.home_relay_status();
    let mut previous = homes.get();
    let mut loss: Option<Interruption> = None;
    let mut wake = None;
    loop {
        let current = tokio::select! {
            event = homes.updated() => match event {
                Ok(status) => status,
                Err(_) => return std::future::pending().await,
            },
            _ = tokio::time::sleep_until(wake.unwrap_or_else(tokio::time::Instant::now)),
                if wake.is_some() => homes.get(),
        };
        wake = None;
        if let Some((url, rx, rtt)) = single_relay(conn) {
            let now = tokio::time::Instant::now();
            let here = |s: &iroh::endpoint::RelayStatus| s.url() == &url && s.is_connected();
            if current.iter().any(here)
                || !map.contains(&url)
                || loss.as_ref().is_some_and(|l| l.resumed(rx))
            {
                loss = None;
            } else {
                if loss.as_ref().is_some_and(|l| l.relay != url) {
                    loss = None;
                }
                // A healthy switch of home relay is not proof that the old
                // connection failed. Require an actual offline report for A.
                if loss.is_none()
                    && previous.iter().any(here)
                    && current.iter().any(|s| s.url() == &url && !s.is_connected())
                {
                    loss = Some(Interruption::new(url.clone(), rx, rtt, now));
                    if let Some(tx) = client {
                        let _ = tx.send(crate::ClientEvent::RelayInterrupted).await;
                    }
                }
                if let Some(l) = &mut loss {
                    let standby = current
                        .iter()
                        .find(|s| s.is_connected() && s.url() != &url && map.contains(s.url()))
                        .map(|s| s.url().clone());
                    wake = l.deadline(standby, client.is_some(), now);
                    if wake.is_some_and(|d| now >= d) {
                        if conn.close_reason().is_none() {
                            return;
                        }
                        return std::future::pending().await;
                    }
                }
            }
        } else {
            loss = None;
        }
        previous = current;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn outage_budget_overlaps_registration_and_requires_a_live_alternative() {
        let t = tokio::time::Instant::now();
        let a = "https://a.invalid".parse().unwrap();
        let b: RelayUrl = "https://b.invalid".parse().unwrap();
        let ms = Duration::from_millis;
        let mut loss = Interruption::new(a, 7, ms(12), t);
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
        let a: RelayUrl = "https://a.invalid".parse().unwrap();
        let b: RelayUrl = "https://b.invalid".parse().unwrap();
        let ms = Duration::from_millis;
        let mut loss = Interruption::new(a.clone(), 42, ms(260), t);
        assert_eq!(loss.deadline(None, true, t + ms(150)), None);
        assert!(loss.resumed(43));
        assert!(!loss.resumed(42));
        assert_eq!(
            loss.deadline(Some(b), true, t + ms(600)),
            Some(t + ms(1220))
        );
        assert_eq!(Interruption::new(a, 0, ms(2000), t).quiet, ms(1400));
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
