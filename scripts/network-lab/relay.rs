// Isolated iroh v3 wire fixture. No general-purpose listener: random loopback
// ports, ephemeral identities and exactly two allowlisted endpoint keys.
mod session;
use futures_util::{SinkExt, StreamExt};
use iroh::{
    Endpoint, EndpointAddr, PublicKey, RelayConfig, RelayMap, RelayMode, RelayProtocolVersion,
    RelayUrl, SecretKey, Signature, TransportAddr, Watcher,
    endpoint::{Connection, PortmapperConfig, presets},
};
use mote_core::relay::NetworkWatch;
use std::{
    collections::{HashMap, HashSet},
    net::Ipv4Addr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::{mpsc, oneshot},
    task::JoinSet,
    time::{sleep, timeout},
};
use tokio_websockets::{Limits, Message, ServerBuilder};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
type Peers = Arc<Mutex<RelayState>>;
const ALPN: &[u8] = b"mote-network-lab";

#[derive(Default)]
struct RelayState {
    sockets: HashMap<PublicKey, mpsc::Sender<(PublicKey, Message)>>,
    blocked: HashSet<PublicKey>,
    muted: HashSet<PublicKey>,
    dropped: usize,
    probe_paused: bool,
}

impl RelayState {
    fn discard(&mut self, source: PublicKey) -> bool {
        if self.muted.contains(&source) {
            self.dropped += 1;
            return true;
        }
        self.blocked.contains(&source)
    }
}

struct Relay {
    url: RelayUrl,
    switches: mpsc::Sender<(bool, oneshot::Sender<()>)>,
    forwarded: Arc<AtomicUsize>,
    peers: Peers,
}

impl Relay {
    async fn bind(allowed: [PublicKey; 2]) -> Result<Self> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let url: RelayUrl = format!("http://{}", listener.local_addr()?).parse()?;
        let (switches, mut updates) = mpsc::channel::<(bool, oneshot::Sender<()>)>(1);
        let relay = Self {
            url,
            switches,
            forwarded: Arc::default(),
            peers: Peers::default(),
        };
        let canonical = relay.url.signature_canonical().unwrap();
        let forwarded = relay.forwarded.clone();
        let peers = relay.peers.clone();
        tokio::spawn(async move {
            let mut running = false;
            let mut jobs = JoinSet::new();
            loop {
                tokio::select! {
                    request = updates.recv() => {
                        let Some((on, ack)) = request else { break };
                        jobs.shutdown().await;
                        peers.lock().unwrap().sockets.clear();
                        running = on;
                        let _ = ack.send(());
                    }
                    Ok((tcp, addr)) = listener.accept() => {
                        if !running || !addr.ip().is_loopback() || jobs.len() >= 12 { continue; }
                        jobs.spawn(serve(tcp, canonical.clone(), allowed, peers.clone(), forwarded.clone()));
                    }
                    Some(res) = jobs.join_next(), if !jobs.is_empty() => {
                        if let Ok(Err(_)) = res { eprintln!("fixture socket closed early"); }
                    }
                }
            }
        });
        Ok(relay)
    }

    async fn set_online(&self, online: bool) {
        let (tx, rx) = oneshot::channel();
        self.switches.send((online, tx)).await.unwrap();
        rx.await.unwrap();
    }

    fn count(&self) -> usize {
        self.forwarded.load(Ordering::Relaxed)
    }

    fn block(&self, peer: PublicKey) {
        let mut state = self.peers.lock().unwrap();
        state.blocked.insert(peer);
        // Dropping the sole sender wakes this socket's receive loop.
        state.sockets.remove(&peer);
    }

    fn mute(&self, senders: &[PublicKey]) {
        self.peers.lock().unwrap().muted = senders.iter().copied().collect();
    }

    fn dropped(&self) -> usize {
        self.peers.lock().unwrap().dropped
    }

    fn probe_paused(&self, paused: bool) {
        self.peers.lock().unwrap().probe_paused = paused;
    }
}

