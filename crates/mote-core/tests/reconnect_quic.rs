use mote_core::{
    ClientConfig, ClientEvent, HostConfig, HostEvent, MoteClient, MoteHost, TrustedPeerStore,
};
use mote_proto::v1::{ControlMessage, SemanticMessage, semantic_message};
use std::time::Duration;
use tokio::time::timeout;

#[tokio::test]
async fn failed_handshake_and_previous_connection_cannot_clear_the_new_session() {
    let (host, mut events) = MoteHost::bind(
        HostConfig {
            enable_mdns: false,
            enable_relay: false,
            ..Default::default()
        },
        TrustedPeerStore::in_memory(),
    )
    .await
    .unwrap();
    let ticket = host.create_pairing_ticket(60).await;
    let config = ClientConfig {
        enable_mdns: false,
        enable_relay: false,
        ..Default::default()
    };
    let client = MoteClient::bind(config.clone()).await.unwrap();
    let (_, _old) = client
        .connect(ticket.endpoint_addr.clone(), Some(ticket.pairing_token))
        .await
        .unwrap();
    timeout(Duration::from_secs(3), async {
        while !matches!(
            events.recv().await.unwrap(),
            HostEvent::ClientConnected { .. }
        ) {}
    })
    .await
    .unwrap();
    let other = MoteClient::bind(config).await.unwrap();
    assert!(
        other
            .connect(ticket.endpoint_addr.clone(), Some("invalid".into()))
            .await
            .is_err()
    );
    assert!(
        timeout(Duration::from_millis(100), events.recv())
            .await
            .is_err()
    );
    let (_, mut new_rx) = client
        .connect(ticket.endpoint_addr.clone(), None)
        .await
        .unwrap();
    timeout(Duration::from_secs(3), async {
        // Submit on both streams before consuming the registration event.
        client
            .send_control(ControlMessage::default())
            .await
            .unwrap();
        client
            .send_semantic(SemanticMessage::default())
            .await
            .unwrap();
        let (mut connected, mut control, mut semantic) = (false, false, false);
        while !control || !semantic {
            match events.recv().await.unwrap() {
                HostEvent::ClientDisconnected { .. } if !connected => {}
                HostEvent::ClientConnected { .. } if !connected => connected = true,
                HostEvent::ControlReceived(_) if connected => control = true,
                HostEvent::SemanticReceived(_) if connected => semantic = true,
                event => panic!("unexpected event during replacement: {event:?}"),
            }
        }
        host.send_semantic(SemanticMessage {
            seq: 0,
            payload: Some(semantic_message::Payload::InputFrameMarker(
                mote_proto::v1::InputFrameMarker {
                    window_id: 1,
                    tap_id: 2,
                    injected_ts_us: 3,
                    stream_id: 4,
                },
            )),
        })
        .await
        .unwrap();
        loop {
            if let ClientEvent::SemanticReceived(msg) = new_rx.recv().await.unwrap() {
                assert!(matches!(
                    msg.payload,
                    Some(semantic_message::Payload::InputFrameMarker(_))
                ));
                break;
            }
        }
    })
    .await
    .unwrap();
    other.shutdown().await;
    client.shutdown().await;
    host.shutdown().await;
}
