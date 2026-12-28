use mote_core::{
    AUDIO_FRAME_INTERLEAVED_FLOATS, ClientConfig, ClientEvent, MoteClient, MoteOpusEncoder,
    PairingTicket,
};
use mote_ffi::{
    FfiAudioFrame, FfiBitrateDecision, FfiControlEvent, FfiHostConfig, FfiMoteHost,
    FfiSemanticEvent, FfiVideoFrame, HostEventCallback,
};
use std::{sync::mpsc, time::Duration};

struct Connections(mpsc::Sender<u64>);

impl HostEventCallback for Connections {
    fn on_client_connected(&self, _: String, _: String, session_id: u64) {
        self.0.send(session_id).unwrap();
    }
    fn on_client_paired(&self, _: String, _: String) {}
    fn on_client_disconnected(&self, _: String, _: String) {}
    fn on_control_event(&self, _: FfiControlEvent) {}
    fn on_semantic_event(&self, _: FfiSemanticEvent) {}
    fn on_bitrate_updated(&self, _: FfiBitrateDecision) {}
}

#[test]
fn same_peer_reconnect_isolates_video_audio_and_partial_pcm() {
    let (tx, sessions) = mpsc::channel();
    let host = FfiMoteHost::start(
        FfiHostConfig {
            host_name: "loopback".into(),
            storage_dir: None,
            enable_mdns: false,
            enable_relay: false,
            custom_relay_url: None,
        },
        Box::new(Connections(tx)),
    )
    .unwrap();
    let ticket = PairingTicket::from_json(&host.create_pairing_ticket_json(60).unwrap()).unwrap();
    let rt = tokio::runtime::Runtime::new().unwrap();
    let client = rt
        .block_on(MoteClient::bind(ClientConfig {
            enable_mdns: false,
            enable_relay: false,
            ..Default::default()
        }))
        .unwrap();
    let (_, _first) = rt
        .block_on(client.connect(ticket.endpoint_addr.clone(), Some(ticket.pairing_token)))
        .unwrap();
    let wait = Duration::from_secs(3);
    let old = sessions.recv_timeout(wait).unwrap();
    assert_ne!(old, 0);
    // Coalesced notifications must not create another controller or lose this session.
    for _ in 0..5 {
        host.network_changed();
        client.network_signal().notify_one();
    }
    std::thread::sleep(Duration::from_millis(250));
    let selected = host.connection_path_info();
    assert!(matches!(selected.path_kind, 1 | 2));
    assert!(selected.route_revision > 0 && selected.sent_packets > 0);
    assert!(!selected.relay_online && sessions.try_recv().is_err());
    // Leave both prediction history and half a 20 ms frame in the old encoder.
    let half = AUDIO_FRAME_INTERLEAVED_FLOATS / 2;
    host.send_audio_pcm_f32(0.4_f32.to_le_bytes().repeat(3 * half), 1, old)
        .unwrap();

    let (_, mut events) = rt
        .block_on(client.connect(ticket.endpoint_addr, None))
        .unwrap();
    let current = sessions.recv_timeout(wait).unwrap();
    assert_ne!(current, 0);
    assert_ne!(current, old);

    let video = FfiVideoFrame {
        frame_id: 42,
        gop_id: 1,
        is_keyframe: true,
        codec: 0,
        color_space: 0,
        stream_kind: 0,
        capture_ts_us: 2,
        payload: vec![1, 2],
    };
    let audio = FfiAudioFrame {
        seq: 1,
        capture_ts_us: 4,
        payload: vec![3, 4],
    };
    let pcm = 0.1_f32.to_le_bytes().repeat(half);
    // Executing inside a runtime also catches accidental nested block_on().
    rt.block_on(async {
        host.send_audio_pcm_f32(pcm.clone(), 2, current).unwrap();
        for stale in [0, old] {
            assert!(host.send_video_frame(video.clone(), stale).is_err());
            assert!(host.send_audio_frame(audio.clone(), stale).is_err());
            assert!(host.send_audio_pcm_f32(pcm.clone(), 99, stale).is_err());
        }
        host.send_audio_pcm_f32(pcm.clone(), 3, current).unwrap();
        host.send_audio_frame(audio.clone(), current).unwrap();
        host.send_video_frame(video.clone(), current).unwrap();

        let expected = MoteOpusEncoder::new(96_000)
            .unwrap()
            .push_pcm_f32_le(&pcm.repeat(2))
            .unwrap();
        tokio::time::timeout(wait, async {
            let (mut frames, mut saw_video) = (0, false);
            while frames < 2 || !saw_video {
                match events.recv().await.unwrap() {
                    ClientEvent::Connected { .. } => {}
                    ClientEvent::VideoFrameReceived(pkt) => {
                        assert_eq!(pkt.header.frame_id, video.frame_id);
                        assert_eq!(pkt.header.capture_ts_us, 2);
                        saw_video = true;
                    }
                    ClientEvent::AudioFrameReceived(pkt) => {
                        assert_eq!(pkt.header.seq, frames);
                        assert_eq!(pkt.header.capture_ts_us, 3 + u64::from(frames));
                        let payload = if frames == 0 {
                            &expected[0].1
                        } else {
                            &audio.payload
                        };
                        assert_eq!(pkt.payload.as_ref(), payload.as_slice());
                        frames += 1;
                    }
                    event => panic!("unexpected event after reconnect: {event:?}"),
                }
            }
        })
        .await
        .unwrap();
    });
    rt.block_on(client.shutdown());
    host.shutdown();
}