async fn serve(
    mut tcp: TcpStream,
    canonical: String,
    allowed: [PublicKey; 2],
    peers: Peers,
    forwarded: Arc<AtomicUsize>,
) -> Result<()> {
    tcp.set_nodelay(true)?;
    let mut req = [0; 10];
    timeout(Duration::from_secs(2), async {
        while tcp.peek(&mut req).await? < req.len() {
            sleep(Duration::from_millis(5)).await;
        }
        Ok::<_, std::io::Error>(())
    })
    .await??;
    if req.starts_with(b"GET /ping ") {
        if peers.lock().unwrap().probe_paused {
            return Ok(());
        }
        // Consume probe headers before closing the connection, avoiding TCP resets.
        timeout(Duration::from_secs(2), async {
            let mut headers = Vec::new();
            while !headers.ends_with(b"\r\n\r\n") && headers.len() < 4096 {
                headers.push(tcp.read_u8().await?);
            }
            Ok::<_, std::io::Error>(())
        })
        .await??;
        tcp.write_all(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
            .await?;
        return Ok(());
    }
    if !req.starts_with(b"GET /relay") {
        return Ok(());
    }
    let (request, mut ws) = ServerBuilder::new()
        .limits(Limits::default().max_payload_len(Some(66000)))
        .add_header("sec-websocket-protocol".parse()?, "iroh-relay-v3".parse()?)?
        .accept(tcp)
        .await?;
    let protocols = request
        .headers()
        .get("sec-websocket-protocol")
        .ok_or("missing protocol")?
        .to_str()?;
    if request.uri().path() != "/relay"
        || !protocols.split(',').any(|p| p.trim() == "iroh-relay-v3")
    {
        return Err("unexpected protocol".into());
    }
    // Verify the v3 signature bound to this test listener's URL, then accept
    // only the two fresh public keys in this process. Never persist identities.
    let challenge: [u8; 16] = rand::random();
    let mut msg = vec![0]; // ServerChallenge
    msg.extend_from_slice(&challenge);
    ws.send(Message::binary(msg)).await?;
    // v3 client auth frame: tag, 32-byte endpoint ID, signature length and signature.
    let response = timeout(Duration::from_secs(2), ws.next())
        .await?
        .ok_or("no auth")??
        .into_payload();
    if response.len() != 98 || response[0] != 1 || response[33] != 64 {
        return Err("invalid auth response".into());
    }
    let id = PublicKey::from_bytes(response[1..33].try_into()?)?;
    if !allowed.contains(&id) {
        return Err("not a test endpoint".into());
    }
    let mut verifier =
        blake3::Hasher::new_derive_key("iroh-relay handshake v3 challenge signature");
    verifier.update(&challenge);
    verifier.update(canonical.as_bytes());
    id.verify(
        verifier.finalize().as_bytes(),
        &Signature::from_bytes(response[34..].try_into()?),
    )?;
    let (sender, mut queue) = mpsc::channel(128);
    {
        let mut state = peers.lock().unwrap();
        if state.blocked.contains(&id) {
            return Ok(());
        }
        state.sockets.insert(id, sender);
    }
    ws.send(Message::binary(vec![2])).await?; // ServerConfirmsAuth

    loop {
        tokio::select! {
            outbound = queue.recv() => match outbound {
                Some((source, message)) => {
                    // Drop packets that were queued just before fault injection.
                    {
                        let mut state = peers.lock().unwrap();
                        if state.blocked.contains(&id) { break; }
                        if state.discard(source) { continue; }
                    }
                    ws.send(message).await?;
                    forwarded.fetch_add(1, Ordering::Relaxed);
                }
                None => break
            },
            incoming = ws.next() => {
                let Some(payload) = incoming.transpose()? else { break; };
                if peers.lock().unwrap().blocked.contains(&id) { break; }
                if !payload.is_binary() { break; }
                let mut frame = payload.into_payload().to_vec();
                match frame.first() {
                    Some(9) if frame.len() == 9 => {
                        frame[0] = 10; // Ping -> Pong
                        ws.send(Message::binary(frame)).await?;
                    }
                    Some(4 | 5) if frame.len() >= 34 => {
                        let dest = PublicKey::from_bytes(frame[1..33].try_into()?)?;
                        if dest == id || !allowed.contains(&dest) { return Err("unexpected peer".into()); }
                        frame[0] += 2; // ClientToRelayDatagram[Batch] -> RelayToClientDatagram[Batch]
                        frame[1..33].copy_from_slice(id.as_bytes());
                        let mut state = peers.lock().unwrap();
                        if state.discard(id) { continue; }
                        if let Some(to) = state.sockets.get(&dest) {
                            let _ = to.try_send((id, Message::binary(frame)));
                        }
                    }
                    _ => return Err("unsupported frame".into())
                }
            }
        }
    }
    Ok(())
}

async fn build(key: SecretKey, map: &RelayMap) -> Result<Endpoint> {
    let mut report = iroh::NetReportConfig::default();
    report.captive_portal_check = false;
    Ok(Endpoint::builder(presets::Minimal)
        .clear_ip_transports()
        .portmapper_config(PortmapperConfig::Disabled)
        .net_report_config(report)
        .min_relay_protocol_version(RelayProtocolVersion::V3)
        .relay_mode(RelayMode::Custom(map.clone()))
        .secret_key(key)
        .alpns(vec![ALPN.to_vec()])
        .bind()
        .await?)
}

async fn await_home(ep: &Endpoint, expected: Option<&Relay>) -> Result<()> {
    let mut status = ep.home_relay_status();
    timeout(Duration::from_secs(8), async {
        loop {
            let active = status.get();
            let online = active
                .iter()
                .filter(|s| s.is_connected())
                .collect::<Vec<_>>();
            match expected {
                Some(r) if online.len() == 1 && online[0].url() == &r.url => break,
                None if online.is_empty() => break,
                _ => sleep(Duration::from_millis(20)).await,
            }
        }
    })
    .await
    .map_err(|_| "home relay did not converge")?;
    Ok(())
}

async fn dial(
    client: &Endpoint,
    server: &Endpoint,
    relays: &[Relay],
) -> Result<(Connection, Connection)> {
    let addr = if relays.is_empty() {
        for endpoint in [client, server] {
            let bound = endpoint.bound_sockets();
            assert_eq!(bound.len(), 1);
            assert_eq!(bound[0].ip(), Ipv4Addr::LOCALHOST);
        }
        EndpointAddr::from_parts(server.id(), [TransportAddr::Ip(server.bound_sockets()[0])])
    } else {
        EndpointAddr::from_parts(
            server.id(),
            relays.iter().map(|r| TransportAddr::Relay(r.url.clone())),
        )
    };
    let (a, b) = tokio::join!(client.connect(addr, ALPN), async {
        server.accept().await.unwrap().await
    });
    Ok((a?, b?))
}

async fn echo(pair: &(Connection, Connection), sample: u8) -> Result<()> {
    exchange(pair, &[sample]).await
}

async fn exchange(pair: &(Connection, Connection), body: &[u8]) -> Result<()> {
    let (a, b) = pair;
    let (mut s, mut r) = a.open_bi().await?;
    s.write_all(body).await?;
    s.finish()?;
    let (mut s2, mut r2) = b.accept_bi().await?;
    let received = r2.read_to_end(body.len()).await?;
    if received != body {
        return Err("payload mismatch at host".into());
    }
    s2.write_all(&received).await?;
    s2.finish()?;
    if r.read_to_end(body.len()).await? != body {
        return Err("echo mismatch at client".into());
    }
    Ok(())
}

fn check_selected(pair: &(Connection, Connection), relay: &Relay) {
    for conn in [&pair.0, &pair.1] {
        assert_eq!(
            mote_core::transport::inspect_connection_path(conn).path_kind,
            3
        );
        let paths = conn.paths();
        let selected = paths
            .iter()
            .find(|p| p.is_selected())
            .expect("no selected path");
        assert_eq!(
            selected.remote_addr(),
            &TransportAddr::Relay(relay.url.clone())
        );
        assert!(paths.iter().all(|p| p.is_relay()));
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    NotifyOnly,
    Refresh,
    Watch,
}

impl Mode {
    fn guard(self, ep: &Endpoint, map: &RelayMap) -> Option<NetworkWatch> {
        (self == Mode::Watch).then(|| NetworkWatch::start(ep.clone(), Some(map.clone())))
    }

    async fn signal(self, ep: &Endpoint, map: &RelayMap) -> Result<()> {
        // Watch mode receives no synthetic interface event or explicit refresh.
        if self != Mode::Watch {
            await_home(ep, None).await?;
            ep.network_change().await;
            if self == Mode::Refresh {
                assert!(mote_core::relay::refresh_candidates(ep, map).await);
            }
        }
        Ok(())
    }
}

async fn exercise(mode: Mode) -> Result<()> {
    let a = SecretKey::generate();
    let b = SecretKey::generate();
    let allowed = [a.public(), b.public()];
    let relays = [Relay::bind(allowed).await?, Relay::bind(allowed).await?];
    let [first, second] = &relays;
    let map = RelayMap::from_iter(relays.iter().map(|r| RelayConfig::new(r.url.clone(), None)));
    first.set_online(true).await;
    let mut client = build(a.clone(), &map).await?;
    let server = build(b, &map).await?;
    let _server_watch = mode.guard(&server, &map);
    let mut client_watch = mode.guard(&client, &map);
    for ep in [&client, &server] {
        await_home(ep, Some(first)).await?;
    }
    let pair = timeout(Duration::from_secs(6), dial(&client, &server, &relays))
        .await
        .map_err(|_| "A initial dial timed out")??;
    echo(&pair, 1).await?;
    check_selected(&pair, first);
    assert!(first.count() > 0 && second.count() == 0);
    println!("A active, B unavailable, bidirectional test passed");

    let start = Instant::now();
    second.set_online(true).await;
    first.set_online(false).await;
    for ep in [&client, &server] {
        mode.signal(ep, &map).await?;
    }
    for ep in [&client, &server] {
        await_home(ep, Some(second)).await?;
    }
    println!("B home after {} ms", start.elapsed().as_millis());
    let mut current = pair;
    let registered = Instant::now();
    let before = second.count();
    // Do not dial a second connection while the original is live.
    if !matches!(
        timeout(Duration::from_secs(2), echo(&current, 2)).await,
        Ok(Ok(()))
    ) {
        let retired = Instant::now();
        let still_on_a = current.0.paths().iter().any(|p| {
            p.is_selected()
                && matches!(p.remote_addr(), TransportAddr::Relay(url) if url == &first.url)
        });
        println!(
            "legacy: original_probe_ms={} selected_A={} B_forwarded_delta={}",
            retired.duration_since(registered).as_millis(),
            still_on_a,
            second.count() - before
        );
        current.0.close(0u32.into(), b"");
        current.1.close(0u32.into(), b"");
        drop(client_watch.take());
        client.close().await;
        client = build(a.clone(), &map).await?;
        client_watch = mode.guard(&client, &map);
        await_home(&client, Some(second)).await?;
        let rebuilt = Instant::now();
        current = timeout(Duration::from_secs(8), dial(&client, &server, &relays))
            .await
            .map_err(|_| "B redial timed out")??;
        println!(
            "legacy: rebuild_ms={} handshake_ms={}",
            rebuilt.duration_since(retired).as_millis(),
            rebuilt.elapsed().as_millis()
        );
    }
    echo(&current, 3).await?;
    check_selected(&current, second);
    assert!(second.count() > 0);
    println!(
        "B selected, bidirectional test passed after {} ms",
        start.elapsed().as_millis()
    );

    second.set_online(false).await;
    for ep in [&client, &server] {
        await_home(ep, None).await?;
    }
    assert!(!matches!(
        timeout(Duration::from_millis(650), echo(&current, 4)).await,
        Ok(Ok(()))
    ));
    println!("Both relays unavailable, probe failed as expected");
    current.0.close(0u32.into(), b"");
    current.1.close(0u32.into(), b"");
    drop(client_watch.take());
    client.close().await;
    let restore = Instant::now();
    first.set_online(true).await;
    mode.signal(&server, &map).await?;
    await_home(&server, Some(first)).await?;
    println!("A host online after {} ms", restore.elapsed().as_millis());
    client = build(a, &map).await?;
    let _restored_watch = mode.guard(&client, &map);
    await_home(&client, Some(first)).await?;
    let recovered = timeout(Duration::from_secs(8), dial(&client, &server, &relays))
        .await
        .map_err(|_| "A restore dial timed out")??;
    let previous = first.count();
    echo(&recovered, 5).await?;
    assert!(first.count() > previous);
    check_selected(&recovered, first);
    println!(
        "A restored, redial and bidirectional test passed after {} ms",
        restore.elapsed().as_millis()
    );
    tokio::join!(client.close(), server.close());
    Ok(())
}

// No default wildcard sockets, relay fallback, DNS discovery or port mapping.
async fn loopback_ip() -> Result<Endpoint> {
    Ok(Endpoint::builder(presets::Minimal)
        .clear_ip_transports()
        .bind_addr("127.0.0.1:0")?
        .portmapper_config(PortmapperConfig::Disabled)
        .net_report_config(iroh::NetReportConfig::minimal())
        .relay_mode(RelayMode::Disabled)
        .alpns(vec![ALPN.to_vec()])
        .bind()
        .await?)
}

async fn compare() -> Result<()> {
    // Same application workload on each path. Recreate endpoints each round.
    for run in 1..=3 {
        for direct in [true, false] {
            let (client, server, relays) = if direct {
                (loopback_ip().await?, loopback_ip().await?, vec![])
            } else {
                let a = SecretKey::generate();
                let b = SecretKey::generate();
                let relay = Relay::bind([a.public(), b.public()]).await?;
                relay.set_online(true).await;
                let map = RelayMap::from(RelayConfig::new(relay.url.clone(), None));
                let endpoints = (build(a, &map).await?, build(b, &map).await?);
                await_home(&endpoints.0, Some(&relay)).await?;
                await_home(&endpoints.1, Some(&relay)).await?;
                (endpoints.0, endpoints.1, vec![relay])
            };
            let pair = timeout(Duration::from_secs(6), dial(&client, &server, &relays)).await??;
            echo(&pair, 0).await?;
            let label = if direct { "ip" } else { "relay" };
            for size in [64, 32768] {
                let mut samples = Vec::new();
                for sequence in 1..=20 {
                    let body = vec![sequence; size];
                    let start = Instant::now();
                    timeout(Duration::from_secs(2), exchange(&pair, &body)).await??;
                    samples.push(start.elapsed().as_micros());
                    if let Some(relay) = relays.first() {
                        check_selected(&pair, relay);
                    } else {
                        for conn in [&pair.0, &pair.1] {
                            assert_eq!(
                                mote_core::transport::inspect_connection_path(conn).path_kind,
                                1
                            );
                            let paths = conn.paths();
                            assert!(paths.iter().all(|p|matches!(p.remote_addr(),TransportAddr::Ip(s) if s.ip()==Ipv4Addr::LOCALHOST)));
                        }
                    }
                }
                samples.sort_unstable();
                println!(
                    "run={run} path={label} bytes={size} echoes={}/20 received_each_way={} median_us={} p95_us={}",
                    samples.len(),
                    size * samples.len(),
                    (samples[9] + samples[10]) as f64 / 2.0,
                    samples[18]
                );
            }
            if let Some(relay) = relays.first() {
                assert!(relay.count() > 0);
            }
            tokio::join!(client.close(), server.close());
        }
    }
    Ok(())
}

#[tokio::main(worker_threads = 2)]
async fn main() -> Result<()> {
    let mode = match std::env::args().nth(1).as_deref() {
        None => Mode::Refresh,
        Some("--notify-only") => Mode::NotifyOnly,
        Some("--legacy-watch") => Mode::Watch,
        Some(mode) if mode == "--watch" || mode.starts_with("--session") => {
            return session::exercise(mode).await;
        }
        Some("--compare") => return timeout(Duration::from_secs(90), compare()).await?,
        _ => return Err("unknown mode".into()),
    };
    timeout(Duration::from_secs(45), exercise(mode)).await?
}
