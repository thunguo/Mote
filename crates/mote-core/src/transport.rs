use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use iroh::{Endpoint, EndpointAddr, EndpointId, SecretKey};
use iroh_mdns_address_lookup::MdnsAddressLookup;
use mote_proto::v1::{
    ControlMessage, Hello, HelloAck, PairRequest, PairResult, Platform, SemanticMessage,
    VideoCodec, control_message, semantic_message,
};
use mote_proto::{
    AudioFramePacket, MOTE_ALPN, PROTOCOL_VERSION, QuicStreamTag, VideoFramePacket,
};
use tokio::sync::{Mutex, RwLock, mpsc};
use tracing::{debug, info, warn};

use crate::abr::{AbrConfig, AbrController, BitrateDecision};
use crate::framing::{
    VideoGopSender, read_next_audio_frame, read_next_video_frame, read_proto_msg,
    read_stream_tag, write_audio_frame, write_proto_msg, write_stream_tag,
};
use crate::pairing::{ActivePairingToken, PairingTicket, TrustedPeerStore};
use crate::video::{VIDEO_CAPACITY, VideoDelivery, VideoReceiver, WRITE_LIMIT};
use crate::MoteError;
use crate::network::Monitored;
use crate::relay::{self, NetworkWatch, Policy};

#[derive(Debug, Clone)]
pub struct HostConfig {
    pub host_name: String,
    pub secret_key: Option<SecretKey>,
    pub enable_mdns: bool,
    pub enable_relay: bool,
    pub custom_relay_url: Option<String>,
    pub abr: AbrConfig,
}

impl Default for HostConfig {
    fn default() -> Self {
        Self {
            host_name: "Mac".into(),
            secret_key: None,
            enable_mdns: true,
            enable_relay: true,
            custom_relay_url: None,
            abr: AbrConfig::default(),
        }
    }
}

#[derive(Debug, Clone)]
pub enum HostEvent {
    ClientPaired {
        peer_id: EndpointId,
        device_name: String,
    },
    ClientConnected {
        peer_id: EndpointId,
        device_name: String,
        session_id: u64,
    },
    ClientDisconnected {
        peer_id: EndpointId,
        reason: String,
    },
    ControlReceived(ControlMessage),
    SemanticReceived(SemanticMessage),
    BitrateUpdated(BitrateDecision),
}

pub use crate::network::{ConnectionPathInfo, inspect_connection_path};

// Local routing token only. Never reuse an ID across reconnects or host
// restarts in this process. Zero is reserved for "no connection" in Swift.
static NEXT_SESSION_ID: AtomicU64 = AtomicU64::new(1);

struct ActiveClientSession {
    session_id: u64,
    ctrl_tx: mpsc::Sender<ControlMessage>,
    sem_tx: mpsc::Sender<SemanticMessage>,
    video_tx: mpsc::Sender<VideoFramePacket>,
    video: Arc<VideoDelivery>,
    audio_tx: mpsc::Sender<AudioFramePacket>,
}

/// Both readers can outlive replacement, even when the same peer reconnects.
/// Reserve before locking so a full event queue never blocks registration.
#[derive(Clone)]
struct SessionEvents {
    tx: mpsc::Sender<HostEvent>,
    active: Arc<RwLock<Option<ActiveClientSession>>>,
    owner: mpsc::Sender<SemanticMessage>,
}

impl SessionEvents {
    async fn send(&self, event: HostEvent) -> bool {
        let Ok(slot) = self.tx.reserve().await else {
            return false;
        };
        self.publish(slot, || event).await
    }

    async fn publish(
        &self,
        slot: mpsc::Permit<'_, HostEvent>,
        event: impl FnOnce() -> HostEvent,
    ) -> bool {
        let session = self.active.read().await;
        if !session
            .as_ref()
            .is_some_and(|s| s.sem_tx.same_channel(&self.owner))
        {
            return false;
        }
        // Commit under the read lock, ordered against ClientConnected/Disconnected.
        slot.send(event());
        true
    }
}

/// Mac Host network & session engine powered by `iroh 1.7`.
pub struct MoteHost {
    endpoint: Endpoint,
    network: NetworkWatch,
    host_name: String,
    enable_relay: bool,
    trusted_peers: Arc<RwLock<TrustedPeerStore>>,
    active_token: Arc<RwLock<Option<ActivePairingToken>>>,
    active_session: Arc<RwLock<Option<ActiveClientSession>>>,
    active_conn_sync: Arc<std::sync::RwLock<Option<Monitored>>>,
    abr: Arc<Mutex<AbrController>>,
    seq: AtomicU64,
    _accept_task: tokio::task::JoinHandle<()>,
}

impl MoteHost {
    pub async fn bind(
        config: HostConfig,
        trusted_peers: TrustedPeerStore,
    ) -> Result<(Self, mpsc::Receiver<HostEvent>), MoteError> {
        let policy = Policy::parse(config.enable_relay, config.custom_relay_url.as_deref())?;
        let mut builder = policy.builder();
        builder = builder.alpns(vec![MOTE_ALPN.to_vec()]);
        if let Some(sk) = config.secret_key {
            builder = builder.secret_key(sk);
        }

        let endpoint = builder
            .bind()
            .await
            .map_err(|e| MoteError::Transport(format!("bind host endpoint: {e}")))?;

        if config.enable_mdns && policy.allow_mdns() {
            match MdnsAddressLookup::builder().build(endpoint.id()) {
                Ok(mdns) => {
                    if let Ok(lookup) = endpoint.address_lookup() {
                        lookup.add(mdns);
                    }
                }
                Err(e) => {
                    warn!("failed to start mDNS address lookup: {e}");
                }
            }
        }

        Ok(Self::start(
            endpoint, policy, config.host_name, config.enable_relay, config.abr, trusted_peers,
        ))
    }

    fn start(
        endpoint: Endpoint, policy: Policy, host_name: String, enable_relay: bool,
        abr: AbrConfig, trusted_peers: TrustedPeerStore,
    ) -> (Self, mpsc::Receiver<HostEvent>) {
        let (event_tx, event_rx) = mpsc::channel(256);
        let trusted_peers = Arc::new(RwLock::new(trusted_peers));
        let active_token = Arc::new(RwLock::new(None));
        let active_session = Arc::new(RwLock::new(None));
        let active_conn_sync = Arc::new(std::sync::RwLock::new(None));
        let abr = Arc::new(Mutex::new(AbrController::new(abr)));

        let network = policy.watch(&endpoint);
        let accept_task = tokio::spawn(run_host_accept_loop(
            endpoint.clone(),
            network.failover.clone(),
            host_name.clone(),
            trusted_peers.clone(),
            active_token.clone(),
            active_session.clone(),
            active_conn_sync.clone(),
            abr.clone(),
            event_tx,
        ));

        info!(endpoint_id = %endpoint.id(), "MoteHost bound");

        (
            Self {
                network,
                endpoint,
                host_name,
                enable_relay,
                trusted_peers,
                active_token,
                active_session,
                active_conn_sync,
                abr,
                seq: AtomicU64::new(1),
                _accept_task: accept_task,
            },
            event_rx,
        )
    }

    pub fn endpoint_id(&self) -> EndpointId {
        self.endpoint.id()
    }

