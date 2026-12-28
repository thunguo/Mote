use mote_proto::v1::{self, control_message, semantic_message};

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiRectF {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

impl From<v1::RectF> for FfiRectF {
    fn from(r: v1::RectF) -> Self {
        Self {
            x: r.x,
            y: r.y,
            width: r.width,
            height: r.height,
        }
    }
}

impl From<FfiRectF> for v1::RectF {
    fn from(r: FfiRectF) -> Self {
        Self {
            x: r.x,
            y: r.y,
            width: r.width,
            height: r.height,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWindowGeometry {
    pub revision: u64,
    pub window_width: f32,
    pub window_height: f32,
    pub content: FfiRectF,
    pub coverage: FfiRectF,
}

impl From<FfiWindowGeometry> for v1::WindowGeometry {
    fn from(g: FfiWindowGeometry) -> Self {
        Self {
            revision: g.revision,
            window_width: g.window_width,
            window_height: g.window_height,
            content: Some(g.content.into()),
            coverage: Some(g.coverage.into()),
        }
    }
}

impl FfiWindowGeometry {
    // Reject a malformed update instead of treating it as a legacy crop. Both
    // clients must use the same mapping when converting input to Mac points.
    fn from_wire(g: v1::WindowGeometry, stream: u64, whole: bool) -> Option<Self> {
        let (w, h) = (g.window_width, g.window_height);
        if stream == 0 || g.revision != stream || !w.is_finite() || !h.is_finite() || w <= 0.0 || h <= 0.0 {
            return None;
        }
        let content = g.content?;
        let coverage = g.coverage?;
        const EPS: f32 = 0.01; // Allow sub-point rounding at the bottom and right edges.
        let fits = |r: &v1::RectF| {
            r.x >= 0.0 && r.y >= 0.0 && r.width > 0.0 && r.height > 0.0
                && r.x + r.width <= w + EPS && r.y + r.height <= h + EPS
        };
        if !fits(&content) || !fits(&coverage) {
            return None;
        }
        if whole && (coverage.x > EPS || coverage.y > EPS
            || (coverage.width - w).abs() > EPS || (coverage.height - h).abs() > EPS)
        {
            return None;
        }
        Some(Self {
            revision: stream,
            window_width: w,
            window_height: h,
            content: content.into(),
            coverage: coverage.into(),
        })
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTrustedPeer {
    pub endpoint_id: String,
    pub device_name: String,
    pub paired_at_unix: u64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWindowSummary {
    pub window_id: u32,
    pub pid: i32,
    pub app_name: String,
    pub bundle_id: String,
    pub title: String,
    pub width: u32,
    pub height: u32,
    pub min_width: u32,
    pub min_height: u32,
    pub is_focused: bool,
    pub thumbnail_webp: Vec<u8>,
}

impl From<FfiWindowSummary> for v1::WindowSummary {
    fn from(w: FfiWindowSummary) -> Self {
        Self {
            window_id: w.window_id,
            pid: w.pid,
            app_name: w.app_name,
            bundle_id: w.bundle_id,
            title: w.title,
            current_size: Some(v1::SizeU32 {
                width: w.width,
                height: w.height,
            }),
            min_size: Some(v1::SizeU32 {
                width: w.min_width,
                height: w.min_height,
            }),
            is_focused: w.is_focused,
            thumbnail_webp: w.thumbnail_webp,
        }
    }
}

impl From<v1::WindowSummary> for FfiWindowSummary {
    fn from(w: v1::WindowSummary) -> Self {
        let cur = w.current_size.unwrap_or_default();
        let min = w.min_size.unwrap_or_default();
        Self {
            window_id: w.window_id,
            pid: w.pid,
            app_name: w.app_name,
            bundle_id: w.bundle_id,
            title: w.title,
            width: cur.width,
            height: cur.height,
            min_width: min.width,
            min_height: min.height,
            is_focused: w.is_focused,
            thumbnail_webp: w.thumbnail_webp,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDockApp {
    pub app_name: String,
    pub bundle_id: String,
    pub is_running: bool,
    pub icon_png: Vec<u8>,
}

impl From<FfiDockApp> for v1::DockApp {
    fn from(d: FfiDockApp) -> Self {
        Self {
            app_name: d.app_name,
            bundle_id: d.bundle_id,
            is_running: d.is_running,
            icon_png: d.icon_png,
        }
    }
}

impl From<v1::DockApp> for FfiDockApp {
    fn from(d: v1::DockApp) -> Self {
        Self {
            app_name: d.app_name,
            bundle_id: d.bundle_id,
            is_running: d.is_running,
            icon_png: d.icon_png,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiPaneRegion {
    pub label: String,
    pub bounds_norm: FfiRectF,
    pub is_primary: bool,
    pub parent_index: i32,
    pub role: String,
}

impl From<FfiPaneRegion> for v1::PaneRegion {
    fn from(p: FfiPaneRegion) -> Self {
        Self {
            label: p.label,
            bounds_norm: Some(p.bounds_norm.into()),
            is_primary: p.is_primary,
            parent_index: p.parent_index,
            role: p.role,
        }
    }
}

impl From<v1::PaneRegion> for FfiPaneRegion {
    fn from(p: v1::PaneRegion) -> Self {
        Self {
            label: p.label,
            bounds_norm: p
                .bounds_norm
                .map(Into::into)
                .unwrap_or(FfiRectF {
                    x: 0.0,
                    y: 0.0,
                    width: 1.0,
                    height: 1.0,
                }),
            is_primary: p.is_primary,
            parent_index: p.parent_index,
            role: p.role,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiRailActionItem {
    pub action_id: u64,
    pub title: String,
    pub icon_hint: String,
    pub is_selected: bool,
    pub group: String,
}

impl From<FfiRailActionItem> for v1::RailActionItem {
    fn from(r: FfiRailActionItem) -> Self {
        Self {
            action_id: r.action_id,
            title: r.title,
            icon_hint: r.icon_hint,
            is_selected: r.is_selected,
            group: r.group,
        }
    }
}

impl From<v1::RailActionItem> for FfiRailActionItem {
    fn from(r: v1::RailActionItem) -> Self {
        Self {
            action_id: r.action_id,
            title: r.title,
            icon_hint: r.icon_hint,
            is_selected: r.is_selected,
            group: r.group,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMenuItemNode {
    pub node_id: u64,
    pub title: String,
    pub shortcut: String,
    pub enabled: bool,
    pub is_separator: bool,
    pub children: Vec<FfiMenuItemNode>,
    pub checked: bool,
}

impl From<FfiMenuItemNode> for v1::MenuItemNode {
    fn from(n: FfiMenuItemNode) -> Self {
        Self {
            node_id: n.node_id,
            title: n.title,
            shortcut: n.shortcut,
            enabled: n.enabled,
            is_separator: n.is_separator,
            children: n.children.into_iter().map(Into::into).collect(),
            checked: n.checked,
        }
    }
}

impl From<v1::MenuItemNode> for FfiMenuItemNode {
    fn from(n: v1::MenuItemNode) -> Self {
        Self {
            node_id: n.node_id,
            title: n.title,
            shortcut: n.shortcut,
            enabled: n.enabled,
            is_separator: n.is_separator,
            children: n.children.into_iter().map(Into::into).collect(),
            checked: n.checked,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSpotlightEntry {
    pub id: String,
    pub title: String,
    pub subtitle: String,
    pub bundle_id: String,
    pub kind: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiPopupActionItem {
    pub node_id: u64,
    pub title: String,
    pub shortcut: String,
    pub enabled: bool,
    pub is_default: bool,
    pub is_destructive: bool,
    pub checked: bool,
    pub children: Vec<FfiMenuItemNode>,
}

impl From<FfiPopupActionItem> for v1::PopupActionItem {
    fn from(a: FfiPopupActionItem) -> Self {
        Self {
            node_id: a.node_id,
            title: a.title,
            shortcut: a.shortcut,
            enabled: a.enabled,
            is_default: a.is_default,
            is_destructive: a.is_destructive,
            checked: a.checked,
            children: a.children.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<v1::PopupActionItem> for FfiPopupActionItem {
    fn from(a: v1::PopupActionItem) -> Self {
        Self {
            node_id: a.node_id,
            title: a.title,
            shortcut: a.shortcut,
            enabled: a.enabled,
            is_default: a.is_default,
            is_destructive: a.is_destructive,
            checked: a.checked,
            children: a.children.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiFileEntry {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub size_bytes: u64,
    pub modified_unix: u64,
}

impl From<FfiFileEntry> for v1::FileEntry {
    fn from(e: FfiFileEntry) -> Self {
        Self {
            name: e.name,
            path: e.path,
            is_dir: e.is_dir,
            size_bytes: e.size_bytes,
            modified_unix: e.modified_unix,
        }
    }
}

impl From<v1::FileEntry> for FfiFileEntry {
    fn from(e: v1::FileEntry) -> Self {
        Self {
            name: e.name,
            path: e.path,
            is_dir: e.is_dir,
            size_bytes: e.size_bytes,
            modified_unix: e.modified_unix,
        }
    }
}

impl From<FfiSpotlightEntry> for v1::SpotlightEntry {
    fn from(e: FfiSpotlightEntry) -> Self {
        Self {
            id: e.id,
            title: e.title,
            subtitle: e.subtitle,
            bundle_id: e.bundle_id,
            kind: e.kind,
        }
    }
}

impl From<v1::SpotlightEntry> for FfiSpotlightEntry {
    fn from(e: v1::SpotlightEntry) -> Self {
        Self {
            id: e.id,
            title: e.title,
            subtitle: e.subtitle,
            bundle_id: e.bundle_id,
            kind: e.kind,
        }
    }
}

/// Strongly-typed Control channel events/commands (Stream 0).
#[derive(Debug, Clone, uniffi::Enum)]
pub enum FfiControlEvent {
    ViewportConfig {
        logical_width: u32,
        logical_height: u32,
        scale_factor: f32,
        target_fps: u32,
        preferred_mode: u8,
    },
    SelectWindow {
        window_id: u32,
        requested_mode: u8,
        request_id: u64,
        supports_whole_window: bool,
    },
    LaunchApp {
        bundle_id: String,
        request_id: u64,
        supports_whole_window: bool,
    },
    CloseWindow {
        window_id: u32,
    },
    ToggleCurtain {
        enabled: bool,
    },
    ToggleAudio {
        enabled: bool,
    },
    RequestUnlock {
        password: String,
    },
    ClipboardSync {
        mime_type: String,
        data: Vec<u8>,
        content_hash: u64,
    },
    SessionStatus {
        path: u8,
        rtt_ms: u32,
        screen_locked: bool,
        curtain_enabled: bool,
        audio_enabled: bool,
        warning: String,
        video_stream_id: u64,
        latest_capture_us: u64,
        captured_frames: u64,
        encoded_frames: u64,
        written_frames: u64,
        skipped_frames: u64,
    },
    Ping {
        sent_ts_us: u64,
    },
    Pong {
        sent_ts_us: u64,
        recv_ts_us: u64,
    },
    ClipboardSubscription {
        enabled: bool,
    },
}

impl FfiControlEvent {
    pub fn from_proto(msg: v1::ControlMessage) -> Option<Self> {
        match msg.payload? {
            control_message::Payload::ViewportConfig(v) => Some(Self::ViewportConfig {
                logical_width: v.logical_width,
                logical_height: v.logical_height,
                scale_factor: v.scale_factor,
                target_fps: v.target_fps,
                preferred_mode: v.preferred_mode as u8,
            }),
            control_message::Payload::SelectWindow(v) => Some(Self::SelectWindow {
                window_id: v.window_id,
                requested_mode: u8::try_from(v.requested_mode).ok()?,
                request_id: v.request_id,
                supports_whole_window: v.supports_whole_window,
            }),
            control_message::Payload::LaunchApp(v) => Some(Self::LaunchApp {
                bundle_id: v.bundle_id,
                request_id: v.request_id,
                supports_whole_window: v.supports_whole_window,
            }),
            control_message::Payload::CloseWindow(v) => Some(Self::CloseWindow {
                window_id: v.window_id,
            }),
            control_message::Payload::ToggleCurtain(v) => Some(Self::ToggleCurtain {
                enabled: v.enabled,
            }),
            control_message::Payload::ToggleAudio(v) => Some(Self::ToggleAudio {
                enabled: v.enabled,
            }),
            control_message::Payload::RequestUnlock(v) => Some(Self::RequestUnlock {
                password: v.password,
            }),
            control_message::Payload::ClipboardSubscription(v) => {
                Some(Self::ClipboardSubscription { enabled: v.enabled })
            }
            control_message::Payload::ClipboardSync(v) => Some(Self::ClipboardSync {
                mime_type: v.mime_type,
                data: v.data,
                content_hash: v.content_hash,
            }),
            control_message::Payload::SessionStatus(v) => Some(Self::SessionStatus {
                path: v.path as u8,
                rtt_ms: v.rtt_ms,
                screen_locked: v.screen_locked,
                curtain_enabled: v.curtain_enabled,
                audio_enabled: v.audio_enabled,
                warning: v.warning,
                video_stream_id: v.video_stream_id,
                latest_capture_us: v.latest_capture_us,
                captured_frames: v.captured_frames,
                encoded_frames: v.encoded_frames,
                written_frames: v.written_frames,
                skipped_frames: v.skipped_frames,
            }),
            control_message::Payload::Ping(v) => Some(Self::Ping {
                sent_ts_us: v.sent_ts_us,
            }),
            control_message::Payload::Pong(v) => Some(Self::Pong {
                sent_ts_us: v.sent_ts_us,
                recv_ts_us: v.recv_ts_us,
            }),
            _ => None,
        }
    }

    pub fn into_proto(self) -> v1::ControlMessage {
        let payload = match self {
            Self::ViewportConfig {
                logical_width,
                logical_height,
                scale_factor,
                target_fps,
                preferred_mode,
            } => control_message::Payload::ViewportConfig(v1::ViewportConfig {
                logical_width,
                logical_height,
                scale_factor,
                target_fps,
                preferred_mode: preferred_mode as i32,
            }),
            Self::SelectWindow {
                window_id,
                requested_mode,
                request_id,
                supports_whole_window,
            } => control_message::Payload::SelectWindow(v1::SelectWindow {
                window_id,
                requested_mode: requested_mode as i32,
                request_id,
                supports_whole_window,
            }),
            Self::LaunchApp {
                bundle_id,
                request_id,
                supports_whole_window,
            } => control_message::Payload::LaunchApp(v1::LaunchApp {
                bundle_id,
                request_id,
                supports_whole_window,
            }),
            Self::CloseWindow { window_id } => {
                control_message::Payload::CloseWindow(v1::CloseWindow { window_id })
            }
            Self::ToggleCurtain { enabled } => {
                control_message::Payload::ToggleCurtain(v1::ToggleCurtain { enabled })
            }
            Self::ToggleAudio { enabled } => {
                control_message::Payload::ToggleAudio(v1::ToggleAudio { enabled })
            }
            Self::RequestUnlock { password } => {
                control_message::Payload::RequestUnlock(v1::RequestUnlock { password })
            }
            Self::ClipboardSubscription { enabled } => {
                control_message::Payload::ClipboardSubscription(v1::ClipboardSubscription { enabled })
            }
            Self::ClipboardSync {
                mime_type,
                data,
                content_hash,
            } => control_message::Payload::ClipboardSync(v1::ClipboardSync {
                mime_type,
                data,
                content_hash,
            }),
            Self::SessionStatus {
                path,
                rtt_ms,
                screen_locked,
                curtain_enabled,
                audio_enabled,
                warning,
                video_stream_id,
                latest_capture_us,
                captured_frames,
                encoded_frames,
                written_frames,
                skipped_frames,
            } => control_message::Payload::SessionStatus(v1::SessionStatus {
                path: path as i32,
                rtt_ms,
                screen_locked,
                curtain_enabled,
                audio_enabled,
                warning,
                video_stream_id,
                latest_capture_us,
                captured_frames,
                encoded_frames,
                written_frames,
                skipped_frames,
            }),
            Self::Ping { sent_ts_us } => control_message::Payload::Ping(v1::Ping { sent_ts_us }),
            Self::Pong {
                sent_ts_us,
                recv_ts_us,
            } => control_message::Payload::Pong(v1::Pong {
                sent_ts_us,
                recv_ts_us,
            }),
        };
        v1::ControlMessage {
            seq: 0,
            payload: Some(payload),
        }
    }
}

/// Strongly-typed high-priority Semantic & Input channel events/commands (Stream 1).
#[derive(Debug, Clone, uniffi::Enum)]
pub enum FfiSemanticEvent {
    StageSnapshot {
        windows: Vec<FfiWindowSummary>,
        dock_apps: Vec<FfiDockApp>,
        active_window_id: u32,
    },
    WindowLayoutMeta {
        window_id: u32,
        active_mode: u8,
        frame_width: u32,
        frame_height: u32,
        scale_factor: f32,
        panes: Vec<FfiPaneRegion>,
        rail_actions: Vec<FfiRailActionItem>,
        layout_id: u64,
        content_top: f32,
        has_custom_layout: bool,
        preferred_column: u32,
        stream_id: u64,
        request_id: u64,
        popup_view: bool,
        supports_action_results: bool,
        unavailable_reason: u32,
        geometry: Option<FfiWindowGeometry>,
    },
    FocusInputState {
        is_editable: bool,
        input_rect_norm: FfiRectF,
        role: String,
        has_selection: bool,
        is_secure: bool,
        window_id: u32,
        tap_id: u64,
        navigation_hit: bool,
        stream_id: u64,
        caret_rect_norm: Option<FfiRectF>,
        refresh: bool,
    },
    MenuTreeResponse {
        window_id: u32,
        source: u8,
        items: Vec<FfiMenuItemNode>,
        stream_id: u64,
        request_id: u64,
    },
    PointerInput {
        window_id: u32,
        phase: u8,
        x_norm: f32,
        y_norm: f32,
        magnetic_assist: bool,
        tap_id: u64,
        stream_id: u64,
    },
    ScrollInput {
        window_id: u32,
        phase: u8,
        x_norm: f32,
        y_norm: f32,
        delta_x: f32,
        delta_y: f32,
        stream_id: u64,
    },
    TextCommit {
        text: String,
        window_id: u32,
        stream_id: u64,
        tap_id: u64,
        action_id: u64,
    },
    KeyCombo {
        key_code: u32,
        modifiers: u32,
        is_down: bool,
        is_tap: bool,
        window_id: u32,
        stream_id: u64,
        tap_id: u64,
        action_id: u64,
    },
    QueryMenu {
        window_id: u32,
        source: u8,
        x_norm: f32,
        y_norm: f32,
        stream_id: u64,
        request_id: u64,
    },
    InvokeMenuItem {
        window_id: u32,
        node_id: u64,
        stream_id: u64,
        menu_id: u64,
        action_id: u64,
    },
    SpotlightQuery {
        query: String,
        max_results: u32,
    },
    SpotlightResults {
        query: String,
        entries: Vec<FfiSpotlightEntry>,
    },
    MediaStats {
        decoded_fps: f32,
        render_delay_ms: u32,
        dropped_frames: u32,
        request_idr: bool,
        estimated_rtt_ms: u32,
        activity: u32,
        bottleneck: u32,
        network_cost: u32,
        video_lag_ms: u32,
        stream_id: u64,
        route_revision: u64,
    },
    BitrateCommand {
        target_bitrate_kbps: u32,
        max_bitrate_kbps: u32,
        force_idr: bool,
    },
    ActionResult {
        window_id: u32,
        stream_id: u64,
        action_id: u64,
        status: u32,
    },
    PlaybackState {
        video_paused: bool,
        fps_limit: u32,
    },
    InputFrameMarker {
        window_id: u32,
        tap_id: u64,
        injected_ts_us: u64,
        stream_id: u64,
    },
    PaneLayoutEdit {
        window_id: u32,
        layout_id: u64,
        right_edges: Vec<f32>,
        horizontal_splits: Vec<f32>,
        preferred_column: u32,
        reset: bool,
    },
    SelectPane {
        window_id: u32,
        pane_index: u32,
        stream_id: u64,
    },
    NativePopupEvent {
        is_open: bool,
        kind: String,
        title: String,
        message: String,
        actions: Vec<FfiPopupActionItem>,
        window_id: u32,
        stream_id: u64,
        popup_id: u64,
    },
    TerminalCommand {
        kind: u8,
        data: Vec<u8>,
        cols: u32,
        rows: u32,
        cwd: String,
    },
    TerminalOutput {
        data: Vec<u8>,
        exited: bool,
        exit_code: i32,
    },
    FileListRequest {
        path: String,
    },
    FileListResponse {
        path: String,
        parent_path: String,
        entries: Vec<FfiFileEntry>,
        error: String,
    },
    FilePreviewRequest {
        path: String,
        max_bytes: u32,
    },
    FilePreviewResponse {
        path: String,
        mime_type: String,
        content: Vec<u8>,
        truncated: bool,
        error: String,
    },
}

impl FfiSemanticEvent {
    pub fn from_proto(msg: v1::SemanticMessage) -> Option<Self> {
        match msg.payload? {
            semantic_message::Payload::StageSnapshot(v) => Some(Self::StageSnapshot {
                windows: v.windows.into_iter().map(Into::into).collect(),
                dock_apps: v.dock_apps.into_iter().map(Into::into).collect(),
                active_window_id: v.active_window_id,
            }),
            semantic_message::Payload::WindowLayoutMeta(v) => Some(Self::WindowLayoutMeta {
                window_id: v.window_id,
                active_mode: u8::try_from(v.active_mode).ok()?,
                frame_width: v.frame_width,
                frame_height: v.frame_height,
                scale_factor: v.scale_factor,
                panes: v.panes.into_iter().map(Into::into).collect(),
                rail_actions: v.rail_actions.into_iter().map(Into::into).collect(),
                layout_id: v.layout_id,
                content_top: v.content_top,
                has_custom_layout: v.has_custom_layout,
                preferred_column: v.preferred_column,
                stream_id: v.stream_id,
                request_id: v.request_id,
                popup_view: v.popup_view,
                supports_action_results: v.supports_action_results,
                unavailable_reason: v.unavailable_reason,
                geometry: match v.geometry {
                    _ if v.active_mode == 254 || v.popup_view => None,
                    Some(g) => Some(FfiWindowGeometry::from_wire(g, v.stream_id, v.active_mode == 249)?),
                    None if v.active_mode == 249 => return None,
                    None => None,
                },
            }),
            semantic_message::Payload::FocusInputState(v) => Some(Self::FocusInputState {
                is_editable: v.is_editable,
                input_rect_norm: v
                    .input_rect_norm
                    .map(Into::into)
                    .unwrap_or(FfiRectF {
                        x: 0.0,
                        y: 0.0,
                        width: 0.0,
                        height: 0.0,
                    }),
                role: v.role,
                has_selection: v.has_selection,
                is_secure: v.is_secure,
                window_id: v.window_id,
                tap_id: v.tap_id,
                navigation_hit: v.navigation_hit,
                stream_id: v.stream_id,
                caret_rect_norm: v.caret_rect_norm.map(Into::into),
                refresh: v.refresh,
            }),
            semantic_message::Payload::MenuTreeResponse(v) => Some(Self::MenuTreeResponse {
                window_id: v.window_id,
                source: v.source as u8,
                items: v.items.into_iter().map(Into::into).collect(),
                stream_id: v.stream_id,
                request_id: v.request_id,
            }),
            semantic_message::Payload::PointerInput(v) => Some(Self::PointerInput {
                window_id: v.window_id,
                phase: v.phase as u8,
                x_norm: v.x_norm,
                y_norm: v.y_norm,
                magnetic_assist: v.magnetic_assist,
                tap_id: v.tap_id,
                stream_id: v.stream_id,
            }),
            semantic_message::Payload::ScrollInput(v) => Some(Self::ScrollInput {
                window_id: v.window_id,
                phase: v.phase as u8,
                x_norm: v.x_norm,
                y_norm: v.y_norm,
                delta_x: v.delta_x,
                delta_y: v.delta_y,
                stream_id: v.stream_id,
            }),
            semantic_message::Payload::TextCommit(v) => Some(Self::TextCommit {
                text: v.text,
                window_id: v.window_id,
                stream_id: v.stream_id,
                tap_id: v.tap_id,
                action_id: v.action_id,
            }),
            semantic_message::Payload::KeyCombo(v) => Some(Self::KeyCombo {
                key_code: v.key_code,
                modifiers: v.modifiers,
                is_down: v.is_down,
                is_tap: v.is_tap,
                window_id: v.window_id,
                stream_id: v.stream_id,
                tap_id: v.tap_id,
                action_id: v.action_id,
            }),
            semantic_message::Payload::QueryMenu(v) => Some(Self::QueryMenu {
                window_id: v.window_id,
                source: v.source as u8,
                x_norm: v.x_norm,
                y_norm: v.y_norm,
                stream_id: v.stream_id,
                request_id: v.request_id,
            }),
            semantic_message::Payload::InvokeMenuItem(v) => Some(Self::InvokeMenuItem {
                window_id: v.window_id,
                node_id: v.node_id,
                stream_id: v.stream_id,
                menu_id: v.menu_id,
                action_id: v.action_id,
            }),
            semantic_message::Payload::SpotlightQuery(v) => Some(Self::SpotlightQuery {
                query: v.query,
                max_results: v.max_results,
            }),
            semantic_message::Payload::SpotlightResults(v) => Some(Self::SpotlightResults {
                query: v.query,
                entries: v.entries.into_iter().map(Into::into).collect(),
            }),
            semantic_message::Payload::MediaStats(v) => Some(Self::MediaStats {
                decoded_fps: v.decoded_fps,
                render_delay_ms: v.render_delay_ms,
                dropped_frames: v.dropped_frames,
                request_idr: v.request_idr,
                estimated_rtt_ms: v.estimated_rtt_ms,
                activity: v.activity,
                bottleneck: v.bottleneck,
                network_cost: v.network_cost,
                video_lag_ms: v.video_lag_ms,
                stream_id: v.stream_id,
                route_revision: v.route_revision,
            }),
            semantic_message::Payload::BitrateCommand(v) => Some(Self::BitrateCommand {
                target_bitrate_kbps: v.target_bitrate_kbps,
                max_bitrate_kbps: v.max_bitrate_kbps,
                force_idr: v.force_idr,
            }),
            semantic_message::Payload::ActionResult(v) => Some(Self::ActionResult {
                window_id: v.window_id,
                stream_id: v.stream_id,
                action_id: v.action_id,
                status: v.status,
            }),
            semantic_message::Payload::PlaybackState(v) => Some(Self::PlaybackState {
                video_paused: v.video_paused,
                fps_limit: v.fps_limit,
            }),
            semantic_message::Payload::InputFrameMarker(v) => Some(Self::InputFrameMarker {
                window_id: v.window_id,
                tap_id: v.tap_id,
                injected_ts_us: v.injected_ts_us,
                stream_id: v.stream_id,
            }),
            semantic_message::Payload::PaneLayoutEdit(v) => Some(Self::PaneLayoutEdit {
                window_id: v.window_id,
                layout_id: v.layout_id,
                right_edges: v.right_edges,
                horizontal_splits: v.horizontal_splits,
                preferred_column: v.preferred_column,
                reset: v.reset,
            }),
            semantic_message::Payload::SelectPane(v) => Some(Self::SelectPane {
                window_id: v.window_id,
                pane_index: v.pane_index,
                stream_id: v.stream_id,
            }),
            semantic_message::Payload::NativePopupEvent(v) => Some(Self::NativePopupEvent {
                is_open: v.is_open,
                kind: v.kind,
                title: v.title,
                message: v.message,
                actions: v.actions.into_iter().map(Into::into).collect(),
                window_id: v.window_id,
                stream_id: v.stream_id,
                popup_id: v.popup_id,
            }),
            semantic_message::Payload::TerminalCommand(v) => Some(Self::TerminalCommand {
                kind: v.kind as u8,
                data: v.data,
                cols: v.cols,
                rows: v.rows,
                cwd: v.cwd,
            }),
            semantic_message::Payload::TerminalOutput(v) => Some(Self::TerminalOutput {
                data: v.data,
                exited: v.exited,
                exit_code: v.exit_code,
            }),
            semantic_message::Payload::FileListRequest(v) => {
                Some(Self::FileListRequest { path: v.path })
            }
            semantic_message::Payload::FileListResponse(v) => Some(Self::FileListResponse {
                path: v.path,
                parent_path: v.parent_path,
                entries: v.entries.into_iter().map(Into::into).collect(),
                error: v.error,
            }),
            semantic_message::Payload::FilePreviewRequest(v) => Some(Self::FilePreviewRequest {
                path: v.path,
                max_bytes: v.max_bytes,
            }),
            semantic_message::Payload::FilePreviewResponse(v) => Some(Self::FilePreviewResponse {
                path: v.path,
                mime_type: v.mime_type,
                content: v.content,
                truncated: v.truncated,
                error: v.error,
            }),
        }
    }

    pub fn into_proto(self) -> v1::SemanticMessage {
        let payload = match self {
            Self::StageSnapshot {
                windows,
                dock_apps,
                active_window_id,
            } => semantic_message::Payload::StageSnapshot(v1::StageSnapshot {
                windows: windows.into_iter().map(Into::into).collect(),
                dock_apps: dock_apps.into_iter().map(Into::into).collect(),
                active_window_id,
            }),
            Self::WindowLayoutMeta {
                window_id,
                active_mode,
                frame_width,
                frame_height,
                scale_factor,
                panes,
                rail_actions,
                layout_id,
                content_top,
                has_custom_layout,
                preferred_column,
                stream_id,
                request_id,
                popup_view,
                supports_action_results,
                unavailable_reason,
                geometry,
            } => semantic_message::Payload::WindowLayoutMeta(v1::WindowLayoutMeta {
                window_id,
                active_mode: active_mode as i32,
                frame_width,
                frame_height,
                scale_factor,
                panes: panes.into_iter().map(Into::into).collect(),
                rail_actions: rail_actions.into_iter().map(Into::into).collect(),
                layout_id,
                content_top,
                has_custom_layout,
                preferred_column,
                stream_id,
                request_id,
                popup_view,
                supports_action_results,
                unavailable_reason,
                geometry: geometry.map(Into::into),
            }),
            Self::FocusInputState {
                is_editable,
                input_rect_norm,
                role,
                has_selection,
                is_secure,
                window_id,
                tap_id,
                navigation_hit,
                stream_id,
                caret_rect_norm,
                refresh,
            } => semantic_message::Payload::FocusInputState(v1::FocusInputState {
                is_editable,
                input_rect_norm: Some(input_rect_norm.into()),
                role,
                has_selection,
                is_secure,
                window_id,
                tap_id,
                navigation_hit,
                stream_id,
                caret_rect_norm: caret_rect_norm.map(Into::into),
                refresh,
            }),
            Self::MenuTreeResponse {
                window_id,
                source,
                items,
                stream_id,
                request_id,
            } => semantic_message::Payload::MenuTreeResponse(v1::MenuTreeResponse {
                window_id,
                source: source as i32,
                items: items.into_iter().map(Into::into).collect(),
                stream_id,
                request_id,
            }),
            Self::PointerInput {
                window_id,
                phase,
                x_norm,
                y_norm,
                magnetic_assist,
                tap_id,
                stream_id,
            } => semantic_message::Payload::PointerInput(v1::PointerInput {
                window_id,
                phase: phase as i32,
                x_norm,
                y_norm,
                magnetic_assist,
                tap_id,
                stream_id,
            }),
            Self::ScrollInput {
                window_id,
                phase,
                x_norm,
                y_norm,
                delta_x,
                delta_y,
                stream_id,
            } => semantic_message::Payload::ScrollInput(v1::ScrollInput {
                window_id,
                phase: phase as i32,
                x_norm,
                y_norm,
                delta_x,
                delta_y,
                stream_id,
            }),
            Self::TextCommit {
                text,
                window_id,
                stream_id,
                tap_id,
                action_id,
            } => semantic_message::Payload::TextCommit(v1::TextCommit {
                text,
                window_id,
                stream_id,
                tap_id,
                action_id,
            }),
            Self::KeyCombo {
                key_code,
                modifiers,
                is_down,
                is_tap,
                window_id,
                stream_id,
                tap_id,
                action_id,
            } => semantic_message::Payload::KeyCombo(v1::KeyCombo {
                key_code,
                modifiers,
                is_down,
                is_tap,
                window_id,
                stream_id,
                tap_id,
                action_id,
            }),
            Self::QueryMenu {
                window_id,
                source,
                x_norm,
                y_norm,
                stream_id,
                request_id,
            } => semantic_message::Payload::QueryMenu(v1::QueryMenu {
                window_id,
                source: source as i32,
                x_norm,
                y_norm,
                stream_id,
                request_id,
            }),
            Self::InvokeMenuItem {
                window_id,
                node_id,
                stream_id,
                menu_id,
                action_id,
            } => semantic_message::Payload::InvokeMenuItem(v1::InvokeMenuItem {
                window_id,
                node_id,
                stream_id,
                menu_id,
                action_id,
            }),
            Self::SpotlightQuery { query, max_results } => {
                semantic_message::Payload::SpotlightQuery(v1::SpotlightQuery { query, max_results })
            }
            Self::SpotlightResults { query, entries } => {
                semantic_message::Payload::SpotlightResults(v1::SpotlightResults {
                    query,
                    entries: entries.into_iter().map(Into::into).collect(),
                })
            }
            Self::MediaStats {
                decoded_fps,
                render_delay_ms,
                dropped_frames,
                request_idr,
                estimated_rtt_ms,
                activity,
                bottleneck,
                network_cost,
                video_lag_ms,
                stream_id,
                route_revision,
            } => semantic_message::Payload::MediaStats(v1::MediaStats {
                decoded_fps,
                render_delay_ms,
                dropped_frames,
                request_idr,
                estimated_rtt_ms,
                activity,
                bottleneck,
                network_cost,
                video_lag_ms,
                stream_id,
                route_revision,
            }),
            Self::BitrateCommand {
                target_bitrate_kbps,
                max_bitrate_kbps,
                force_idr,
            } => semantic_message::Payload::BitrateCommand(v1::BitrateCommand {
                target_bitrate_kbps,
                max_bitrate_kbps,
                force_idr,
            }),
            Self::ActionResult {
                window_id,
                stream_id,
                action_id,
                status,
            } => semantic_message::Payload::ActionResult(v1::ActionResult {
                window_id,
                stream_id,
                action_id,
                status,
            }),
            Self::PlaybackState {
                video_paused,
                fps_limit,
            } => semantic_message::Payload::PlaybackState(v1::PlaybackState {
                video_paused,
                fps_limit,
            }),
            Self::InputFrameMarker {
                window_id,
                tap_id,
                injected_ts_us,
                stream_id,
            } => semantic_message::Payload::InputFrameMarker(v1::InputFrameMarker {
                window_id,
                tap_id,
                injected_ts_us,
                stream_id,
            }),
            Self::PaneLayoutEdit {
                window_id,
                layout_id,
                right_edges,
                horizontal_splits,
                preferred_column,
                reset,
            } => semantic_message::Payload::PaneLayoutEdit(v1::PaneLayoutEdit {
                window_id,
                layout_id,
                right_edges,
                horizontal_splits,
                preferred_column,
                reset,
            }),
            Self::SelectPane {
                window_id,
                pane_index,
                stream_id,
            } => semantic_message::Payload::SelectPane(v1::SelectPane {
                window_id,
                pane_index,
                stream_id,
            }),
            Self::NativePopupEvent {
                is_open,
                kind,
                title,
                message,
                actions,
                window_id,
                stream_id,
                popup_id,
            } => semantic_message::Payload::NativePopupEvent(v1::NativePopupEvent {
                is_open,
                kind,
                title,
                message,
                actions: actions.into_iter().map(Into::into).collect(),
                window_id,
                stream_id,
                popup_id,
            }),
            Self::TerminalCommand {
                kind,
                data,
                cols,
                rows,
                cwd,
            } => semantic_message::Payload::TerminalCommand(v1::TerminalCommand {
                kind: kind as i32,
                data,
                cols,
                rows,
                cwd,
            }),
            Self::TerminalOutput {
                data,
                exited,
                exit_code,
            } => semantic_message::Payload::TerminalOutput(v1::TerminalOutput {
                data,
                exited,
                exit_code,
            }),
            Self::FileListRequest { path } => {
                semantic_message::Payload::FileListRequest(v1::FileListRequest { path })
            }
            Self::FileListResponse {
                path,
                parent_path,
                entries,
                error,
            } => semantic_message::Payload::FileListResponse(v1::FileListResponse {
                path,
                parent_path,
                entries: entries.into_iter().map(Into::into).collect(),
                error,
            }),
            Self::FilePreviewRequest { path, max_bytes } => {
                semantic_message::Payload::FilePreviewRequest(v1::FilePreviewRequest {
                    path,
                    max_bytes,
                })
            }
            Self::FilePreviewResponse {
                path,
                mime_type,
                content,
                truncated,
                error,
            } => semantic_message::Payload::FilePreviewResponse(v1::FilePreviewResponse {
                path,
                mime_type,
                content,
                truncated,
                error,
            }),
        };
        v1::SemanticMessage {
            seq: 0,
            payload: Some(payload),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use prost::Message;

    fn roundtrip(event: FfiSemanticEvent) {
        let message = event.into_proto();
        let encoded = message.encode_to_vec();
        let wire = v1::SemanticMessage::decode(encoded.as_slice()).unwrap();
        assert_eq!(FfiSemanticEvent::from_proto(wire).unwrap().into_proto(), message);
    }

    #[test]
    fn clipboard_subscription_is_explicit_and_independent_of_clipboard_data() {
        for enabled in [false, true] {
            let event = FfiControlEvent::ClipboardSubscription { enabled };
            let wire = event.into_proto().encode_to_vec();
            let decoded = v1::ControlMessage::decode(wire.as_slice()).unwrap();
            assert!(matches!(FfiControlEvent::from_proto(decoded),
                Some(FfiControlEvent::ClipboardSubscription { enabled: value }) if value == enabled));
        }
        assert!(FfiControlEvent::from_proto(v1::ControlMessage::default()).is_none());
    }

    #[test]
    fn network_feedback_roundtrips_and_old_messages_do_not_opt_in() {
        let hints = FfiSemanticEvent::MediaStats {
            decoded_fps: 29.5, render_delay_ms: 50, dropped_frames: 2,
            request_idr: true, estimated_rtt_ms: 63, activity: 3, bottleneck: 1,
            network_cost: 2, video_lag_ms: 432, stream_id: 313, route_revision: 8,
        };
        roundtrip(hints);
        // SemanticMessage.media_stats (14), with only request_idr (4) and RTT (5).
        let wire = v1::SemanticMessage::decode(&[0x72, 4, 0x20, 1, 0x28, 42][..]).unwrap();
        assert!(matches!(FfiSemanticEvent::from_proto(wire), Some(FfiSemanticEvent::MediaStats {
            request_idr: true, estimated_rtt_ms: 42, activity: 0, bottleneck: 0,
            network_cost: 0, video_lag_ms: 0, stream_id: 0, route_revision: 0, ..
        })));
    }

    #[test]
    fn window_capability_survives_ffi_and_wire() {
        for (request_id, supports_whole_window) in [(0, false), (u64::MAX, true)] {
            for event in [
                FfiControlEvent::LaunchApp {
                    bundle_id: "test.app".into(), request_id, supports_whole_window,
                },
                FfiControlEvent::SelectWindow {
                    window_id: 42, requested_mode: 255, request_id, supports_whole_window,
                },
            ] {
                let original = event.into_proto();
                let wire = v1::ControlMessage::decode(original.encode_to_vec().as_slice()).unwrap();
                assert_eq!(FfiControlEvent::from_proto(wire).unwrap().into_proto(), original);
            }
        }
        // Pre-capability wire format: SelectWindow(42, 255) and LaunchApp("a").
        for bytes in [
            &[0x3a, 5, 8, 42, 16, 0xff, 1][..],
            &[0x42, 3, 10, 1, b'a'][..],
        ] {
            let event = FfiControlEvent::from_proto(v1::ControlMessage::decode(bytes).unwrap());
            assert!(matches!(event,
                Some(FfiControlEvent::SelectWindow { supports_whole_window: false, .. })
                | Some(FfiControlEvent::LaunchApp { supports_whole_window: false, .. })
            ));
        }
    }

    #[test]
    fn whole_window_and_content_are_distinct() {
        let content = v1::RectF { x: 0.0, y: 44.5, width: 800.0, height: 555.5 };
        let whole = v1::RectF { y: 0.0, height: 600.0, ..content };
        let geometry = v1::WindowGeometry {
            revision: 900, window_width: 800.0, window_height: 600.0,
            content: Some(content), coverage: Some(whole),
        };
        let layout = |mode, geometry| v1::SemanticMessage {
            seq: 0,
            payload: Some(semantic_message::Payload::WindowLayoutMeta(v1::WindowLayoutMeta {
                active_mode: mode, stream_id: 900, geometry,
                ..Default::default()
            })),
        };
        let partial = v1::WindowGeometry { coverage: Some(content), ..geometry };
        for msg in [layout(249, Some(geometry)), layout(255, Some(partial)), layout(255, None)] {
            let wire = v1::SemanticMessage::decode(msg.encode_to_vec().as_slice()).unwrap();
            assert_eq!(FfiSemanticEvent::from_proto(wire).unwrap().into_proto(), msg);
        }
        roundtrip(FfiSemanticEvent::SelectPane { window_id: 42, pane_index: 249, stream_id: 900 });
        for bad in [
            layout(249, None),
            layout(249, Some(partial)),
            layout(249 + 256, Some(geometry)),
            layout(249, Some(v1::WindowGeometry { revision: 899, ..geometry })),
            layout(249, Some(v1::WindowGeometry { content: None, ..geometry })),
            layout(255, Some(v1::WindowGeometry { coverage: None, ..partial })),
            layout(255, Some(v1::WindowGeometry { window_height: f32::NAN, ..partial })),
            layout(0, Some(v1::WindowGeometry {
                coverage: Some(v1::RectF { x: 1.0, ..content }), ..partial
            })),
            layout(0, Some(v1::WindowGeometry {
                coverage: Some(v1::RectF { width: f32::INFINITY, ..content }), ..partial
            })),
        ] {
            assert!(FfiSemanticEvent::from_proto(bad).is_none());
        }
    }

    #[test]
    fn playback_and_input_markers_survive_ffi_and_wire() {
        roundtrip(FfiSemanticEvent::PlaybackState {
            video_paused: true,
            fps_limit: 30,
        });
        roundtrip(FfiSemanticEvent::InputFrameMarker {
            window_id: 123,
            tap_id: u64::MAX,
            injected_ts_us: 1_720_000_000_000_000,
            stream_id: 900,
        });
    }

    #[test]
    fn layout_and_tap_fields_survive_ffi_and_wire() {
        roundtrip(FfiSemanticEvent::PaneLayoutEdit {
            window_id: 42,
            layout_id: u64::MAX,
            right_edges: vec![0.35, 1.0],
            horizontal_splits: vec![0.0, 0.7],
            preferred_column: 1,
            reset: false,
        });
        roundtrip(FfiSemanticEvent::WindowLayoutMeta {
            window_id: 42,
            active_mode: 255,
            frame_width: 1200,
            frame_height: 900,
            scale_factor: 2.0,
            panes: vec![],
            rail_actions: vec![],
            layout_id: 751,
            content_top: 0.05,
            has_custom_layout: true,
            preferred_column: 1,
            stream_id: 900,
            request_id: 39,
            popup_view: true,
            supports_action_results: true,
            unavailable_reason: 2,
            geometry: None,
        });
        roundtrip(FfiSemanticEvent::FocusInputState {
            is_editable: false,
            input_rect_norm: FfiRectF { x: 0.2, y: 0.8, width: 0.3, height: 0.1 },
            role: String::new(),
            has_selection: false,
            is_secure: false,
            window_id: 42,
            tap_id: 321,
            navigation_hit: true,
            stream_id: 900,
            caret_rect_norm: Some(FfiRectF { x: 0.2, y: 0.8, width: 0.01, height: 0.1 }),
            refresh: true,
        });
        roundtrip(FfiSemanticEvent::PointerInput {
            window_id: 42,
            phase: 0,
            x_norm: 0.2,
            y_norm: 0.8,
            magnetic_assist: true,
            tap_id: 321,
            stream_id: 900,
        });
    }

    #[test]
    fn action_results_survive_wire_without_content() {
        roundtrip(FfiSemanticEvent::ActionResult {
            window_id: 42,
            stream_id: 976,
            action_id: u64::MAX,
            status: 4,
        });
    }

    #[test]
    fn menu_context_and_input_target_survive_wire() {
        let leaf = FfiMenuItemNode {
            node_id: 78, title: "Wrap".into(), shortcut: "⌥⌘W".into(), enabled: true,
            is_separator: false, checked: true, children: vec![],
        };
        roundtrip(FfiSemanticEvent::NativePopupEvent {
            is_open: true, kind: "menu".into(), title: "Edit".into(), message: String::new(),
            window_id: 100, stream_id: 900, popup_id: 7777,
            actions: vec![FfiPopupActionItem {
                node_id: 77, title: "Format".into(), shortcut: String::new(), enabled: true,
                is_default: false, is_destructive: false, checked: false, children: vec![leaf.clone()],
            }],
        });
        roundtrip(FfiSemanticEvent::MenuTreeResponse {
            window_id: 100, source: 0, items: vec![leaf], stream_id: 900, request_id: 7777,
        });
        roundtrip(FfiSemanticEvent::InvokeMenuItem {
            window_id: 100, node_id: 78, stream_id: 900, menu_id: 7777,
            action_id: 4321,
        });
        roundtrip(FfiSemanticEvent::TextCommit {
            text: "文".into(), window_id: 100, stream_id: 900, tap_id: 321,
            action_id: 4321,
        });
        roundtrip(FfiSemanticEvent::KeyCombo {
            key_code: 36, modifiers: 0, is_down: true, is_tap: true,
            window_id: 100, stream_id: 900, tap_id: 321,
            action_id: 4321,
        });
    }
}
