pub mod types;

use std::path::PathBuf;
use std::str::FromStr;
use std::sync::Arc;

use bytes::Bytes;
use mote_core::{
    ClientConfig, ClientEvent, HostConfig, HostEvent, MoteClient, MoteHost, MoteOpusDecoder,
    MoteOpusEncoder, PairingTicket, TrustedPeerStore, load_or_generate_secret_key,
};
use mote_proto::v1::Platform;
use mote_proto::{
    AudioFrameHeader, AudioFramePacket, ColorSpace, FrameCodec, Message, VideoFrameHeader,
    VideoFramePacket, VideoStreamKind,
};
use tokio::runtime::Runtime;
use tokio::sync::{RwLock, RwLockReadGuard};

pub use types::{
    FfiControlEvent, FfiDockApp, FfiFileEntry, FfiMenuItemNode, FfiPaneRegion, FfiPopupActionItem,
    FfiRectF, FfiSemanticEvent, FfiSpotlightEntry, FfiTrustedPeer, FfiWindowGeometry, FfiWindowSummary,
};

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum FfiError {
    #[error("{msg}")]
    Core { msg: String },
}

impl From<mote_core::MoteError> for FfiError {
    fn from(e: mote_core::MoteError) -> Self {
        Self::Core { msg: e.to_string() }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiVideoFrame {
    pub frame_id: u32,
    pub gop_id: u16,
    pub is_keyframe: bool,
    pub codec: u8,
    pub color_space: u8,
    pub stream_kind: u8,
    pub capture_ts_us: u64,
    pub payload: Vec<u8>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAudioFrame {
    pub seq: u32,
    pub capture_ts_us: u64,
    pub payload: Vec<u8>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiConnectionPathInfo {
    /// 0 = negotiating, 1 = private/shared IP, 2 = other IP, 3 = relay. IP alone does not imply LAN.
    pub path_kind: u8,
    pub rtt_ms: u32,
    pub detail: String,
    pub relay_online: bool,
    pub route_revision: u64,
    /// QUIC datagrams on this path (including probes), not video frames.
    pub sent_packets: u64,
    pub received_packets: u64,
    pub quality: Option<FfiPathQuality>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiPathQuality {
    pub suggested_kind: u8,
    pub sample_age_ms: u32,
    pub jitter_ms: u32,
    pub lost_delta: u64,
    pub congestion_delta: u64,
    pub throughput_kbps: Option<u32>,
}

impl From<mote_core::ConnectionPathInfo> for FfiConnectionPathInfo {
    fn from(info: mote_core::ConnectionPathInfo) -> Self {
        Self {
            path_kind: info.path_kind, rtt_ms: info.rtt_ms, detail: info.detail,
            relay_online: info.relay_online, route_revision: info.route_revision,
            sent_packets: info.sent_packets, received_packets: info.received_packets,
            quality: info.quality.map(|q| FfiPathQuality {
                suggested_kind: q.suggested_kind,
                sample_age_ms: q.sample_age_ms,
                jitter_ms: q.jitter_ms,
                lost_delta: q.lost_delta,
                congestion_delta: q.congestion_delta,
                throughput_kbps: q.throughput_kbps,
            }),
        }
    }
}

#[uniffi::export]
pub fn make_relay_config(mode: u8, urls: String) -> Result<Option<String>, FfiError> {
    Ok(mote_core::relay::make_config(mode, urls)?)
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiBitrateDecision {
    pub target_bitrate_kbps: u32,
    pub max_bitrate_kbps: u32,
    pub force_idr: bool,
    pub fps_limit: u32,
    pub stream_id: u64,
    pub session_id: u64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiHostConfig {
    pub host_name: String,
    pub storage_dir: Option<String>,
    pub enable_mdns: bool,
    pub enable_relay: bool,
    pub custom_relay_url: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiClientConfig {
    pub device_name: String,
    pub platform: u8,
    pub storage_dir: Option<String>,
    pub enable_mdns: bool,
    pub enable_relay: bool,
    pub custom_relay_url: Option<String>,
    pub max_width: u32,
    pub max_height: u32,
    pub max_fps: u32,
}

#[uniffi::export(callback_interface)]
pub trait HostEventCallback: Send + Sync + 'static {
    fn on_client_paired(&self, peer_id: String, device_name: String);
    fn on_client_connected(&self, peer_id: String, device_name: String, session_id: u64);
    fn on_client_disconnected(&self, peer_id: String, reason: String);
    fn on_control_event(&self, event: FfiControlEvent);
    fn on_semantic_event(&self, event: FfiSemanticEvent);
    fn on_bitrate_updated(&self, decision: FfiBitrateDecision);
}

#[uniffi::export(callback_interface)]
pub trait ClientEventCallback: Send + Sync + 'static {
    fn on_connected(&self, host_name: String, ack_proto: Vec<u8>);
    fn on_disconnected(&self, reason: String);
    fn on_relay_interruption(&self);
    fn on_control_event(&self, event: FfiControlEvent);
    fn on_semantic_event(&self, event: FfiSemanticEvent);
    fn on_video_frame(&self, frame: FfiVideoFrame);
    fn on_audio_frame(&self, frame: FfiAudioFrame);
}

#[derive(uniffi::Object)]
pub struct FfiMoteHost {
    network_signal: Arc<tokio::sync::Notify>,
    rt: Arc<Runtime>,
    host: RwLock<Option<MoteHost>>,
    opus_encoder: std::sync::Mutex<SessionOpus>,
    endpoint_id_str: String,
}

struct SessionOpus {
    session_id: u64,
    encoder: MoteOpusEncoder,
}

impl SessionOpus {
    fn encode(
        &mut self,
        host: &MoteHost,
        session_id: u64,
        pcm: &[u8],
    ) -> Result<Vec<(u32, Vec<u8>)>, mote_core::MoteError> {
        // Validate *inside* the encoder lock. An obsolete callback must not
        // roll the encoder back after a newer session has staged its first PCM.
        if !host.is_active_session(session_id) {
            return Err(mote_core::MoteError::NotConnected);
        }
        if self.session_id != session_id {
            // reset() clears staged samples but retains Opus prediction state.
            if self.session_id != 0 {
                self.encoder = MoteOpusEncoder::new(96_000)?;
            }
            self.session_id = session_id;
        }
        self.encoder.push_pcm_f32_le(pcm)
    }
}

impl FfiMoteHost {
    // Shared reads let capture callbacks run alongside control-plane work.
    // Only shutdown needs exclusive ownership. No runtime entry on media paths.
    fn media_host(&self) -> Result<RwLockReadGuard<'_, MoteHost>, FfiError> {
        let guard = self
            .host
            .try_read()
            .map_err(|_| mote_core::MoteError::NotConnected)?;
        RwLockReadGuard::try_map(guard, Option::as_ref)
            .map_err(|_| mote_core::MoteError::NotConnected.into())
    }
}

#[uniffi::export]
impl FfiMoteHost {
    #[uniffi::constructor]
    pub fn start(
        config: FfiHostConfig,
        callback: Box<dyn HostEventCallback>,
    ) -> Result<Arc<Self>, FfiError> {
        let rt = Arc::new(
            tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .thread_name("mote-host-rt")
                .build()
                .map_err(|e| FfiError::Core {
                    msg: format!("build tokio runtime: {e}"),
                })?,
        );

        let (secret_key, store) = if let Some(dir) = &config.storage_dir {
            let base = PathBuf::from(dir);
            let sk = load_or_generate_secret_key(&base.join("host.key"))?;
            let store = TrustedPeerStore::load_or_create(base.join("trusted_peers.json"))?;
            (Some(sk), store)
        } else {
            (None, TrustedPeerStore::in_memory())
        };

        let host_cfg = HostConfig {
            host_name: config.host_name,
            secret_key,
            enable_mdns: config.enable_mdns,
            enable_relay: config.enable_relay,
            custom_relay_url: config.custom_relay_url,
            ..Default::default()
        };

        let (host, mut rx) = rt.block_on(MoteHost::bind(host_cfg, store))?;
        let endpoint_id_str = host.endpoint_id().to_string();

        rt.spawn(async move {
            while let Some(ev) = rx.recv().await {
                match ev {
                    HostEvent::ClientPaired {
                        peer_id,
                        device_name,
                    } => callback.on_client_paired(peer_id.to_string(), device_name),
                    HostEvent::ClientConnected {
                        peer_id,
                        device_name,
                        session_id,
                    } => callback.on_client_connected(peer_id.to_string(), device_name, session_id),
                    HostEvent::ClientDisconnected { peer_id, reason } => {
                        callback.on_client_disconnected(peer_id.to_string(), reason)
                    }
                    HostEvent::ControlReceived(msg) => {
                        if let Some(ev) = FfiControlEvent::from_proto(msg) {
                            callback.on_control_event(ev);
                        }
                    }
                    HostEvent::SemanticReceived(msg) => {
                        if let Some(ev) = FfiSemanticEvent::from_proto(msg) {
                            callback.on_semantic_event(ev);
                        }
                    }
                    HostEvent::BitrateUpdated(d) => callback.on_bitrate_updated(FfiBitrateDecision {
                        target_bitrate_kbps: d.target_bitrate_kbps,
                        max_bitrate_kbps: d.max_bitrate_kbps,
                        force_idr: d.force_idr,
                        fps_limit: d.fps_limit,
                        stream_id: d.stream_id,
                        session_id: d.session_id,
                    }),
                }
            }
        });

        let opus_encoder = MoteOpusEncoder::new(96_000)?;

        Ok(Arc::new(Self {
            rt,
            network_signal: host.network_signal(),
            host: RwLock::new(Some(host)),
            opus_encoder: std::sync::Mutex::new(SessionOpus {
                session_id: 0,
                encoder: opus_encoder,
            }),
            endpoint_id_str,
        }))
    }

    pub fn endpoint_id(&self) -> String {
        self.endpoint_id_str.clone()
    }

    pub fn relay_url(&self) -> Option<String> {
        if let Ok(guard) = self.host.try_read() {
            return guard.as_ref().and_then(|h| h.relay_url());
        }
        None
    }

    pub fn network_changed(&self) {
        self.network_signal.notify_one();
    }

    pub fn connection_path_info(&self) -> FfiConnectionPathInfo {
        self.host.try_read().ok()
            .and_then(|guard| guard.as_ref().map(|peer| peer.active_connection_path_sync()))
            .unwrap_or_else(|| mote_core::ConnectionPathInfo {
                detail: "Standby".into(), ..Default::default()
            }).into()
    }

    pub fn create_pairing_ticket_json(&self, ttl_secs: u64) -> Result<String, FfiError> {
        self.rt.block_on(async {
            let guard = self.host.read().await;
            let host = guard.as_ref().ok_or_else(|| FfiError::Core {
                msg: "host already shut down".into(),
            })?;
            let ticket = host.create_pairing_ticket(ttl_secs).await;
            Ok(ticket.to_json()?)
        })
    }

    pub fn list_trusted_peers(&self) -> Result<Vec<FfiTrustedPeer>, FfiError> {
        self.rt.block_on(async {
            let guard = self.host.read().await;
            let host = guard.as_ref().ok_or_else(|| FfiError::Core {
                msg: "host already shut down".into(),
            })?;
            let peers = host
                .list_trusted_peers()
                .await
                .into_iter()
                .map(|p| FfiTrustedPeer {
                    endpoint_id: p.endpoint_id.to_string(),
                    device_name: p.device_name,
                    paired_at_unix: p.paired_at_unix,
                })
                .collect();
            Ok(peers)
        })
    }

    pub fn revoke_peer(&self, peer_id: String) -> Result<bool, FfiError> {
        let parsed = iroh::EndpointId::from_str(&peer_id).map_err(|e| FfiError::Core {
            msg: format!("invalid endpoint id: {e}"),
        })?;
        self.rt.block_on(async {
            let guard = self.host.read().await;
            let host = guard.as_ref().ok_or_else(|| FfiError::Core {
                msg: "host already shut down".into(),
            })?;
            Ok(host.revoke_peer(&parsed).await?)
        })
    }

    pub fn send_video_frame(&self, frame: FfiVideoFrame, session_id: u64) -> Result<(), FfiError> {
        let codec =
            FrameCodec::try_from(frame.codec).map_err(|e| FfiError::Core { msg: e.to_string() })?;
        let color_space = ColorSpace::try_from(frame.color_space)
            .map_err(|e| FfiError::Core { msg: e.to_string() })?;
        let stream_kind = VideoStreamKind::try_from(frame.stream_kind)
            .map_err(|e| FfiError::Core { msg: e.to_string() })?;

        let packet = VideoFramePacket {
            header: VideoFrameHeader {
                frame_id: frame.frame_id,
                gop_id: frame.gop_id,
                is_keyframe: frame.is_keyframe,
                codec,
                color_space,
                stream_kind,
                capture_ts_us: frame.capture_ts_us,
            },
            payload: Bytes::from(frame.payload),
        };

        self.media_host()?
            .try_send_video_frame_for_session(packet, session_id)?;
        Ok(())
    }

    pub fn send_audio_frame(&self, frame: FfiAudioFrame, session_id: u64) -> Result<(), FfiError> {
        let packet = AudioFramePacket {
            header: AudioFrameHeader {
                seq: frame.seq,
                capture_ts_us: frame.capture_ts_us,
            },
            payload: Bytes::from(frame.payload),
        };
        self.media_host()?
            .try_send_audio_frame_for_session(packet, session_id)?;
        Ok(())
    }

    /// Encodes interleaved 48 kHz stereo Float32 PCM bytes into 20 ms Opus frames.
    pub fn send_audio_pcm_f32(
        &self,
        pcm_bytes: Vec<u8>,
        capture_ts_us: u64,
        session_id: u64,
    ) -> Result<(), FfiError> {
        let host = self.media_host()?;
        let packets = {
            let mut enc = self.opus_encoder.lock().map_err(|_| FfiError::Core {
                msg: "opus encoder lock poisoned".into(),
            })?;
            enc.encode(&host, session_id, &pcm_bytes)?
        };
        for (seq, payload) in packets {
            let pkt = AudioFramePacket {
                header: AudioFrameHeader { seq, capture_ts_us },
                payload: Bytes::from(payload),
            };
            host.try_send_audio_frame_for_session(pkt, session_id)?;
        }
        Ok(())
    }

    pub fn reset_audio_encoder(&self) {
        if let Ok(mut enc) = self.opus_encoder.lock() {
            enc.encoder.reset();
        }
    }

    pub fn send_clipboard_update(
        &self,
        session_id: u64,
        mime_type: String,
        data: Vec<u8>,
        content_hash: u64,
    ) -> Result<(), FfiError> {
        let guard = self.host.try_read().map_err(|_| FfiError::Core {
            msg: "host unavailable".into(),
        })?;
        let host = guard.as_ref().ok_or_else(|| FfiError::Core {
            msg: "host already shut down".into(),
        })?;
        Ok(host.try_send_clipboard(session_id, mote_proto::v1::ClipboardSync {
            mime_type, data, content_hash,
        })?)
    }

    pub fn send_control_event(&self, event: FfiControlEvent) -> Result<(), FfiError> {
        let msg = event.into_proto();
        self.rt.block_on(async {
            let guard = self.host.read().await;
            let host = guard.as_ref().ok_or_else(|| FfiError::Core {
                msg: "host already shut down".into(),
            })?;
            Ok(host.send_control(msg).await?)
        })
    }

    pub fn send_semantic_event(&self, event: FfiSemanticEvent) -> Result<(), FfiError> {
        let msg = event.into_proto();
        self.rt.block_on(async {
            let guard = self.host.read().await;
            let host = guard.as_ref().ok_or_else(|| FfiError::Core {
                msg: "host already shut down".into(),
            })?;
            Ok(host.send_semantic(msg).await?)
        })
    }

    pub fn shutdown(&self) {
        self.rt.block_on(async {
            if let Some(host) = self.host.write().await.take() {
                host.shutdown().await;
            }
        });
    }
}

#[derive(uniffi::Object)]
pub struct FfiMoteClient {
    network_signal: Arc<tokio::sync::Notify>,
    rt: Arc<Runtime>,
    // Sends and path snapshots share the current client. Dial and shutdown
    // stay exclusive so queued events cannot cross a session replacement.
    client: RwLock<Option<MoteClient>>,
    endpoint_id_str: String,
}

#[uniffi::export]
impl FfiMoteClient {
    #[uniffi::constructor]
    pub fn start(config: FfiClientConfig) -> Result<Arc<Self>, FfiError> {
        let rt = Arc::new(
            tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .thread_name("mote-client-rt")
                .build()
                .map_err(|e| FfiError::Core {
                    msg: format!("build tokio runtime: {e}"),
                })?,
        );

        let secret_key = if let Some(dir) = &config.storage_dir {
            Some(load_or_generate_secret_key(
                &PathBuf::from(dir).join("client.key"),
            )?)
        } else {
            None
        };

        let platform = Platform::try_from(config.platform as i32).unwrap_or(Platform::Ios);
        let client_cfg = ClientConfig {
            device_name: config.device_name,
            platform,
            secret_key,
            enable_mdns: config.enable_mdns,
            enable_relay: config.enable_relay,
            custom_relay_url: config.custom_relay_url,
            max_width: config.max_width,
            max_height: config.max_height,
            max_fps: config.max_fps,
        };

        let client = rt.block_on(MoteClient::bind(client_cfg))?;
        let endpoint_id_str = client.endpoint_id().to_string();

        Ok(Arc::new(Self {
            rt,
            network_signal: client.network_signal(),
            client: RwLock::new(Some(client)),
            endpoint_id_str,
        }))
    }

    pub fn endpoint_id(&self) -> String {
        self.endpoint_id_str.clone()
    }

    pub fn network_changed(&self) {
        self.network_signal.notify_one();
    }

    pub fn connection_path_info(&self) -> FfiConnectionPathInfo {
        self.client.try_read().ok()
            .and_then(|guard| guard.as_ref().map(|peer| peer.active_connection_path_sync()))
            .unwrap_or_else(|| mote_core::ConnectionPathInfo {
                detail: "Offline".into(), ..Default::default()
            }).into()
    }

    /// Reconnect to a previously paired Mac using ONLY its EndpointId (resolves fresh WAN/Relay via N0 DNS/Pkarr).
    pub fn connect_trusted_host_id(
        &self,
        endpoint_id: String,
        callback: Box<dyn ClientEventCallback>,
    ) -> Result<(), FfiError> {
        let id = iroh::EndpointId::from_str(&endpoint_id).map_err(|e| FfiError::Core {
            msg: format!("invalid endpoint id: {e}"),
        })?;
        self.connect_internal(iroh::EndpointAddr::new(id), None, callback)
    }

    pub fn connect_with_ticket_json(
        &self,
        ticket_json: String,
        callback: Box<dyn ClientEventCallback>,
    ) -> Result<(), FfiError> {
        let ticket = PairingTicket::from_json(&ticket_json)?;
        self.connect_internal(ticket.endpoint_addr, Some(ticket.pairing_token), callback)
    }

    /// Reconnect to a previously paired Mac using its persisted `EndpointAddr` JSON (no QR needed).
    pub fn connect_trusted_host_json(
        &self,
        endpoint_addr_json: String,
        callback: Box<dyn ClientEventCallback>,
    ) -> Result<(), FfiError> {
        let addr: iroh::EndpointAddr = serde_json::from_str(&endpoint_addr_json).map_err(|e| {
            FfiError::Core {
                msg: format!("invalid endpoint addr json: {e}"),
            }
        })?;
        self.connect_internal(addr, None, callback)
    }

    pub fn send_control_event(&self, event: FfiControlEvent) -> Result<(), FfiError> {
        let msg = event.into_proto();
        self.rt.block_on(async {
            let guard = self.client.read().await;
            let client = guard.as_ref().ok_or_else(|| FfiError::Core {
                msg: "client already shut down".into(),
            })?;
            Ok(client.send_control(msg).await?)
        })
    }

    pub fn send_semantic_event(&self, event: FfiSemanticEvent) -> Result<(), FfiError> {
        let msg = event.into_proto();
        self.rt.block_on(async {
            let guard = self.client.read().await;
            let client = guard.as_ref().ok_or_else(|| FfiError::Core {
                msg: "client already shut down".into(),
            })?;
            Ok(client.send_semantic(msg).await?)
        })
    }

    pub fn shutdown(&self) {
        self.rt.block_on(async {
            if let Some(client) = self.client.write().await.take() {
                client.shutdown().await;
            }
        });
    }
}

impl FfiMoteClient {
    fn connect_internal(
        &self,
        endpoint_addr: iroh::EndpointAddr,
        pairing_token: Option<String>,
        callback: Box<dyn ClientEventCallback>,
    ) -> Result<(), FfiError> {
        let mut rx = self.rt.block_on(async {
            let guard = self.client.write().await;
            let client = guard.as_ref().ok_or_else(|| FfiError::Core {
                msg: "client already shut down".into(),
            })?;
            let (_, rx) = client.connect(endpoint_addr, pairing_token).await?;
            Ok::<_, FfiError>(rx)
        })?;

        self.rt.spawn(async move {
            while let Some(ev) = rx.recv().await {
                match ev {
                    ClientEvent::Connected { host_name, ack } => {
                        callback.on_connected(host_name, ack.encode_to_vec())
                    }
                    ClientEvent::Disconnected { reason } => callback.on_disconnected(reason),
                    ClientEvent::RelayInterrupted => callback.on_relay_interruption(),
                    ClientEvent::ControlReceived(msg) => {
                        if let Some(ev) = FfiControlEvent::from_proto(msg) {
                            callback.on_control_event(ev);
                        }
                    }
                    ClientEvent::SemanticReceived(msg) => {
                        if let Some(ev) = FfiSemanticEvent::from_proto(msg) {
                            callback.on_semantic_event(ev);
                        }
                    }
                    ClientEvent::VideoFrameReceived(pkt) => callback.on_video_frame(FfiVideoFrame {
                        frame_id: pkt.header.frame_id,
                        gop_id: pkt.header.gop_id,
                        is_keyframe: pkt.header.is_keyframe,
                        codec: pkt.header.codec as u8,
                        color_space: pkt.header.color_space as u8,
                        stream_kind: pkt.header.stream_kind as u8,
                        capture_ts_us: pkt.header.capture_ts_us,
                        payload: pkt.payload.to_vec(),
                    }),
                    ClientEvent::AudioFrameReceived(pkt) => callback.on_audio_frame(FfiAudioFrame {
                        seq: pkt.header.seq,
                        capture_ts_us: pkt.header.capture_ts_us,
                        payload: pkt.payload.to_vec(),
                    }),
                }
            }
        });

        Ok(())
    }
}

/// Pure-Rust 48 kHz stereo Opus decoder exposed over UniFFI for iOS and Android audio playback.
#[derive(uniffi::Object)]
pub struct FfiOpusDecoder {
    decoder: std::sync::Mutex<MoteOpusDecoder>,
}

#[uniffi::export]
impl FfiOpusDecoder {
    #[uniffi::constructor]
    pub fn new() -> Result<Arc<Self>, FfiError> {
        Ok(Arc::new(Self {
            decoder: std::sync::Mutex::new(MoteOpusDecoder::new()?),
        }))
    }

    /// Decodes one Opus packet (or empty bytes for PLC) into little-endian interleaved Float32
    /// 48 kHz stereo PCM bytes (typically `960 * 2 * 4 = 7680` bytes per 20 ms frame).
    pub fn decode_to_pcm_f32(&self, opus_packet: Vec<u8>) -> Result<Vec<u8>, FfiError> {
        let mut dec = self.decoder.lock().map_err(|_| FfiError::Core {
            msg: "opus decoder lock poisoned".into(),
        })?;
        Ok(dec.decode_to_pcm_f32_le(&opus_packet)?)
    }
}

#[cfg(test)]
mod path_tests {
    use super::*;

    #[test]
    fn sending_feedback_does_not_hide_a_live_path() {
        let phone = FfiMoteClient::start(FfiClientConfig {
            device_name: "local".into(),
            platform: Platform::Ios as u8,
            storage_dir: None,
            enable_mdns: false,
            enable_relay: false,
            custom_relay_url: None,
            max_width: 800,
            max_height: 600,
            max_fps: 30,
        }).unwrap();
        phone.rt.block_on(async {
            let (host, _events) = MoteHost::bind(
                HostConfig { enable_relay: false, enable_mdns: false, ..HostConfig::default() },
                TrustedPeerStore::in_memory(),
            ).await.unwrap();
            let ticket = host.create_pairing_ticket(60).await;
            let (_, _session) = phone.client.write().await.as_ref().unwrap()
                .connect(ticket.endpoint_addr, Some(ticket.pairing_token)).await.unwrap();
            let before = phone.connection_path_info();
            assert!(matches!(before.path_kind, 1 | 2));
            {
                // Hold the same guard as send_semantic_event across the poll.
                let sending = phone.client.read().await;
                sending.as_ref().unwrap().send_semantic(Default::default()).await.unwrap();
                let during = phone.connection_path_info();
                assert_eq!(during.path_kind, before.path_kind);
                assert!(during.route_revision > 0);
                assert!(phone.client.try_write().is_err());
            }
            host.shutdown().await;
        });
        phone.shutdown();
        assert_eq!(phone.connection_path_info().path_kind, 0);
    }
}