    pub fn endpoint_addr(&self) -> EndpointAddr {
        self.endpoint.addr()
    }

    pub fn relay_url(&self) -> Option<String> {
        self.endpoint
            .addr()
            .relay_urls()
            .next()
            .map(|u| u.to_string())
    }

    /// Runtime-free synchronous path query (safe from any thread, including Tokio worker callbacks).
    pub fn active_connection_path_sync(&self) -> ConnectionPathInfo {
        let mut snapshot = self.active_conn_sync.read().ok()
            .and_then(|guard| guard.as_ref().map(Monitored::snapshot))
            .unwrap_or_else(|| ConnectionPathInfo { detail: "Standby".into(), ..Default::default() });
        snapshot.relay_online = relay::online(&self.endpoint);
        snapshot
    }

    pub fn network_signal(&self) -> Arc<tokio::sync::Notify> {
        self.network.changed.clone()
    }

    pub async fn active_connection_path(&self) -> ConnectionPathInfo {
        self.active_connection_path_sync()
    }

    /// Generate a short-lived one-time pairing QR ticket for a mobile device.
    /// Waits briefly for home relay registration when relay is enabled so the ticket
    /// includes a live WAN relay URL alongside LAN addresses.
    pub async fn create_pairing_ticket(&self, ttl_secs: u64) -> PairingTicket {
        if self.enable_relay {
            let _ = tokio::time::timeout(Duration::from_millis(2500), self.endpoint.online()).await;
        }
        let token = ActivePairingToken::generate(ttl_secs);
        let ticket = PairingTicket {
            version: PROTOCOL_VERSION,
            host_name: self.host_name.clone(),
            endpoint_addr: self.endpoint.addr(),
            pairing_token: token.token.clone(),
            expires_at_unix: token.expires_at_unix,
        };
        *self.active_token.write().await = Some(token);
        ticket
    }

    pub async fn send_control(&self, mut msg: ControlMessage) -> Result<(), MoteError> {
        if msg.seq == 0 {
            msg.seq = self.seq.fetch_add(1, Ordering::Relaxed);
        }
        let guard = self.active_session.read().await;
        let session = guard.as_ref().ok_or(MoteError::NotConnected)?;
        if let Some(control_message::Payload::SessionStatus(status)) = &mut msg.payload {
            let stats = session.video.snapshot();
            status.written_frames = stats.written;
            status.skipped_frames = stats.queue_drops.saturating_add(stats.dependency_drops);
        }
        session
            .ctrl_tx
            .send(msg)
            .await
            .map_err(|_| MoteError::NotConnected)
    }

    pub async fn send_semantic(&self, mut msg: SemanticMessage) -> Result<(), MoteError> {
        if msg.seq == 0 {
            msg.seq = self.seq.fetch_add(1, Ordering::Relaxed);
        }
        let guard = self.active_session.read().await;
        let session = guard.as_ref().ok_or(MoteError::NotConnected)?;
        session
            .sem_tx
            .send(msg)
            .await
            .map_err(|_| MoteError::NotConnected)
    }

    /// Wait for capacity on this session. Production callbacks use try_send_video instead.
    pub async fn send_video_frame(&self, packet: VideoFramePacket) -> Result<(), MoteError> {
        let guard = self.active_session.read().await;
        let session = guard.as_ref().ok_or(MoteError::NotConnected)?;
        let permit = session.video_tx.reserve().await.map_err(|_| MoteError::NotConnected)?;
        session.video.enqueue_reserved(permit, packet);
        Ok(())
    }

