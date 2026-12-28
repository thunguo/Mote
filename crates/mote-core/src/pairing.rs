use std::collections::HashMap;
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

use iroh::{EndpointAddr, EndpointId, SecretKey};
use rand::Rng;
use serde::{Deserialize, Serialize};

use crate::MoteError;

/// One-time QR pairing payload encoded as JSON (or compact URI `mote://pair?...`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PairingTicket {
    pub version: u32,
    pub host_name: String,
    pub endpoint_addr: EndpointAddr,
    pub pairing_token: String,
    pub expires_at_unix: u64,
}

impl PairingTicket {
    pub fn to_json(&self) -> Result<String, MoteError> {
        serde_json::to_string(self).map_err(|e| MoteError::Serialization(e.to_string()))
    }

    pub fn from_json(raw: &str) -> Result<Self, MoteError> {
        serde_json::from_str(raw).map_err(|e| MoteError::Serialization(e.to_string()))
    }

    pub fn is_expired(&self) -> bool {
        now_unix_secs() > self.expires_at_unix
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrustedPeer {
    pub endpoint_id: EndpointId,
    pub device_name: String,
    pub paired_at_unix: u64,
}

#[derive(Debug, Clone)]
pub struct ActivePairingToken {
    pub token: String,
    pub expires_at_unix: u64,
}

impl ActivePairingToken {
    pub fn generate(ttl_secs: u64) -> Self {
        let mut rng = rand::rng();
        let bytes: [u8; 16] = rng.random();
        let token = bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
        Self {
            token,
            expires_at_unix: now_unix_secs().saturating_add(ttl_secs),
        }
    }

    pub fn verify(&self, candidate: &str) -> bool {
        if now_unix_secs() > self.expires_at_unix {
            return false;
        }
        constant_time_eq(self.token.as_bytes(), candidate.as_bytes())
    }
}

/// Manages paired mobile devices for a Mac Host (in-memory + optional JSON persistence).
#[derive(Debug, Default)]
pub struct TrustedPeerStore {
    peers: HashMap<EndpointId, TrustedPeer>,
    persist_path: Option<PathBuf>,
}

impl TrustedPeerStore {
    pub fn in_memory() -> Self {
        Self::default()
    }

    pub fn load_or_create(path: PathBuf) -> Result<Self, MoteError> {
        if path.exists() {
            let raw = std::fs::read_to_string(&path)
                .map_err(|e| MoteError::Io(format!("read trusted peers: {e}")))?;
            let list: Vec<TrustedPeer> = serde_json::from_str(&raw)
                .map_err(|e| MoteError::Serialization(format!("parse trusted peers: {e}")))?;
            let peers = list.into_iter().map(|p| (p.endpoint_id, p)).collect();
            Ok(Self {
                peers,
                persist_path: Some(path),
            })
        } else {
            Ok(Self {
                peers: HashMap::new(),
                persist_path: Some(path),
            })
        }
    }

    pub fn is_trusted(&self, id: &EndpointId) -> bool {
        self.peers.contains_key(id)
    }

    pub fn trust(&mut self, endpoint_id: EndpointId, device_name: String) -> Result<(), MoteError> {
        self.peers.insert(
            endpoint_id,
            TrustedPeer {
                endpoint_id,
                device_name,
                paired_at_unix: now_unix_secs(),
            },
        );
        self.save()
    }

    pub fn revoke(&mut self, endpoint_id: &EndpointId) -> Result<bool, MoteError> {
        let Some(removed) = self.peers.remove(endpoint_id) else {
            return Ok(false);
        };
        if let Err(error) = self.save() {
            self.peers.insert(*endpoint_id, removed);
            return Err(error);
        }
        Ok(true)
    }

    pub fn list(&self) -> Vec<TrustedPeer> {
        self.peers.values().cloned().collect()
    }

    fn save(&self) -> Result<(), MoteError> {
        if let Some(path) = &self.persist_path {
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent)
                    .map_err(|e| MoteError::Io(format!("mkdir trusted peers: {e}")))?;
            }
            let list: Vec<&TrustedPeer> = self.peers.values().collect();
            let raw = serde_json::to_string_pretty(&list)
                .map_err(|e| MoteError::Serialization(e.to_string()))?;
            std::fs::write(path, raw)
                .map_err(|e| MoteError::Io(format!("write trusted peers: {e}")))?;
        }
        Ok(())
    }
}

/// Load a persistent Ed25519 SecretKey from disk or generate and persist a fresh one.
pub fn load_or_generate_secret_key(path: &PathBuf) -> Result<SecretKey, MoteError> {
    if path.exists() {
        let raw = std::fs::read(path)
            .map_err(|e| MoteError::Io(format!("read secret key: {e}")))?;
        let arr: [u8; 32] = raw
            .try_into()
            .map_err(|_| MoteError::Serialization("secret key must be 32 bytes".into()))?;
        Ok(SecretKey::from_bytes(&arr))
    } else {
        let key = SecretKey::generate();
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| MoteError::Io(format!("mkdir secret key: {e}")))?;
        }
        std::fs::write(path, key.to_bytes())
            .map_err(|e| MoteError::Io(format!("write secret key: {e}")))?;
        Ok(key)
    }
}

pub fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

pub fn now_unix_us() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_micros() as u64
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}
