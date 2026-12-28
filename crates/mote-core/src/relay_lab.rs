//! Only linked by the local relay lab. Normal applications cannot choose this
//! constructor or bypass their policy. No IP transports, storage, or discovery.
use super::*;
use iroh::{
    RelayMap, RelayMode, RelayProtocolVersion,
    endpoint::{Connection, PortmapperConfig, presets},
};

pub(super) async fn isolated(key: SecretKey, map: &RelayMap) -> Result<Endpoint, MoteError> {
    if map.len() != 2
        || map.urls::<Vec<_>>().iter().any(|u| {
            u.host_str() != Some("127.0.0.1") || u.scheme() != "http" || u.port().is_none()
        })
    {
        return Err(MoteError::Transport("expected two loopback relays".into()));
    }
    let mut report = iroh::NetReportConfig::default();
    report.captive_portal_check = false;
    Endpoint::builder(presets::Minimal)
        .clear_ip_transports()
        .portmapper_config(PortmapperConfig::Disabled)
        .net_report_config(report)
        .min_relay_protocol_version(RelayProtocolVersion::V3)
        .relay_mode(RelayMode::Custom(relay::live_map(map)))
        .secret_key(key)
        .alpns(vec![MOTE_ALPN.to_vec()])
        .bind()
        .await
        .map_err(|e| MoteError::Transport(e.to_string()))
}

impl MoteHost {
    pub async fn bind_relay_lab(
        key: SecretKey,
        map: RelayMap,
    ) -> Result<(Self, mpsc::Receiver<HostEvent>), MoteError> {
        let ep = isolated(key, &map).await?;
        Ok(Self::start(
            ep,
            Policy::Private(map),
            "Lab".into(),
            true,
            AbrConfig::default(),
            TrustedPeerStore::in_memory(),
        ))
    }
    pub fn lab_endpoint(&self) -> &Endpoint {
        &self.endpoint
    }
    pub fn lab_connection(&self) -> Option<Connection> {
        self.active_conn_sync
            .read()
            .ok()?
            .as_ref()
            .map(|c| c.conn.clone())
    }
}
impl MoteClient {
    pub async fn bind_relay_lab(key: SecretKey, map: RelayMap) -> Result<Self, MoteError> {
        let ep = isolated(key, &map).await?;
        let mut client = Self::start(
            ep,
            Policy::Private(map),
            ClientConfig {
                enable_mdns: false,
                ..Default::default()
            },
        );
        client.isolated = true;
        Ok(client)
    }
    pub fn lab_retiring(&self) -> bool {
        self.link().retiring.get().is_some()
    }
    pub fn lab_endpoint(&self) -> Endpoint {
        self.link().endpoint.clone()
    }
    pub fn lab_connection(&self) -> Option<Connection> {
        self.active_conn
            .read()
            .ok()?
            .as_ref()
            .map(|c| c.conn.clone())
    }
}
