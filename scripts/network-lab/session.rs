//! Real Mote control sessions against the two in-memory, loopback-only relays.
//! There is no input injector here. Semantic markers are consumed by the test.
use super::*;
use mote_core::{ClientEvent, HostEvent, MoteClient, MoteHost, now_unix_us};
use mote_proto::v1::{
    ControlMessage, Ping, PointerInput, PointerPhase, Pong, SemanticMessage,
    control_message::Payload as Control, semantic_message::Payload as Semantic,
};
use mote_proto::{ColorSpace, FrameCodec, VideoFrameHeader, VideoFramePacket, VideoStreamKind};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Fault {
    Offline,
    Bounce,
    Cycle,
    Blackout,
    Split,
    Spare,
    Idle,
    Phone,
    Host,
    Silent,
    Up,
    Down,
    Pause,
    NoBackup,
}

pub async fn exercise(mode: &str) -> Result<()> {
    let fault = match mode {
        "--session" | "--watch" => Fault::Offline,
        "--session-bounce" => Fault::Bounce,
        "--session-blackout" => Fault::Blackout,
        "--session-cycle" => Fault::Cycle,
        "--session-idle" => Fault::Idle,
        "--session-spare" => Fault::Spare,
        "--session-split" => Fault::Split,
        "--session-phone" => Fault::Phone,
        "--session-host" => Fault::Host,
        "--session-silent" => Fault::Silent,
        "--session-up" => Fault::Up,
        "--session-down" => Fault::Down,
        "--session-pause" => Fault::Pause,
        "--session-no-backup" => Fault::NoBackup,
        _ => return Err("unknown fault".into()),
    };
    timeout(Duration::from_secs(18), run(fault))
        .await
        .map_err(|_| "session recovery timed out")?
}

struct Session<'a> {
    host: &'a MoteHost,
    client: &'a MoteClient,
    host_rx: mpsc::Receiver<HostEvent>,
    client_rx: mpsc::Receiver<ClientEvent>,
}

