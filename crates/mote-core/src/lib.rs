pub mod abr;
pub mod audio;
pub mod framing;
mod network;
pub mod pairing;
pub mod relay;
pub mod quality;
pub mod transport;
mod video;

use thiserror::Error;

pub use abr::{AbrConfig, AbrController, BitrateDecision};
pub use audio::{
    AUDIO_CHANNELS, AUDIO_FRAME_INTERLEAVED_FLOATS, AUDIO_FRAME_SAMPLES, AUDIO_SAMPLE_RATE,
    MoteOpusDecoder, MoteOpusEncoder,
};
pub use pairing::{
    ActivePairingToken, PairingTicket, TrustedPeer, TrustedPeerStore, load_or_generate_secret_key,
    now_unix_secs, now_unix_us,
};
pub use transport::{
    ClientConfig, ClientEvent, ConnectionPathInfo, HostConfig, HostEvent, MoteClient, MoteHost,
};

#[derive(Debug, Error)]
pub enum MoteError {
    #[error("transport error: {0}")]
    Transport(String),
    #[error("protocol error: {0}")]
    Protocol(String),
    #[error("frame error: {0}")]
    Frame(#[from] mote_proto::FrameError),
    #[error("authentication failed: {0}")]
    AuthFailed(String),
    #[error("serialization error: {0}")]
    Serialization(String),
    #[error("io error: {0}")]
    Io(String),
    #[error("not connected")]
    NotConnected,
}