    // Keep the active-session read lock through the queue operation. Checking
    // a separate atomic before resolving the destination would race replacement.
    fn try_media_session(
        &self,
        expected: Option<u64>,
    ) -> Result<tokio::sync::RwLockReadGuard<'_, ActiveClientSession>, MoteError> {
        let guard = self
            .active_session
            .try_read()
            .map_err(|_| MoteError::NotConnected)?;
        tokio::sync::RwLockReadGuard::try_map(guard, |active| {
            active
                .as_ref()
                .filter(|s| expected.is_none_or(|id| id == s.session_id))
        })
        .map_err(|_| MoteError::NotConnected)
    }

    /// A clipboard read belongs only to the subscriber that requested it.
    /// Keep the same guard through enqueue, even during client replacement.
    pub fn try_send_clipboard(
        &self,
        session_id: u64,
        update: mote_proto::v1::ClipboardSync,
    ) -> Result<(), MoteError> {
        let session = self.try_media_session(Some(session_id))?;
        session.ctrl_tx.try_send(ControlMessage {
            seq: self.seq.fetch_add(1, Ordering::Relaxed),
            payload: Some(control_message::Payload::ClipboardSync(update)),
        }).map_err(|_| MoteError::NotConnected)
    }

    /// Check before staging PCM. Encoded packets are revalidated on enqueue.
    pub fn is_active_session(&self, session_id: u64) -> bool {
        self.try_media_session(Some(session_id)).is_ok()
    }

    pub fn try_send_video_frame(&self, packet: VideoFramePacket) -> Result<(), MoteError> {
        self.try_send_video(packet, None)
    }

    pub fn try_send_video_frame_for_session(
        &self,
        packet: VideoFramePacket,
        session_id: u64,
    ) -> Result<(), MoteError> {
        self.try_send_video(packet, Some(session_id))
    }

    fn try_send_video(
        &self,
        packet: VideoFramePacket,
        expected: Option<u64>,
    ) -> Result<(), MoteError> {
        let session = self.try_media_session(expected)?;
        session.video.enqueue(&session.video_tx, packet)
    }

    pub async fn send_audio_frame(&self, packet: AudioFramePacket) -> Result<(), MoteError> {
        let guard = self.active_session.read().await;
        let session = guard.as_ref().ok_or(MoteError::NotConnected)?;
        session
            .audio_tx
            .send(packet)
            .await
            .map_err(|_| MoteError::NotConnected)
    }

    pub fn try_send_audio_frame(&self, packet: AudioFramePacket) -> Result<(), MoteError> {
        self.try_send_audio(packet, None)
    }

    pub fn try_send_audio_frame_for_session(
        &self,
        packet: AudioFramePacket,
        session_id: u64,
    ) -> Result<(), MoteError> {
        self.try_send_audio(packet, Some(session_id))
    }

    fn try_send_audio(
        &self,
        packet: AudioFramePacket,
        expected: Option<u64>,
    ) -> Result<(), MoteError> {
        let session = self.try_media_session(expected)?;
        match session.audio_tx.try_send(packet) {
            Ok(()) => Ok(()),
            Err(mpsc::error::TrySendError::Full(_)) => Ok(()),
            Err(mpsc::error::TrySendError::Closed(_)) => Err(MoteError::NotConnected),
        }
    }

    pub async fn current_bitrate(&self) -> BitrateDecision {
        self.abr.lock().await.current_decision(false)
    }

    pub async fn list_trusted_peers(&self) -> Vec<crate::TrustedPeer> {
        self.trusted_peers.read().await.list()
    }

    pub async fn revoke_peer(&self, peer_id: &EndpointId) -> Result<bool, MoteError> {
        // Registration keeps a read guard on the same store until its
        // connection is published. No device can pass between these steps.
        let mut trusted = self.trusted_peers.write().await;
        if !trusted.revoke(peer_id)? {
            return Ok(false);
        }
        let active = self.active_conn_sync.read().unwrap_or_else(|e| e.into_inner());
        if let Some(current) = active.as_ref().filter(|c| c.conn.remote_id() == *peer_id) {
            current.conn.close(0u32.into(), b"device access revoked");
        }
        Ok(true)
    }

    pub async fn shutdown(self) {
        self._accept_task.abort();
        self.endpoint.close().await;
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_host_accept_loop(
    endpoint: Endpoint,
    relays: Option<relay::Failover>,
    host_name: String,
    trusted_peers: Arc<RwLock<TrustedPeerStore>>,
    active_token: Arc<RwLock<Option<ActivePairingToken>>>,
    active_session: Arc<RwLock<Option<ActiveClientSession>>>,
    active_conn_sync: Arc<std::sync::RwLock<Option<Monitored>>>,
    abr: Arc<Mutex<AbrController>>,
    event_tx: mpsc::Sender<HostEvent>,
) {
    while let Some(incoming) = endpoint.accept().await {
        let failover = relays.clone();
        let host_name = host_name.clone();
        let trusted_peers = trusted_peers.clone();
        let active_token = active_token.clone();
        let active_session = active_session.clone();
        let active_conn_sync = active_conn_sync.clone();
        let abr = abr.clone();
        let event_tx = event_tx.clone();

        tokio::spawn(async move {
            let conn = match incoming.await {
                Ok(c) => c,
                Err(e) => {
                    warn!("incoming connection failed: {e}");
                    return;
                }
            };
            let peer_id = conn.remote_id();
            if let Err(e) = handle_host_connection(
                conn,
                failover,
                peer_id,
                host_name,
                trusted_peers,
                active_token,
                active_session,
                active_conn_sync,
                abr,
                event_tx,
            )
            .await
            {
                warn!(%peer_id, "host session ended with error: {e}");
                // Handshake errors occur before session registration. An unsuccessful
                // dial must not tear down an already connected client's workspace.
            }
        });
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_host_connection(
    conn: iroh::endpoint::Connection,
    failover: Option<relay::Failover>,
    peer_id: EndpointId,
    host_name: String,
    trusted_peers: Arc<RwLock<TrustedPeerStore>>,
    active_token: Arc<RwLock<Option<ActivePairingToken>>>,
    active_session: Arc<RwLock<Option<ActiveClientSession>>>,
    active_conn_sync: Arc<std::sync::RwLock<Option<Monitored>>>,
    abr: Arc<Mutex<AbrController>>,
    event_tx: mpsc::Sender<HostEvent>,
) -> Result<(), MoteError> {
    // 1. Accept Stream 0 (Control) initiated by client.
    let (mut ctrl_send, mut ctrl_recv) = conn
        .accept_bi()
        .await
        .map_err(|e| MoteError::Transport(format!("accept control stream: {e}")))?;
    let tag = read_stream_tag(&mut ctrl_recv).await?;
    if tag != QuicStreamTag::Control {
        return Err(MoteError::Protocol(format!(
            "expected Control stream first, got {tag:?}"
        )));
    }

    // 2. Expect Hello.
    let first = read_proto_msg::<ControlMessage>(&mut ctrl_recv)
        .await?
        .ok_or_else(|| MoteError::Protocol("control stream closed before Hello".into()))?;
    let hello = match first.payload {
        Some(control_message::Payload::Hello(h)) => h,
        other => {
            return Err(MoteError::Protocol(format!(
                "expected Hello, got {other:?}"
            )));
        }
    };

    let selected_codec = if hello
        .supported_codecs
        .contains(&(VideoCodec::Hevc as i32))
    {
        VideoCodec::Hevc
    } else {
        VideoCodec::H264
    };

    let already_trusted = trusted_peers.read().await.is_trusted(&peer_id);
    let version_ok = hello.protocol_version == PROTOCOL_VERSION;
    let ack = ControlMessage {
        seq: 1,
        payload: Some(control_message::Payload::HelloAck(HelloAck {
            protocol_version: PROTOCOL_VERSION,
            host_name,
            accepted: version_ok,
            reject_reason: if version_ok {
                String::new()
            } else {
                format!("unsupported protocol version {}", hello.protocol_version)
            },
            selected_codec: selected_codec as i32,
            requires_pairing: !already_trusted,
            screen_locked: false,
            virtual_display_available: true,
        })),
    };
    write_proto_msg(&mut ctrl_send, &ack).await?;
    if !version_ok {
        return Err(MoteError::Protocol("protocol version mismatch".into()));
    }

    // 3. If peer is not yet trusted, complete one-time QR token pairing.
    let mut device_name = hello.device_name;
    if !already_trusted {
        let pair_msg = read_proto_msg::<ControlMessage>(&mut ctrl_recv)
            .await?
            .ok_or_else(|| MoteError::AuthFailed("closed before PairRequest".into()))?;
        let req = match pair_msg.payload {
            Some(control_message::Payload::PairRequest(r)) => r,
            _ => return Err(MoteError::AuthFailed("expected PairRequest".into())),
        };

        let approved = {
            let mut token_guard = active_token.write().await;
            let ok = token_guard
                .as_ref()
                .is_some_and(|t| t.verify(&req.pairing_token));
            if ok {
                *token_guard = None; // Single-use token burned on success.
            }
            ok
        };

        let res = ControlMessage {
            seq: 2,
            payload: Some(control_message::Payload::PairResult(PairResult {
                approved,
                reason: if approved {
                    String::new()
                } else {
                    "invalid or expired pairing token".into()
                },
            })),
        };
        write_proto_msg(&mut ctrl_send, &res).await?;
        if !approved {
            return Err(MoteError::AuthFailed("pairing token rejected".into()));
        }

        if !req.device_name.is_empty() {
            device_name = req.device_name;
        }
        trusted_peers
            .write()
            .await
            .trust(peer_id, device_name.clone())?;
        let _ = event_tx
            .send(HostEvent::ClientPaired {
                peer_id,
                device_name: device_name.clone(),
            })
            .await;
    }

    // 4. Accept Stream 1 (Semantic & Input) initiated by client.
    let (mut sem_send, mut sem_recv) = conn
        .accept_bi()
        .await
        .map_err(|e| MoteError::Transport(format!("accept semantic stream: {e}")))?;
    let sem_tag = read_stream_tag(&mut sem_recv).await?;
    if sem_tag != QuicStreamTag::Semantic {
        return Err(MoteError::Protocol(format!(
            "expected Semantic stream, got {sem_tag:?}"
        )));
    }

    // 5. Register active session channels.
    let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<ControlMessage>(64);
    let (sem_tx, mut sem_rx) = mpsc::channel::<SemanticMessage>(256);
    let (video_tx, mut video_rx) = mpsc::channel::<VideoFramePacket>(VIDEO_CAPACITY);
    let (audio_tx, mut audio_rx) = mpsc::channel::<AudioFramePacket>(64);

    let video = Arc::new(VideoDelivery::default());
    let session_id;
    {
        let permit = event_tx.reserve().await.map_err(|_| MoteError::NotConnected)?;
        let mut guard = active_session.write().await;
        // Hello may have been accepted before a revocation. Check again
        // after both streams are ready and serialize publication with revoke.
        let trusted = trusted_peers.read().await;
        if !trusted.is_trusted(&peer_id) {
            conn.close(0u32.into(), b"device access revoked");
            return Err(MoteError::AuthFailed("device no longer paired".into()));
        }
        session_id = NEXT_SESSION_ID
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |id| id.checked_add(1))
            .map_err(|_| MoteError::Transport("session IDs exhausted".into()))?;
        *guard = Some(ActiveClientSession {
            session_id,
            video: video.clone(),
            ctrl_tx,
            sem_tx: sem_tx.clone(),
            video_tx,
            audio_tx,
        });
        let mut current = active_conn_sync.write().unwrap_or_else(|e| e.into_inner());
        if let Some(previous) = current.replace(Monitored::new(conn.clone())) {
            previous.conn.close(0u32.into(), b"session replaced");
        }
        permit.send(HostEvent::ClientConnected {
            peer_id,
            device_name,
            session_id,
        });
    }

    let ctrl_write_task = tokio::spawn(async move {
        while let Some(msg) = ctrl_rx.recv().await {
            if let Err(e) = write_proto_msg(&mut ctrl_send, &msg).await {
                debug!("ctrl write ended: {e}");
                break;
            }
        }
    });

    let sem_write_task = tokio::spawn(async move {
        while let Some(msg) = sem_rx.recv().await {
            if let Err(e) = write_proto_msg(&mut sem_send, &msg).await {
                debug!("sem write ended: {e}");
                break;
            }
        }
    });

    let video_sender = Arc::new(Mutex::new(VideoGopSender::new(conn.clone())));
    let video_sender_for_abr = video_sender.clone();
    let delivery = video.clone();
    let mut video_write_task = tokio::spawn(async move {
        let mut gap = false;
        while let Some(pkt) = video_rx.recv().await {
            let key = pkt.header.is_keyframe;
            if !delivery.should_write(key, &mut gap) {
                continue;
            }
            let mut sender = video_sender.lock().await;
            if !delivery.write(key, WRITE_LIMIT, sender.send_frame(&pkt)).await {
                // A partial frame cannot be retried on the same byte stream.
                sender.cancel_active_gop();
                break;
            }
        }
    });

    let conn_audio = conn.clone();
    let audio_write_task = tokio::spawn(async move {
        let mut audio_stream = None;
        while let Some(pkt) = audio_rx.recv().await {
            if audio_stream.is_none() {
                match conn_audio.open_uni().await {
                    Ok(mut s) => {
                        if write_stream_tag(&mut s, QuicStreamTag::Audio).await.is_ok() {
                            audio_stream = Some(s);
                        } else {
                            break;
                        }
                    }
                    Err(_) => break,
                }
            }
            if let Some(s) = &mut audio_stream {
                if write_audio_frame(s, &pkt).await.is_err() {
                    break;
                }
            }
        }
    });

    let ev_sem = SessionEvents {
        tx: event_tx.clone(),
        active: active_session.clone(),
        owner: sem_tx.clone(),
    };
    let ev_ctrl = ev_sem.clone();
    let mut ctrl_read_task = tokio::spawn(async move {
        while let Ok(Some(msg)) = read_proto_msg::<ControlMessage>(&mut ctrl_recv).await {
            if !ev_ctrl.send(HostEvent::ControlReceived(msg)).await {
                break;
            }
        }
    });

    let conn_for_abr = conn.clone();
    let media_connection = active_conn_sync.clone();
    let mut sem_read_task = tokio::spawn(async move {
        while let Ok(Some(msg)) = read_proto_msg::<SemanticMessage>(&mut sem_recv).await {
            if let Some(semantic_message::Payload::MediaStats(stats)) = &msg.payload {
                // A congested video write holds this lock across await. Never let it
                // stall subsequent taps, keyboard events or return-to-foreground.
                let cancelled = video_sender_for_abr
                    .try_lock()
                    .map(|mut sender| sender.take_cancelled_gops())
                    .unwrap_or_default()
                    .saturating_add(u32::from(video.needs_keyframe()));
                let path_kind = inspect_connection_path(&conn_for_abr).path_kind;
                // Stale feedback must not mutate the shared controller either.
                let Ok(slot) = ev_sem.tx.reserve().await else {
                    break;
                };
                let mut abr = abr.lock().await;
                let published = ev_sem
                    .publish(slot, || {
                        // publish() holds the current session identity check. The
                        // path observer never grants ownership or changes routes.
                        if let Ok(guard) = media_connection.read()
                            && let Some(active) = guard.as_ref()
                        {
                            active.record_video_lag(stats.video_lag_ms);
                        }
                        let decision = abr.on_session_feedback(session_id, stats, cancelled, path_kind);
                        let _ = ev_sem.owner.try_send(SemanticMessage {
                            seq: 0,
                            payload: Some(semantic_message::Payload::BitrateCommand(
                                decision.into(),
                            )),
                        });
                        HostEvent::BitrateUpdated(decision)
                    })
                    .await;
                if !published {
                    break;
                }
            }
            if !ev_sem.send(HostEvent::SemanticReceived(msg)).await {
                break;
            }
        }
    });

    // A failed media task must not leave a responsive control connection
    // serving a frozen view. Close this transport only, never its successor.
    let reason = tokio::select! {
        _ = relay::failed_route(failover, &conn, None) => {
            conn.close(0u32.into(), b"relay failover");
            "relay failover"
        }
        _ = &mut ctrl_read_task => "peer closed connection",
        _ = &mut sem_read_task => "peer closed connection",
        _ = &mut video_write_task => {
            conn.close(0u32.into(), b"video writer stopped");
            "video writer stopped"
        }
    };

    ctrl_read_task.abort();
    sem_read_task.abort();
    ctrl_write_task.abort();
    sem_write_task.abort();
    video_write_task.abort();
    audio_write_task.abort();

    // Same peer can reconnect before its previous transport notices a failure.
    // Only the currently registered channel owns the disconnect notification.
    let permit = event_tx.reserve().await.map_err(|_| MoteError::NotConnected)?;
    let mut guard = active_session.write().await;
    if guard.as_ref().is_some_and(|s| s.sem_tx.same_channel(&sem_tx)) {
        *guard = None;
        if let Ok(mut c) = active_conn_sync.write() {
            *c = None;
        }
        permit.send(HostEvent::ClientDisconnected {
            peer_id,
            reason: reason.into(),
        });
    }
    Ok(())
}

// ============================================================================
// Mobile / Test Client Engine
// ============================================================================

#[derive(Debug, Clone)]
pub struct ClientConfig {
    pub device_name: String,
    pub platform: Platform,
    pub secret_key: Option<SecretKey>,
    pub enable_mdns: bool,
    pub enable_relay: bool,
    pub custom_relay_url: Option<String>,
    pub max_width: u32,
    pub max_height: u32,
    pub max_fps: u32,
}

impl Default for ClientConfig {
    fn default() -> Self {
        Self {
            device_name: "Mote Mobile".into(),
            platform: Platform::Ios,
            secret_key: None,
            enable_mdns: true,
            enable_relay: true,
            custom_relay_url: None,
            max_width: 1206,
            max_height: 2622,
            max_fps: 60,
        }
    }
}

#[derive(Debug, Clone)]
pub enum ClientEvent {
    Connected { host_name: String, ack: HelloAck },
    Disconnected { reason: String },
    /// The selected relay went offline or stopped acknowledging probes. Pause input.
    RelayInterrupted,
    ControlReceived(ControlMessage),
    SemanticReceived(SemanticMessage),
    VideoFrameReceived(VideoFramePacket),
    AudioFrameReceived(AudioFramePacket),
}

struct ClientBinding {
    retiring: std::sync::OnceLock<()>,
    endpoint: Endpoint,
    network: NetworkWatch,
}

/// Client engine (shared by iOS SwiftUI, Android Compose, and loopback benchmarks).
pub struct MoteClient {
    // One endpoint may race several transport paths, never two Mote handshakes.
    dial: Mutex<()>,
    binding: std::sync::RwLock<Arc<ClientBinding>>,
    policy: Policy,
    #[cfg(feature = "relay-lab")]
    isolated: bool,
    config: ClientConfig,
    active_conn: std::sync::RwLock<Option<Monitored>>,
    ctrl_tx: RwLock<Option<mpsc::Sender<ControlMessage>>>,
    sem_tx: RwLock<Option<mpsc::Sender<SemanticMessage>>>,
    seq: AtomicU64,
    tasks: Mutex<Vec<tokio::task::JoinHandle<()>>>,
}

impl MoteClient {
    pub async fn bind(config: ClientConfig) -> Result<Self, MoteError> {
        let policy = Policy::parse(config.enable_relay, config.custom_relay_url.as_deref())?;
        let endpoint = Self::bind_endpoint(&policy, &config, config.secret_key.clone()).await?;
        Ok(Self::start(endpoint, policy, config))
    }

    async fn bind_endpoint(
        policy: &Policy,
        config: &ClientConfig,
        key: Option<SecretKey>,
    ) -> Result<Endpoint, MoteError> {
        let mut builder = policy.builder();
        if let Some(sk) = key {
            builder = builder.secret_key(sk);
        }
        let endpoint = builder
            .bind()
            .await
            .map_err(|e| MoteError::Transport(format!("bind client endpoint: {e}")))?;

        if config.enable_mdns && policy.allow_mdns() {
            match MdnsAddressLookup::builder()
                .advertise(false)
                .build(endpoint.id())
            {
                Ok(mdns) => {
                    if let Ok(lookup) = endpoint.address_lookup() {
                        lookup.add(mdns);
                    }
                }
                Err(e) => warn!("client mDNS lookup unavailable: {e}"),
            }
        }

        Ok(endpoint)
    }

    fn start(endpoint: Endpoint, policy: Policy, config: ClientConfig) -> Self {
        Self {
            dial: Mutex::new(()),
            binding: std::sync::RwLock::new(Arc::new(ClientBinding {
                retiring: Default::default(),
                network: policy.watch(&endpoint),
                endpoint,
            })),
            policy,
            #[cfg(feature = "relay-lab")]
            isolated: false,
            config,
            active_conn: std::sync::RwLock::new(None),
            ctrl_tx: RwLock::new(None),
            sem_tx: RwLock::new(None),
            seq: AtomicU64::new(1),
            tasks: Mutex::new(Vec::new()),
        }
    }

    fn link(&self) -> Arc<ClientBinding> {
        self.binding
            .read()
            .expect("client binding poisoned")
            .clone()
    }

    async fn rebind(&self, key: SecretKey) -> Result<Endpoint, MoteError> {
        #[cfg(feature = "relay-lab")]
        if self.isolated {
            let Policy::Private(map) = &self.policy else {
                return Err(MoteError::Transport("invalid loopback policy".into()));
            };
            return relay_lab::isolated(key, map).await;
        }
        Self::bind_endpoint(&self.policy, &self.config, Some(key)).await
    }

    // iroh 1.7 merges a peer's past addresses with new ones. When the old
    // relay still forwards in one direction, a new Initial can reach the
    // host there first and strand the reply. Retire the old endpoint before
    // binding the same identity. No second control owner or pairing token.
    async fn reset_routes(&self, binding: &ClientBinding) -> Result<Arc<ClientBinding>, MoteError> {
        let key = binding.endpoint.secret_key().clone();
        #[cfg(feature = "relay-lab")]
        let started = std::time::Instant::now();
        // The old control connection has already closed. Let iroh finish
        // draining its CLOSE packets even if the dial is cancelled. Never
        // cancel close() itself or wait a full loss timeout on a dead path.
        if binding.retiring.set(()).is_ok() {
            let old = binding.endpoint.clone();
            let mut cleanup = tokio::spawn(async move { old.close().await });
            binding.endpoint.closed().await; // iroh has begun shutdown
            let _ = tokio::time::timeout(Duration::from_millis(160), &mut cleanup).await;
        } else {
            binding.endpoint.closed().await;
        }
        let endpoint = self.rebind(key).await?;
        #[cfg(feature = "relay-lab")]
        if self.isolated {
            println!("session reset_ms={}", started.elapsed().as_millis());
        }
        let link = Arc::new(ClientBinding {
            retiring: Default::default(),
            network: self
                .policy
                .watch_with_signal(&endpoint, binding.network.changed.clone()),
            endpoint,
        });
        *self.binding.write().expect("client binding poisoned") = link.clone();
        Ok(link)
    }

    pub fn endpoint_id(&self) -> EndpointId {
        self.link().endpoint.id()
    }

    pub fn active_connection_path_sync(&self) -> ConnectionPathInfo {
        let mut snapshot = self.active_conn.read().ok()
            .and_then(|guard| guard.as_ref().map(Monitored::snapshot))
            .unwrap_or_else(|| ConnectionPathInfo { detail: "Disconnected".into(), ..Default::default() });
        snapshot.relay_online = relay::online(&self.link().endpoint);
        snapshot
    }

    pub fn network_signal(&self) -> Arc<tokio::sync::Notify> {
        self.link().network.changed.clone()
    }

    pub async fn active_connection_path(&self) -> ConnectionPathInfo {
        self.active_connection_path_sync()
    }

    /// Connect using a scanned QR `PairingTicket` (first-time pairing) or a known `EndpointAddr`.
    pub async fn connect(
        &self,
        addr: EndpointAddr,
        pairing_token: Option<String>,
    ) -> Result<(HelloAck, mpsc::Receiver<ClientEvent>), MoteError> {
        let _dial = self.dial.try_lock().map_err(|_| {
            MoteError::Transport("connection attempt already in progress".into())
        })?;
        let mut addr = self.policy.destination(addr);
        let mut link = self.link();
        let mut options = iroh::endpoint::ConnectOptions::default();
        // Retry a cancelled or unsuccessful endpoint replacement as well.
        let mut reset = link.retiring.get().is_some() || link.endpoint.is_closed();
        // Abort any stale tasks from a prior connection before re-dialing.
        for h in self.tasks.lock().await.drain(..) {
            h.abort();
        }
        *self.ctrl_tx.write().await = None;
        *self.sem_tx.write().await = None;
        let previous = self.active_conn.write().ok().and_then(|mut c| c.take());
        if let Some(previous) = previous {
            // Ordinary outages can reuse registration. Only a confirmed silent
            // failure on this same peer invalidates the route cache.
            if previous.conn.remote_id() == addr.id
                && pairing_token.is_none()
                && previous.conn.close_reason().is_some()
            {
                self.policy.include_online_relay(&link.endpoint, &mut addr);
                if let Some(retry) = previous.retry.get() {
                    options = retry.options();
                    if let Some(bad) = &retry.stale {
                        self.policy.retry_after_silence(&mut addr, bad);
                        reset = true;
                    }
                }
            }
            previous.conn.close(0u32.into(), b"client reconnect");
        }
        if reset {
            link = self.reset_routes(&link).await?;
        }

        // Endpoint::bind already started relay registration. Never serialize it
        // ahead of known direct/relay candidates. Keep the short discovery
        // head start for a bare identity. One QUIC dial and one pairing attempt.
        if self.config.enable_relay && addr.is_empty() {
            let _ = tokio::time::timeout(Duration::from_millis(1500), link.endpoint.online()).await;
        }

        let conn = tokio::time::timeout(Duration::from_secs(12), async {
            let dialing = link
                .endpoint
                .connect_with_opts(addr, MOTE_ALPN, options)
                .await?;
            Ok::<_, iroh::endpoint::ConnectError>(dialing.await?)
        })
        .await
        .map_err(|_| MoteError::Transport("connection timed out after 12s".into()))?
        .map_err(|e| MoteError::Transport(format!("connect to host: {e}")))?;

        // 1. Open Stream 0 (Control).
        let (mut ctrl_send, mut ctrl_recv) = conn
            .open_bi()
            .await
            .map_err(|e| MoteError::Transport(format!("open control stream: {e}")))?;
        write_stream_tag(&mut ctrl_send, QuicStreamTag::Control).await?;

        let hello = ControlMessage {
            seq: self.seq.fetch_add(1, Ordering::Relaxed),
            payload: Some(control_message::Payload::Hello(Hello {
                protocol_version: PROTOCOL_VERSION,
                device_name: self.config.device_name.clone(),
                platform: self.config.platform as i32,
                supported_codecs: vec![VideoCodec::Hevc as i32, VideoCodec::H264 as i32],
                max_width: self.config.max_width,
                max_height: self.config.max_height,
                max_fps: self.config.max_fps,
            })),
        };
        write_proto_msg(&mut ctrl_send, &hello).await?;

        let ack_msg = read_proto_msg::<ControlMessage>(&mut ctrl_recv)
            .await?
            .ok_or_else(|| MoteError::Protocol("host closed before HelloAck".into()))?;
        let ack = match ack_msg.payload {
            Some(control_message::Payload::HelloAck(a)) => a,
            _ => return Err(MoteError::Protocol("expected HelloAck".into())),
        };
        if !ack.accepted {
            return Err(MoteError::AuthFailed(ack.reject_reason));
        }

        // 2. Pair if required by Host.
        if ack.requires_pairing {
            let token = pairing_token
                .ok_or_else(|| MoteError::AuthFailed("host requires pairing token".into()))?;
            let req = ControlMessage {
                seq: self.seq.fetch_add(1, Ordering::Relaxed),
                payload: Some(control_message::Payload::PairRequest(PairRequest {
                    pairing_token: token,
                    device_name: self.config.device_name.clone(),
                    platform: self.config.platform as i32,
                })),
            };
            write_proto_msg(&mut ctrl_send, &req).await?;

            let res_msg = read_proto_msg::<ControlMessage>(&mut ctrl_recv)
                .await?
                .ok_or_else(|| MoteError::AuthFailed("closed before PairResult".into()))?;
            match res_msg.payload {
                Some(control_message::Payload::PairResult(r)) if r.approved => {}
                Some(control_message::Payload::PairResult(r)) => {
                    return Err(MoteError::AuthFailed(r.reason));
                }
                _ => return Err(MoteError::AuthFailed("expected PairResult".into())),
            }
        }

        // 3. Open Stream 1 (Semantic & Input).
        let (mut sem_send, mut sem_recv) = conn
            .open_bi()
            .await
            .map_err(|e| MoteError::Transport(format!("open semantic stream: {e}")))?;
        write_stream_tag(&mut sem_send, QuicStreamTag::Semantic).await?;

        let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<ControlMessage>(64);
        let (sem_tx, mut sem_rx) = mpsc::channel::<SemanticMessage>(256);
        let (event_tx, event_rx) = mpsc::channel::<ClientEvent>(256);

        let monitor = Monitored::new(conn.clone());
        let retry = monitor.retry.clone();
        if let Ok(mut c) = self.active_conn.write() {
            *c = Some(monitor);
        }
        *self.ctrl_tx.write().await = Some(ctrl_tx);
        *self.sem_tx.write().await = Some(sem_tx);

        let _ = event_tx
            .send(ClientEvent::Connected {
                host_name: ack.host_name.clone(),
                ack: ack.clone(),
            })
            .await;

        let mut handles = Vec::new();

        handles.push(tokio::spawn(async move {
            while let Some(msg) = ctrl_rx.recv().await {
                if write_proto_msg(&mut ctrl_send, &msg).await.is_err() {
                    break;
                }
            }
        }));

        handles.push(tokio::spawn(async move {
            while let Some(msg) = sem_rx.recv().await {
                if write_proto_msg(&mut sem_send, &msg).await.is_err() {
                    break;
                }
            }
        }));

        let ev_c = event_tx.clone();
        let failover = link.network.failover.clone();
        let control_conn = conn.clone();
        handles.push(tokio::spawn(async move {
            let receive = async {
                while let Ok(Some(msg)) = read_proto_msg::<ControlMessage>(&mut ctrl_recv).await {
                    if ev_c.send(ClientEvent::ControlReceived(msg)).await.is_err() {
                        break;
                    }
                }
            };
            // Exactly one terminal event per connection. Closing does not start
            // a new control session. Its owner first revokes pending input.
            let reason = tokio::select! {
                _ = receive => match control_conn.close_reason() {
                    Some(iroh::endpoint::ConnectionError::ApplicationClosed(app))
                        if app.reason.as_ref() == b"relay failover" => "relay failover",
                    _ => "control stream closed",
                },
                hint = relay::failed_route(failover, &control_conn, Some(&ev_c)) => {
                    let _ = retry.set(hint);
                    // iroh selects a path per peer. Wait for its old path
                    // watcher to retire before the owner reuses this endpoint.
                    use tokio_stream::StreamExt;
                    let mut paths = control_conn.path_events();
                    control_conn.close(0u32.into(), b"relay failover");
                    let _ = tokio::time::timeout(Duration::from_millis(80), async {
                        while paths.next().await.is_some() {}
                    }).await;
                    "relay failover"
                }
            };
            let _ = ev_c.send(ClientEvent::Disconnected { reason: reason.into() }).await;
        }));

        let ev_s = event_tx.clone();
        handles.push(tokio::spawn(async move {
            while let Ok(Some(msg)) = read_proto_msg::<SemanticMessage>(&mut sem_recv).await {
                if ev_s.send(ClientEvent::SemanticReceived(msg)).await.is_err() {
                    break;
                }
            }
        }));

        // Accept unidirectional media streams (Video Per-GOP + Audio).
        let latest_gop = Arc::new(VideoReceiver::default());
        let ev_m = event_tx.clone();
        handles.push(tokio::spawn(async move {
            while let Ok(mut uni_recv) = conn.accept_uni().await {
                let ev_inner = ev_m.clone();
                let latest_gop_inner = latest_gop.clone();
                tokio::spawn(async move {
                    let Ok(tag) = read_stream_tag(&mut uni_recv).await else {
                        return;
                    };
                    match tag {
                        QuicStreamTag::VideoGop => {
                            let mut gop_buf = [0u8; 2];
                            if uni_recv.read_exact(&mut gop_buf).await.is_err() {
                                return;
                            }
                            let gop_id = u16::from_be_bytes(gop_buf);
                            let mut first = true;
                            while let Ok(Some(pkt)) = read_next_video_frame(&mut uni_recv).await {
                                let Ok(slot) = ev_inner.reserve().await else { break };
                                if !latest_gop_inner.publish(gop_id, first, pkt.header, || {
                                    slot.send(ClientEvent::VideoFrameReceived(pkt));
                                }) {
                                    break;
                                }
                                first = false;
                            }
                        }
                        QuicStreamTag::Audio => {
                            while let Ok(Some(pkt)) = read_next_audio_frame(&mut uni_recv).await {
                                if ev_inner
                                    .send(ClientEvent::AudioFrameReceived(pkt))
                                    .await
                                    .is_err()
                                {
                                    break;
                                }
                            }
                        }
                        _ => {}
                    }
                });
            }
        }));

        *self.tasks.lock().await = handles;
        Ok((ack, event_rx))
    }

    pub async fn send_control(&self, mut msg: ControlMessage) -> Result<(), MoteError> {
        if msg.seq == 0 {
            msg.seq = self.seq.fetch_add(1, Ordering::Relaxed);
        }
        let guard = self.ctrl_tx.read().await;
        let tx = guard.as_ref().ok_or(MoteError::NotConnected)?;
        tx.send(msg).await.map_err(|_| MoteError::NotConnected)
    }

    pub async fn send_semantic(&self, mut msg: SemanticMessage) -> Result<(), MoteError> {
        if msg.seq == 0 {
            msg.seq = self.seq.fetch_add(1, Ordering::Relaxed);
        }
        let guard = self.sem_tx.read().await;
        let tx = guard.as_ref().ok_or(MoteError::NotConnected)?;
        if let Some(semantic_message::Payload::MediaStats(stats)) = &msg.payload
            && let Ok(connection) = self.active_conn.read()
            && let Some(active) = connection.as_ref()
        {
            active.record_video_lag(stats.video_lag_ms);
        }
        tx.send(msg).await.map_err(|_| MoteError::NotConnected)
    }

    pub async fn shutdown(self) {
        for h in self.tasks.lock().await.drain(..) {
            h.abort();
        }
        self.link().endpoint.close().await;
    }
}

#[cfg(feature = "relay-lab")]
#[path = "relay_lab.rs"]
mod relay_lab;

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn revocation_during_registration_cancels_previously_trusted_reconnect() {
        let phone = MoteClient::bind(ClientConfig {
            enable_relay: false, enable_mdns: false, ..ClientConfig::default()
        }).await.unwrap();
        let mut store = TrustedPeerStore::in_memory();
        let id = phone.endpoint_id();
        store.trust(id, "test".into()).unwrap();
        let (host, mut events) = MoteHost::bind(HostConfig {
            enable_relay: false, enable_mdns: false, ..HostConfig::default()
        }, store).await.unwrap();
        let addr = host.create_pairing_ticket(60).await.endpoint_addr;
        tokio::time::timeout(Duration::from_secs(8), async {
            // Hold registration until the client has already received HelloAck.
            let gate = host.active_session.write().await;
            let (_, mut replies) = phone.connect(addr, None).await.unwrap();
            assert!(host.revoke_peer(&id).await.unwrap());
            drop(gate);
            loop {
                tokio::select! {
                    event = events.recv() => panic!("unexpected registration: {event:?}"),
                    reply = replies.recv() => match reply {
                        Some(ClientEvent::Disconnected { .. }) => break,
                        Some(_) => continue,
                        None => panic!("missing disconnect"),
                    }
                }
            }
            assert!(host.active_session.read().await.is_none());
            assert!(events.try_recv().is_err());
        }).await.unwrap();
        phone.shutdown().await;
        host.shutdown().await;
    }

    #[tokio::test]
    async fn revocation_is_ordered_with_registration_and_scoped_to_one_peer() {
        let (host, mut events) = MoteHost::bind(HostConfig {
            enable_relay: false, enable_mdns: false, ..HostConfig::default()
        }, TrustedPeerStore::in_memory()).await.unwrap();
        let phone = MoteClient::bind(ClientConfig {
            enable_relay: false, enable_mdns: false, ..ClientConfig::default()
        }).await.unwrap();
        let id = phone.endpoint_id();
        let other = SecretKey::generate().public();
        let ticket = host.create_pairing_ticket(60).await;
        tokio::time::timeout(Duration::from_secs(8), async {
            let (_, _rx) = phone.connect(ticket.endpoint_addr, Some(ticket.pairing_token)).await.unwrap();
            let session = loop {
                if let HostEvent::ClientConnected { peer_id, session_id, .. } = events.recv().await.unwrap() {
                    assert_eq!(peer_id, id);
                    break session_id;
                }
            };
            host.trusted_peers.write().await.trust(other, "offline".into()).unwrap();
            assert!(host.revoke_peer(&other).await.unwrap());
            assert!(host.is_active_session(session));
            assert!(host.try_send_clipboard(session + 1, Default::default()).is_err());
            assert!(host.try_send_clipboard(session, Default::default()).is_ok());
            assert!(host.revoke_peer(&id).await.unwrap());
            loop {
                if let HostEvent::ClientDisconnected { peer_id, .. } = events.recv().await.unwrap() {
                    assert_eq!(peer_id, id);
                    break;
                }
            }
            assert!(!host.is_active_session(session));
            assert!(!host.trusted_peers.read().await.is_trusted(&id));
            assert!(!host.revoke_peer(&id).await.unwrap());
        }).await.unwrap();
        phone.shutdown().await;
        host.shutdown().await;
    }

    #[tokio::test]
    async fn known_ip_dials_without_relay_readiness_and_pairs_once() {
        let (host, _events) = MoteHost::bind(HostConfig {
            enable_relay: false, enable_mdns: false, ..HostConfig::default()
        }, TrustedPeerStore::in_memory()).await.unwrap();
        let ticket = host.create_pairing_ticket(60).await;
        let mut phone = MoteClient::bind(ClientConfig {
            enable_relay: false, enable_mdns: false, ..ClientConfig::default()
        }).await.unwrap();
        // Make the readiness future permanently pending, without contacting
        // a relay or public discovery service. Exercise the normal dial gate.
        phone.config.enable_relay = true;
        let addr = ticket.endpoint_addr;
        assert!(!addr.is_empty());
        assert!(
            tokio::time::timeout(Duration::from_millis(30), phone.link().endpoint.online())
                .await
                .is_err()
        );
        let start = tokio::time::Instant::now();
        let (_, _rx) = tokio::time::timeout(
            Duration::from_millis(1400), phone.connect(addr.clone(), Some(ticket.pairing_token))
        ).await.expect("direct dial must not wait for relay readiness").unwrap();
        let first = start.elapsed();
        let path = phone.active_connection_path_sync();
        assert!(matches!(path.path_kind, 1 | 2));
        assert!(!path.relay_online && path.route_revision > 0);
        assert!(path.sent_packets > 0 && path.received_packets > 0);
        // A conflicting dial must not close a verified session or queue a second handshake.
        {
            let _in_progress = phone.dial.lock().await;
            assert!(phone.connect(addr.clone(), None).await.is_err());
        }
        phone.network_signal().notify_one();
        host.network_signal().notify_one();
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert!(matches!(phone.active_connection_path_sync().path_kind, 1 | 2));
        assert!(host.active_token.read().await.is_none());
        let start = tokio::time::Instant::now();
        let (_, _rx2) = tokio::time::timeout(
            Duration::from_millis(1400), phone.connect(addr, None)
        ).await.expect("trusted reconnect must not wait for relay readiness").unwrap();
        eprintln!("QUIC loopback: pair={first:?}, trusted={:?}", start.elapsed());
        phone.shutdown().await;
        host.shutdown().await;
    }

    fn session(session_id: u64) -> ActiveClientSession {
        ActiveClientSession {
            session_id,
            ctrl_tx: mpsc::channel(1).0,
            sem_tx: mpsc::channel(1).0,
            video_tx: mpsc::channel(1).0,
            audio_tx: mpsc::channel(1).0,
            video: Arc::new(VideoDelivery::default()),
        }
    }

    #[tokio::test]
    async fn replacement_rejects_both_reserved_and_backpressured_reader_events() {
        let (tx, mut rx) = mpsc::channel(2);
        let first = session(1);
        let old = SessionEvents {
            owner: first.sem_tx.clone(),
            active: Arc::new(RwLock::new(Some(first))),
            tx,
        };
        let feedback = old.tx.reserve().await.unwrap();
        let connected = old.tx.reserve().await.unwrap();
        let mut control = std::pin::pin!(old.send(HostEvent::ControlReceived(Default::default())));
        // Poll once with no capacity. A blocked reader must not own a session lock.
        tokio::select! {
            biased;
            _ = &mut control => panic!("event queue should be full"),
            _ = std::future::ready(()) => {}
        }
        let next = session(2);
        let current = SessionEvents {
            owner: next.sem_tx.clone(),
            ..old.clone()
        };
        {
            let mut active = old.active.try_write().unwrap();
            *active = Some(next);
            connected.send(HostEvent::ClientConnected {
                peer_id: SecretKey::generate().public(),
                device_name: "replacement".into(),
                session_id: 2,
            });
        }

        assert!(!old.publish(feedback, || panic!("stale ABR update")).await);
        assert!(!control.await);
        assert!(
            !old.send(HostEvent::SemanticReceived(Default::default()))
                .await
        );
        assert!(
            current
                .send(HostEvent::SemanticReceived(Default::default()))
                .await
        );
        assert!(matches!(
            rx.try_recv(),
            Ok(HostEvent::ClientConnected { .. })
        ));
        assert!(matches!(rx.try_recv(), Ok(HostEvent::SemanticReceived(_))));
        assert!(rx.is_empty());
    }

    #[tokio::test]
    async fn stopped_video_writer_ends_session_and_reports_actual_writes() {
        use mote_proto::v1::SessionStatus;
        use mote_proto::{ColorSpace, FrameCodec, VideoFrameHeader, VideoStreamKind};

        let (host, mut host_events) = MoteHost::bind(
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
        let client = MoteClient::bind(ClientConfig {
            enable_mdns: false,
            enable_relay: false,
            ..Default::default()
        })
        .await
        .unwrap();

        tokio::time::timeout(Duration::from_secs(8), async {
            let (_, mut events) = client.connect(ticket.endpoint_addr, Some(ticket.pairing_token))
                .await.unwrap();
            while !matches!(host_events.recv().await.unwrap(), HostEvent::ClientConnected { .. }) {}
            let video = host.active_session.read().await.as_ref().unwrap().video.clone();
            let frame = |i| VideoFramePacket {
                header: VideoFrameHeader {
                    frame_id: i, gop_id: 1, is_keyframe: i == 0,
                    codec: FrameCodec::Hevc, color_space: ColorSpace::DisplayP3,
                    stream_kind: VideoStreamKind::Window, capture_ts_us: 1,
                },
                payload: bytes::Bytes::from_static(b"frame"),
            };

            // Replace only the test client's media acceptor, leaving both
            // control channels intact. Read a real frame, then stop this GOP.
            let acceptor = client.tasks.lock().await.pop().unwrap();
            acceptor.abort();
            let _ = acceptor.await;
            let conn = client.active_conn.read().unwrap().as_ref().unwrap().conn.clone();
            host.send_video_frame(frame(0)).await.unwrap();
            let mut stream = conn.accept_uni().await.unwrap();
            assert_eq!(read_stream_tag(&mut stream).await.unwrap(), QuicStreamTag::VideoGop);
            let mut id = [0; 2];
            stream.read_exact(&mut id).await.unwrap();
            assert!(read_next_video_frame(&mut stream).await.unwrap().unwrap().header.is_keyframe);
            host.send_control(ControlMessage {
                seq: 0,
                payload: Some(control_message::Payload::SessionStatus(SessionStatus {
                    video_stream_id: 123, latest_capture_us: 12345, captured_frames: 5,
                    encoded_frames: 3, written_frames: 999, skipped_frames: 999,
                    ..Default::default()
                })),
            }).await.unwrap();
            loop {
                if let ClientEvent::ControlReceived(ControlMessage {
                    payload: Some(control_message::Payload::SessionStatus(status)), ..
                }) = events.recv().await.unwrap() {
                    assert_eq!((status.video_stream_id, status.latest_capture_us), (123, 12345));
                    assert_eq!((status.captured_frames, status.encoded_frames), (5, 3));
                    assert_eq!((status.written_frames, status.skipped_frames), (1, 0));
                    break;
                }
            }
            stream.stop(1u32.into()).unwrap();
            // QUIC STOP_SENDING travels asynchronously. Keep writing deltas
            // until the peer's refusal reaches the sender.
            for i in 1..=100 {
                if host.send_video_frame(frame(i)).await.is_err() { break; }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            assert_eq!(video.snapshot().write_errors, 1);
            assert!(matches!(events.recv().await, Some(ClientEvent::Disconnected { .. })));
            assert!(matches!(host_events.recv().await,
                Some(HostEvent::ClientDisconnected { reason, .. }) if reason == "video writer stopped"
            ));
            assert!(host.active_session.read().await.is_none());
        }).await.expect("a failed media writer must not leave the control session live");
        client.shutdown().await;
        host.shutdown().await;
    }
}