impl Session<'_> {
    async fn registered(&mut self, previous: Option<u64>) -> Result<u64> {
        let peer = self.client.endpoint_id();
        if previous.is_none()
            && !matches!(self.host_rx.recv().await,
                Some(HostEvent::ClientPaired { peer_id, .. }) if peer_id == peer)
        {
            return Err("first session missing its one-time pairing".into());
        }
        let id = loop {
            match self.host_rx.recv().await {
                Some(HostEvent::ClientConnected {
                    peer_id,
                    session_id,
                    ..
                }) if peer_id == peer && session_id != 0 && previous != Some(session_id) => {
                    break session_id;
                }
                Some(HostEvent::ClientDisconnected { peer_id, .. })
                    if previous.is_some() && peer_id == peer => {}
                _ => return Err("unexpected pairing, replay or session ownership".into()),
            }
        };
        match self.client_rx.recv().await {
            Some(ClientEvent::Connected { ack, .. })
                if ack.accepted && ack.requires_pairing == previous.is_none() =>
            {
                Ok(id)
            }
            _ => Err("unexpected client handshake".into()),
        }
    }

    // A false result is allowed only for the probe sent on the interrupted session.
    async fn probe(&mut self, seq: u64, outage: Option<Instant>) -> Result<bool> {
        let token = now_unix_us();
        self.client
            .send_control(ControlMessage {
                seq,
                payload: Some(Control::Ping(Ping { sent_ts_us: token })),
            })
            .await?;
        let mut answered = false;
        let mut interrupted = false;
        loop {
            tokio::select! {
                event = self.host_rx.recv() => {
                    match event {
                        Some(HostEvent::ControlReceived(ControlMessage {
                            seq: received, payload: Some(Control::Ping(ping)),
                        })) if !answered && received == seq && ping.sent_ts_us == token => {
                            answered = true;
                            self.host.send_control(ControlMessage {
                                seq,
                                payload: Some(Control::Pong(Pong {
                                    sent_ts_us: ping.sent_ts_us,
                                    recv_ts_us: now_unix_us(),
                                })),
                            }).await?;
                        }
                        Some(HostEvent::ClientDisconnected { peer_id, .. })
                            if outage.is_some() && peer_id == self.client.endpoint_id() => {}
                        _ => return Err("unexpected host event or replay while probing".into()),
                    }
                }
                event = self.client_rx.recv() => match event {
                    Some(ClientEvent::ControlReceived(ControlMessage {
                        seq: received, payload: Some(Control::Pong(pong)),
                    })) if answered && received == seq && pong.sent_ts_us == token => return Ok(true),
                    Some(ClientEvent::RelayInterrupted) if !interrupted && outage.is_some() => {
                        interrupted = true;
                        println!("session interrupted_ms={}", outage.unwrap().elapsed().as_millis());
                    }
                    Some(ClientEvent::Disconnected { reason })
                        if outage.is_some() && reason == "relay failover" => {
                            if !interrupted { println!("session peer_closed_first=1"); }
                            return Ok(false)
                        },
                    other => return Err(format!("unexpected event {other:?}").into()),
                }
            }
        }
    }

    // Deliberately withhold an action receipt. A new marker on the ordered
    // semantic stream must be the next thing delivered, even after a redial.
    async fn marker(&mut self, stream_id: u64, tap_id: u64) -> Result<()> {
        let msg = SemanticMessage {
            seq: tap_id,
            payload: Some(Semantic::PointerInput(PointerInput {
                phase: PointerPhase::Tap as i32,
                window_id: 77,
                tap_id,
                stream_id,
                ..Default::default()
            })),
        };
        self.client.send_semantic(msg.clone()).await?;
        match self.host_rx.recv().await {
            Some(HostEvent::SemanticReceived(received)) if received == msg => Ok(()),
            _ => Err("missing marker, replay or unexpected change of control owner".into()),
        }
    }

    // Transport only. The synthetic payload is not a decodable or displayed picture.
    async fn video(&mut self, original: u64, active: u64) -> Result<()> {
        let frame = |id: u32| VideoFramePacket {
            header: VideoFrameHeader {
                frame_id: id,
                gop_id: id as u16,
                is_keyframe: true,
                codec: FrameCodec::Hevc,
                color_space: ColorSpace::DisplayP3,
                stream_kind: VideoStreamKind::Window,
                capture_ts_us: now_unix_us(),
            },
            payload: vec![id as u8; 32 * 1024].into(),
        };
        if original != active {
            assert!(
                self.host
                    .try_send_video_frame_for_session(frame(301), original)
                    .is_err()
            );
        }
        let fresh = frame(302);
        self.host
            .try_send_video_frame_for_session(fresh.clone(), active)?;
        match self.client_rx.recv().await {
            Some(ClientEvent::VideoFrameReceived(pkt))
                if pkt.header == fresh.header && pkt.payload == fresh.payload =>
            {
                Ok(())
            }
            _ => Err("missing fresh media payload or stale frame".into()),
        }
    }

    async fn verify_path(&self, relay: &Relay, before: usize) -> Result<()> {
        // After replacement, the host may still be retiring its old A route.
        let pair = (
            self.client.lab_connection().ok_or("no client connection")?,
            self.host.lab_connection().ok_or("no host connection")?,
        );
        timeout(Duration::from_secs(2), async {
            while relay.count() <= before
                || [&pair.0, &pair.1].iter().any(|conn| {
                    !conn.paths().iter().any(|p| p.is_selected()
                    && matches!(p.remote_addr(), TransportAddr::Relay(url) if url == &relay.url))
                })
            {
                sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .map_err(|_| "both endpoints must select the forwarding relay")?;
        check_selected(&pair, relay);
        Ok(())
    }
}

// Observe local registration independently of the control protocol. In
// particular the client never receives a signal that the host is ready.
async fn home(ep: &Endpoint, relay: &Relay, start: Instant) -> Result<u128> {
    let mut state = ep.home_relay_status();
    loop {
        if state
            .get()
            .iter()
            .any(|s| s.is_connected() && s.url() == &relay.url)
        {
            return Ok(start.elapsed().as_millis());
        }
        state.updated().await.map_err(|_| "relay watcher ended")?;
    }
}

async fn run(fault: Fault) -> Result<()> {
    let phone = SecretKey::generate();
    let mac = SecretKey::generate();
    let allowed = [phone.public(), mac.public()];
    let a = Relay::bind(allowed).await?;
    let b = Relay::bind(allowed).await?;
    let map = RelayMap::from_iter([&a, &b].map(|r| RelayConfig::new(r.url.clone(), None)));
    a.set_online(true).await;
    let (host, host_rx) = MoteHost::bind_relay_lab(mac, map.clone()).await?;
    await_home(host.lab_endpoint(), Some(&a)).await?;
    let split = matches!(fault, Fault::Split | Fault::Spare);
    if split {
        // Keep the host's authenticated socket alive. Only hide A from
        // initial latency probes while the client chooses its own home.
        a.probe_paused(true);
        b.set_online(true).await;
    }
    let client = MoteClient::bind_relay_lab(phone, map).await?;
    let initial_client = client.lab_endpoint();
    for ep in [host.lab_endpoint(), &initial_client] {
        assert!(ep.bound_sockets().is_empty());
    }
    let initial = if split { &b } else { &a };
    await_home(&initial_client, Some(initial)).await?;
    a.probe_paused(false);
    let ticket = host.create_pairing_ticket(60).await;
    let addr = ticket.endpoint_addr;
    assert_eq!(addr.id, host.endpoint_id());
    assert!(addr.ip_addrs().next().is_none());
    let (ack, client_rx) = client
        .connect(addr.clone(), Some(ticket.pairing_token))
        .await?;
    assert!(ack.accepted && ack.requires_pairing);
    let mut session = Session {
        host: &host,
        client: &client,
        host_rx,
        client_rx,
    };
    let original = session.registered(None).await?;
    let baseline = a.count();
    session.probe(101, None).await?;
    session.verify_path(&a, baseline).await?;
    session.marker(original, 201).await?;
    await_home(host.lab_endpoint(), Some(&a)).await?;
    await_home(&initial_client, Some(initial)).await?;
    assert_eq!(b.count(), 0);
    println!(
        "session fault={fault:?} initial_home={}+A selected=A",
        if split { "B" } else { "A" }
    );

    if fault == Fault::Cycle {
        a.set_online(false).await;
        assert!(matches!(
            session.client_rx.recv().await,
            Some(ClientEvent::RelayInterrupted)
        ));
        sleep(Duration::from_millis(60)).await;
        a.set_online(true).await;
        await_home(&initial_client, Some(&a)).await?;
        await_home(host.lab_endpoint(), Some(&a)).await?;
        session.probe(1001, None).await?;
        assert!(host.is_active_session(original));
    }
    let bounce = fault == Fault::Bounce;
    let blackout = fault == Fault::Blackout;
    let retain = matches!(
        fault,
        Fault::Bounce | Fault::Pause | Fault::NoBackup | Fault::Spare
    );
    let (target, label) = if retain { (&a, "A") } else { (&b, "B") };
    if !split && !bounce && !blackout && fault != Fault::NoBackup {
        b.set_online(true).await;
    }
    // Vary the fault's phase relative to the transport sampling clock.
    if !matches!(fault, Fault::Offline | Fault::Bounce | Fault::Blackout) {
        let phase = if fault == Fault::Cycle {
            2
        } else {
            rand::random_range(0..360)
        };
        sleep(Duration::from_millis(
            phase + if fault == Fault::Idle { 2000 } else { 0 },
        ))
        .await;
        assert!(matches!(
            session.client_rx.try_recv(),
            Err(mpsc::error::TryRecvError::Empty)
        ));
        assert!(host.is_active_session(original));
        println!("session phase_ms={phase}");
    }
    let start = Instant::now();
    match fault {
        Fault::Spare => b.set_online(false).await,
        Fault::Phone => a.block(allowed[0]),
        Fault::Host => a.block(allowed[1]),
        Fault::Up => a.mute(&allowed[..1]),
        Fault::Down => a.mute(&allowed[1..]),
        Fault::Silent | Fault::Idle | Fault::Pause | Fault::NoBackup => a.mute(&allowed),
        _ => a.set_online(false).await,
    }
    if bounce {
        tokio::try_join!(
            await_home(host.lab_endpoint(), None),
            await_home(&initial_client, None),
        )?;
        sleep(Duration::from_millis(60)).await;
        a.set_online(true).await;
    }
    // While neither relay is reachable the presence of configured URLs
    // must not cause speculative redials or grant input on a new session.
    let restore = async {
        if matches!(fault, Fault::Pause | Fault::NoBackup) {
            sleep(Duration::from_millis(if fault == Fault::Pause {
                280
            } else {
                2150
            }))
            .await;
            assert_eq!(b.count(), 0);
            assert!(host.is_active_session(original));
            assert!(client.lab_connection().unwrap().close_reason().is_none());
            a.mute(&[]);
            println!(
                "session forwarding_restored_ms={}",
                start.elapsed().as_millis()
            );
        }
        if blackout {
            sleep(Duration::from_millis(850)).await;
            assert_eq!(b.count(), 0);
            assert!(host.is_active_session(original));
            assert!(client.lab_connection().unwrap().close_reason().is_none());
            b.set_online(true).await;
            println!("session standby_enabled_ms={}", start.elapsed().as_millis());
        }
        Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
    };
    let recovery = async {
        let mut active = original;
        let mut replaced = false;
        if bounce {
            // A transient outage can be shorter than the notification debounce.
            await_home(&initial_client, Some(&a)).await?;
            match session.client_rx.try_recv() {
                Ok(ClientEvent::RelayInterrupted) | Err(mpsc::error::TryRecvError::Empty) => {}
                _ => return Err("short interruption replaced the active session".into()),
            }
        } else {
            let redial = match fault {
                Fault::Idle | Fault::Cycle => {
                    // No Mote message, tap or feedback after the outage. A
                    // transport probe must detect this independently.
                    assert!(matches!(
                        session.client_rx.recv().await,
                        Some(ClientEvent::RelayInterrupted)
                    ));
                    println!("session interrupted_ms={}", start.elapsed().as_millis());
                    assert!(matches!(session.client_rx.recv().await,
                        Some(ClientEvent::Disconnected { reason }) if reason == "relay failover"));
                    true
                }
                Fault::Spare | Fault::Pause => !session.probe(102, None).await?,
                _ => !session.probe(102, Some(start)).await?,
            };
            if redial {
                println!("session disconnected_ms={}", start.elapsed().as_millis());
                // No manual close of the host, no new client, no second token,
                // and no knowledge of a new address from the host fixture.
                let (ack, events) = client.connect(addr, None).await?;
                assert!(ack.accepted && !ack.requires_pairing);
                replaced = timeout(Duration::from_millis(1), initial_client.closed())
                    .await
                    .is_ok();
                assert!(!client.lab_retiring());
                println!("session handshake_ms={}", start.elapsed().as_millis());
                session.client_rx = events;
                active = session.registered(Some(original)).await?;
            }
        }
        assert_eq!(client.endpoint_id(), allowed[0]);
        assert!(client.lab_endpoint().bound_sockets().is_empty());
        let before = target.count();
        session.probe(103, None).await?;
        let first_pong = start.elapsed().as_millis();
        println!("session pong_ms={first_pong}");
        session.verify_path(target, before).await?;
        let verified = start.elapsed().as_millis();
        session.marker(active, 202).await?;
        session.video(original, active).await?;
        let video = start.elapsed().as_millis();
        if retain {
            assert_eq!(original, active);
            // A delayed stale timeout must not replace the recovered connection.
            sleep(Duration::from_secs(1)).await;
            assert_eq!(b.count(), 0);
        }
        if fault == Fault::NoBackup {
            // Confirm automatic rollback of the temporary relay exclusion.
            await_home(&initial_client, Some(&a)).await?;
            await_home(host.lab_endpoint(), Some(&a)).await?;
        }
        if replaced {
            // A completed handshake must survive the old endpoint's final
            // cleanup, including the relay's same-identity socket turnover.
            timeout(Duration::from_secs(5), async {
                while !initial_client.is_closed() {
                    sleep(Duration::from_millis(10)).await;
                }
            })
            .await
            .map_err(|_| "old endpoint failed to drain")?;
            sleep(Duration::from_millis(300)).await;
            println!("session previous_drained=1");
        }
        session.probe(104, None).await?;
        session.marker(active, 203).await?;
        Ok::<_, Box<dyn std::error::Error + Send + Sync>>((active, first_pong, verified, video))
    };
    let (_, phone_home, mac_home, (active, first_pong, verified, video)) = tokio::try_join!(
        restore,
        home(&initial_client, target, start),
        home(host.lab_endpoint(), target, start),
        recovery,
    )?;
    if matches!(
        fault,
        Fault::Silent | Fault::Idle | Fault::Pause | Fault::NoBackup | Fault::Up | Fault::Down
    ) {
        assert!(a.dropped() > 0);
        println!("session dropped={}", a.dropped());
    }
    println!(
        "session relay={label} client_home_ms={phone_home} host_home_ms={mac_home} both_home_ms={} \
         first_fresh_pong_ms={first_pong} verified_ms={verified} session_id={original}->{active} \
         video_ms={video} paired=1 markers=3 replay=0",
        phone_home.max(mac_home),
    );
    tokio::join!(client.shutdown(), host.shutdown());
    Ok(())
}
