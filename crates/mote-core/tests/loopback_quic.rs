use std::time::Duration;

use bytes::Bytes;
use mote_core::{
    ClientConfig, ClientEvent, HostConfig, HostEvent, MoteClient, MoteHost, TrustedPeerStore,
    now_unix_us,
};
use mote_proto::v1::{
    MediaStats, Platform, PointerInput, PointerPhase, SemanticMessage, semantic_message,
};
use mote_proto::{
    ColorSpace, FrameCodec, VideoFrameHeader, VideoFramePacket, VideoStreamKind,
};
use tokio::time::timeout;

#[tokio::test]
async fn quic_pairing_semantic_and_60fps_video_loopback() {
    // 1. Bind local-only Host and Client over real iroh 1.7 QUIC.
    let (host, mut host_rx) = MoteHost::bind(
        HostConfig {
            host_name: "MacBook-Pro-Test".into(),
            enable_mdns: false,
            enable_relay: false,
            ..Default::default()
        },
        TrustedPeerStore::in_memory(),
    )
    .await
    .expect("bind host");

    let ticket = host.create_pairing_ticket(60).await;
    let ticket_json = ticket.to_json().expect("serialize QR ticket");
    let scanned = mote_core::PairingTicket::from_json(&ticket_json).expect("parse QR ticket");

    let client = MoteClient::bind(ClientConfig {
        device_name: "iPhone-16-Pro-Test".into(),
        platform: Platform::Ios,
        enable_mdns: false,
        enable_relay: false,
        ..Default::default()
    })
    .await
    .expect("bind client");

    // 2. Reject invalid pairing token first.
    let bad_res = client
        .connect(scanned.endpoint_addr.clone(), Some("wrong-token".into()))
        .await;
    assert!(bad_res.is_err(), "wrong pairing token must be rejected");

    // 3. Pair with valid one-time QR token.
    let (ack, mut client_rx) = client
        .connect(scanned.endpoint_addr.clone(), Some(scanned.pairing_token))
        .await
        .expect("pair and connect");
    assert!(ack.accepted);
    assert_eq!(ack.host_name, "MacBook-Pro-Test");

    // Wait for Host to emit ClientPaired + ClientConnected.
    let mut got_paired = false;
    let mut got_connected = false;
    for _ in 0..4 {
        if let Ok(Some(ev)) = timeout(Duration::from_secs(3), host_rx.recv()).await {
            match ev {
                HostEvent::ClientPaired { .. } => got_paired = true,
                HostEvent::ClientConnected { .. } => got_connected = true,
                _ => {}
            }
            if got_paired && got_connected {
                break;
            }
        }
    }
    assert!(got_paired && got_connected);

    // 4. Send high-priority Semantic input from Client -> Host.
    client
        .send_semantic(SemanticMessage {
            seq: 0,
            payload: Some(semantic_message::Payload::PointerInput(PointerInput {
                window_id: 77,
                phase: PointerPhase::Tap as i32,
                x_norm: 0.5,
                y_norm: 0.5,
                magnetic_assist: true,
                tap_id: 42,
                stream_id: 1234,
            })),
        })
        .await
        .expect("send pointer input");

    let mut received_pointer = false;
    for _ in 0..4 {
        if let Ok(Some(HostEvent::SemanticReceived(msg))) =
            timeout(Duration::from_secs(3), host_rx.recv()).await
        {
            if let Some(semantic_message::Payload::PointerInput(p)) = msg.payload {
                assert_eq!(p.window_id, 77);
                assert!(p.magnetic_assist);
                assert_eq!(p.tap_id, 42);
                assert_eq!(p.stream_id, 1234);
                received_pointer = true;
                break;
            }
        }
    }
    assert!(received_pointer);

    // 5. Stream 60 synthetic HEVC frames across 2 GOPs and measure QUIC transport latency.
    let payload = Bytes::from(vec![0xABu8; 18_000]); // ~18KB per frame (~8.6 Mbps @ 60fps)
    let mut latencies_us = Vec::with_capacity(60);

    for i in 0u32..60 {
        let gop_id = (i / 30) as u16;
        let is_keyframe = i % 30 == 0;
        let sent_us = now_unix_us();
        host.send_video_frame(VideoFramePacket {
            header: VideoFrameHeader {
                frame_id: i,
                gop_id,
                is_keyframe,
                codec: FrameCodec::Hevc,
                color_space: ColorSpace::DisplayP3,
                stream_kind: VideoStreamKind::Window,
                capture_ts_us: sent_us,
            },
            payload: payload.clone(),
        })
        .await
        .expect("send video frame");

        loop {
            match timeout(Duration::from_secs(3), client_rx.recv())
                .await
                .expect("video frame timeout")
                .expect("client event stream open")
            {
                ClientEvent::VideoFrameReceived(pkt) => {
                    let recv_us = now_unix_us();
                    assert_eq!(pkt.header.frame_id, i);
                    assert_eq!(pkt.header.gop_id, gop_id);
                    assert_eq!(pkt.payload.len(), payload.len());
                    latencies_us.push(recv_us.saturating_sub(pkt.header.capture_ts_us));
                    break;
                }
                _ => continue,
            }
        }
    }

    latencies_us.sort_unstable();
    let p50_ms = latencies_us[latencies_us.len() / 2] as f64 / 1000.0;
    let p99_ms = latencies_us[(latencies_us.len() * 99) / 100] as f64 / 1000.0;
    println!("QUIC 60-frame loopback latency: p50={p50_ms:.2}ms, p99={p99_ms:.2}ms");
    assert!(p99_ms < 25.0, "expected sub-25ms QUIC loopback, got {p99_ms:.2}ms");

    // 6. Trigger ABR feedback loop from Client -> Host -> BitrateCommand back to Client.
    client
        .send_semantic(SemanticMessage {
            seq: 0,
            payload: Some(semantic_message::Payload::MediaStats(MediaStats {
                decoded_fps: 60.0,
                render_delay_ms: 6,
                dropped_frames: 0,
                request_idr: false,
                estimated_rtt_ms: 4,
                stream_id: 1234,
                activity: 2,
                route_revision: 1,
                ..Default::default()
            })),
        })
        .await
        .expect("send media stats");

    let mut got_bitrate_cmd = false;
    for _ in 0..6 {
        if let Ok(Some(ClientEvent::SemanticReceived(msg))) =
            timeout(Duration::from_secs(3), client_rx.recv()).await
        {
            if let Some(semantic_message::Payload::BitrateCommand(cmd)) = msg.payload {
                assert!(cmd.target_bitrate_kbps >= 1_200);
                got_bitrate_cmd = true;
                break;
            }
        }
    }
    assert!(got_bitrate_cmd);
    let decision = timeout(Duration::from_secs(3), async {
        while let Some(event) = host_rx.recv().await {
            if let HostEvent::BitrateUpdated(decision) = event {
                return decision;
            }
        }
        panic!("host event channel closed before the video budget arrived")
    })
    .await
    .expect("timed out waiting for the host video budget");
    assert_ne!(decision.session_id, 0);
    assert_eq!(decision.stream_id, 1234);
    assert_eq!((decision.target_bitrate_kbps, decision.fps_limit), (4_000, 60));

    client.shutdown().await;
    host.shutdown().await;
}
