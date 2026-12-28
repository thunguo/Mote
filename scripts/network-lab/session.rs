//! Real Mote control sessions against the two in-memory, loopback-only relays.
//! There is no input injector here. Semantic markers are consumed by the test.
use super::*;
use mote_core::{ClientEvent, HostEvent, MoteClient, MoteHost, now_unix_us};
use mote_proto::v1::{
    ControlMessage, Ping, PointerInput, PointerPhase, Pong, SemanticMessage,
    control_message::Payload as Control, semantic_message::Payload as Semantic,
};
use mote_proto::{ColorSpace, FrameCodec, VideoFrameHeader, VideoFramePacket, VideoStreamKind};

pub async fn exercise() -> Result<()> {
    timeout(Duration::from_secs(30), run(false, false))
        .await
        .map_err(|_| "session failover timed out")?
}

pub async fn bounce() -> Result<()> {
    timeout(Duration::from_secs(30), run(true, false))
        .await
        .map_err(|_| "short A interruption timed out")?
}

pub async fn blackout() -> Result<()> {
    timeout(Duration::from_secs(30), run(false, true))
        .await
        .map_err(|_| "dual relay outage timed out")?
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
    async fn probe(&mut self, seq: u64, allow_failover: bool) -> Result<bool> {
        let token = now_unix_us();
        self.client
            .send_control(ControlMessage {
                seq,
                payload: Some(Control::Ping(Ping { sent_ts_us: token })),
            })
            .await?;
        let mut answered = false;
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
                            if allow_failover && peer_id == self.client.endpoint_id() => {}
                        _ => return Err("unexpected host event or replay while probing".into()),
                    }
                }
                event = self.client_rx.recv() => match event {
                    Some(ClientEvent::ControlReceived(ControlMessage {
                        seq: received, payload: Some(Control::Pong(pong)),
                    })) if answered && received == seq && pong.sent_ts_us == token => return Ok(true),
                    Some(ClientEvent::Disconnected { reason })
                        if allow_failover && reason == "relay failover" => return Ok(false),
                    _ => return Err("unexpected disconnect, stale pong or repeated interruption".into()),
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

async fn run(bounce: bool, blackout: bool) -> Result<()> {
    let phone = SecretKey::generate();
    let mac = SecretKey::generate();
    let allowed = [phone.public(), mac.public()];
    let a = Relay::bind(allowed).await?;
    let b = Relay::bind(allowed).await?;
    let map = RelayMap::from_iter([&a, &b].map(|r| RelayConfig::new(r.url.clone(), None)));
    a.set_online(true).await;
    let ((host, host_rx), client) = tokio::try_join!(
        MoteHost::bind_relay_lab(mac, map.clone()),
        MoteClient::bind_relay_lab(phone, map),
    )?;
    for ep in [host.lab_endpoint(), client.lab_endpoint()] {
        assert!(ep.bound_sockets().is_empty());
        await_home(ep, Some(&a)).await?;
    }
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
    session.probe(101, false).await?;
    session.verify_path(&a, baseline).await?;
    session.marker(original, 201).await?;
    assert_eq!(b.count(), 0);

    let (target, label) = if bounce { (&a, "A") } else { (&b, "B") };
    let start = Instant::now();
    if !bounce && !blackout {
        b.set_online(true).await;
    }
    a.set_online(false).await;
    if bounce {
        tokio::try_join!(
            await_home(host.lab_endpoint(), None),
            await_home(client.lab_endpoint(), None),
        )?;
        sleep(Duration::from_millis(60)).await;
        a.set_online(true).await;
    }
    // While neither relay is reachable the presence of configured URLs
    // must not cause speculative redials or grant input on a new session.
    let restore = async {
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
        if bounce {
            // A transient outage can be shorter than the notification debounce.
            await_home(client.lab_endpoint(), Some(&a)).await?;
            match session.client_rx.try_recv() {
                Ok(ClientEvent::RelayInterrupted) | Err(mpsc::error::TryRecvError::Empty) => {}
                _ => return Err("short interruption replaced the active session".into()),
            }
        } else {
            if !matches!(
                session.client_rx.recv().await,
                Some(ClientEvent::RelayInterrupted)
            ) {
                return Err("missing relay interruption event".into());
            }
            println!("session interrupted_ms={}", start.elapsed().as_millis());
            if !session.probe(102, true).await? {
                println!("session disconnected_ms={}", start.elapsed().as_millis());
                // No manual close of the host, no new client, no second token,
                // and no knowledge of a new address from the host fixture.
                let (ack, events) = client.connect(addr, None).await?;
                assert!(ack.accepted && !ack.requires_pairing);
                println!("session handshake_ms={}", start.elapsed().as_millis());
                session.client_rx = events;
                active = session.registered(Some(original)).await?;
            }
        }
        let before = target.count();
        session.probe(103, false).await?;
        let first_pong = start.elapsed().as_millis();
        println!("session pong_ms={first_pong}");
        session.verify_path(target, before).await?;
        let verified = start.elapsed().as_millis();
        session.marker(active, 202).await?;
        session.video(original, active).await?;
        let video = start.elapsed().as_millis();
        if bounce {
            // A delayed stale timeout must not replace the recovered connection.
            sleep(Duration::from_secs(1)).await;
            assert_eq!(b.count(), 0);
        }
        session.probe(104, false).await?;
        session.marker(active, 203).await?;
        Ok::<_, Box<dyn std::error::Error + Send + Sync>>((active, first_pong, verified, video))
    };
    let (_, phone_home, mac_home, (active, first_pong, verified, video)) = tokio::try_join!(
        restore,
        home(client.lab_endpoint(), target, start),
        home(host.lab_endpoint(), target, start),
        recovery,
    )?;
    println!(
        "session relay={label} client_home_ms={phone_home} host_home_ms={mac_home} both_home_ms={} \
         first_fresh_pong_ms={first_pong} verified_ms={verified} session_id={original}->{active} \
         video_ms={video} paired=1 markers=3 replay=0",
        phone_home.max(mac_home),
    );
    tokio::join!(client.shutdown(), host.shutdown());
    Ok(())
}
