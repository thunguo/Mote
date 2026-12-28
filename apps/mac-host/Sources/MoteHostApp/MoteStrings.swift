import Foundation

/// Lightweight automatic bilingual localization following macOS system language (`zh-Hans` / `en`).
enum MoteStrings {
    static var isChinese: Bool {
        Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
    }

    static func t(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }

    // Status & Transport
    static var ready: String { t("已就绪", "Ready") }
    static var waiting: String { t("等待手机连接", "Waiting for a phone") }
    static var connected: String { t("已连接", "Connected") }
    static var unavailable: String { t("暂不可用", "Unavailable") }
    static var readyWaiting: String { ready + " · " + waiting }
    static var starting: String { t("正在启动 Mote…", "Starting Mote…") }
    static var directIP: String { t("IP 直连", "Direct IP") }
    static var negotiating: String { t("路径协商中", "Negotiating") }
    static var quicRTT: String { "Mac QUIC RTT" }
    static var systemNetwork: String { t("Mac 系统网络", "Mac system network") }
    static var relayEncrypted: String { t("加密中继", "Encrypted Relay") }

    // Permissions
    static var permissionsHeader: String { t("需要授权", "Permissions Needed") }
    static var permissionPrompt: String { t("请在系统设置中允许以下权限", "Allow access in System Settings") }
    static var permissionNote: String { t("允许后，Mote 会重新检查权限。", "Mote will check again after you grant access.") }
    static var screenRecording: String { t("屏幕录制", "Screen Recording") }
    static var accessibility: String { t("辅助功能", "Accessibility") }
    static var grant: String { t("前往授权", "Grant") }
    static var granted: String { t("已授权", "Granted") }

    // Menu Bar Controls
    static var privacyCurtain: String { t("隐私幕布", "Privacy Curtain") }
    static var privacyCurtainHint: String { t("遮住 Mac 屏幕。按 ⌃⌥⌘ Esc 可在本机解除。", "Cover Mac displays. Press ⌃⌥⌘ Esc on this Mac to uncover them.") }
    static var curtainFailed: String { t("幕布未开启。无法确认所有屏幕都被遮住，或解除快捷键已被占用。", "Curtain off. A display could not be covered or the release shortcut is unavailable.") }
    static var pairNewDevice: String { t("配对设备", "Pair Device") }
    static var scanPhone: String { t("手机扫码", "Scan with phone") }
    static var hideQR: String { t("收起二维码", "Hide QR Code") }
    static var scanPrompt: String { t("用手机上的 Mote 扫码", "Scan with Mote on your phone") }
    static var qrError: String { t("无法生成配对码，请重试。", "Couldn’t generate a code. Try again.") }
    static var copyCode: String { t("复制配对码", "Copy Code") }
    static var copied: String { t("已复制", "Copied") }
    static var refreshQR: String { t("刷新", "Refresh") }
    static var settings: String { t("设置…", "Settings…") }
    static var captureScope: String { t("采集范围", "Capture Scope") }
    static var relayApplied: String { t("已保存并重启传输引擎", "Saved and restarted transport") }
    static var liveConnection: String { t("当前连接", "Current Connection") }
    static var selectedPath: String { t("已选路径", "Selected Path") }
    static var quitMote: String { t("退出 Mote", "Quit Mote") }
    static func expiresIn(_ secs: Int) -> String {
        t("剩余 \(secs) 秒", "\(secs)s left")
    }
    static func pairedWith(_ name: String) -> String {
        t("已成功配对 \(name)", "Paired with \(name)")
    }

    /// HostCore joins the application and its pane label. Never show the document title here.
    static func layout(_ label: String) -> String {
        guard isChinese else { return label }
        if label == "Native Tab" { return "原生标签页" }
        guard let delimiter = label.range(of: " · ", options: .backwards) else { return label }
        let part = String(label[delimiter.upperBound...])
        let localized: String
        switch part.lowercased() {
        case "window", "full": localized = "全窗"
        case "content": localized = "内容区"
        case "dialog": localized = "对话框"
        case "main": localized = "主区"
        case "sidebar": localized = "侧栏"
        case "right", "inspector": localized = "右栏"
        case "nav": localized = "导航"
        case "rail": localized = "边栏"
        case "top": localized = "上半"
        case "bottom": localized = "下半"
        default:
            guard part.hasPrefix("Column "), let number = Int(part.dropFirst(7)) else { return label }
            localized = "第 \(number) 栏"
        }
        return String(label[..<delimiter.upperBound]) + localized
    }

    // Settings Tabs & Rows
    static var tabGeneral: String { t("通用", "General") }
    static var tabNetwork: String { t("网络", "Network") }
    static var tabDevices: String { t("设备", "Devices") }

    static var sectionThisMac: String { t("这台 Mac", "This Mac") }
    static var hostName: String { t("设备名称", "Host Name") }
    static var keepAwake: String { t("远程连接时防止 Mac 休眠", "Keep Mac Awake During Sessions") }
    static var keepAwakeDesc: String { t("连接期间防止 Mac 因闲置而休眠", "Prevents idle sleep while your phone is connected") }
    static var windowRestore: String { t("断开时还原窗口", "Restore on Disconnect") }
    static var windowRestoreDesc: String { t("仅还原仍由 Mote 调整的窗口", "Only windows last adjusted by Mote") }
    static var windowRestoreNote: String { t("如果你在 Mac 上亲自移动或缩放过窗口，将保留你的调整。", "If you move or resize a window on the Mac, Mote keeps your changes.") }
    static var sectionPermissions: String { t("系统权限", "System Permissions") }

    static var sectionIdentity: String { t("传输与身份", "Transport & Identity") }
    static var endpointID: String { t("节点 ID", "Endpoint ID") }
    static var copy: String { t("复制", "Copy") }
    static var transportMode: String { t("传输协议", "Transport") }
    static var transportValue: String { "iroh QUIC" }
    static var relayConnection: String { t("Mac 中继连接", "Mac relay connection") }
    static var routeRevision: String { t("当前路径序号", "Path revision") }
    static var packetCounts: String { t("本路径收发包（发 / 收，含探测）", "Path packets (sent / received, incl. probes)") }
    static var sectionCustomRelay: String { t("中继设置", "Relay settings") }
    static var relayMode: String { t("策略", "Policy") }
    static var builtIn: String { t("内置默认", "Built-in") }
    static var publicFallback: String { t("允许公共回退", "Allow public") }
    static var privateOnly: String { t("仅私有", "Private only") }
    static var relayURLPlaceholder: String { t("输入中继网址，用换行或逗号分隔", "Enter relay URLs separated by commas or new lines") }
    static var fallbackHelp: String { t("自定义中继与公共中继同时参与选择，可能优先连接公共中继。", "Custom and public relays are eligible. A public relay may be selected first.") }
    static var privateHelp: String { t("只允许列表内的中继，保留 IP 直连。关闭公共发现和 mDNS。手机需配置兼容的中继地址。", "Only listed relays and direct IP connections are allowed. Public discovery and mDNS are off. Configure compatible relays on the phone.") }
    static var invalidRelay: String { t("中继设置未生效。请在网络设置中检查策略和每个中继网址，再保存。", "Relay settings were not applied. Check the policy and each URL in Network before saving.") }
    static var hostStartFailed: String { t("传输服务未启动，请检查网络设置后重试。", "Transport could not start. Check Network settings and retry.") }
    static var relayRestored: String { t("新设置未保存，已恢复上次的网络设置。", "Changes were not saved. Previous network settings restored.") }
    static var publicRestartPaused: String { t("仅私有中继未能启动，已暂停服务。请修改后重试，或明确选择允许公共中继再启动。", "Private relays could not start. Service paused. Retry or explicitly select a public relay policy.") }
    static var retryTransport: String { t("重试启动", "Retry Start") }
    static var relayFooter: String { t("如果直连不可用，可通过默认中继连接。", "Default relays can connect you if a direct path is unavailable.") }
    static var reconnectNote: String { t("更改配置后，手机需要重新连接。", "Your phone needs to reconnect after a change.") }
    static var applyAndRestart: String { t("保存并重连", "Save & Reconnect") }

    static var sectionPairedDevices: String { t("已信任的设备", "Trusted Devices") }
    static var noPairedTitle: String { t("尚未配对设备", "No Paired Devices") }
    static var noPairedDesc: String { t("在 Mote 菜单栏中点「配对设备」，用手机扫码。", "Choose “Pair Device” in the Mote menu and scan with your phone.") }
    static var revoke: String { t("撤销信任", "Revoke Trust") }
    static var revokeHint: String { t("撤销后，需要在这台 Mac 上重新配对。", "Once revoked, the device must pair again on this Mac.") }
    static func revokePrompt(_ name: String) -> String {
        t("撤销对 \(name) 的信任？", "Revoke trust for \(name)?")
    }
    static var revokeNote: String { t("这台设备以后需要重新配对。", "This device will need to pair again.") }
    static var revokeOnlineNote: String { t("撤销后将断开这台设备。下次连接需要重新配对。", "This device will disconnect and need to pair again.") }
    static var revokeAndDisconnect: String { t("撤销并断开", "Revoke & End") }
    static var disconnect: String { t("断开连接", "Disconnect") }
    static func disconnectPrompt(_ name: String) -> String { t("断开与 \(name) 的连接？", "Disconnect \(name)?") }
    static var disconnectNote: String { t("将重启传输服务。这台设备仍受信任，可能会自动重连。", "Transport will restart. This device stays trusted and may reconnect automatically.") }
    static var deviceChanged: String { t("设备或连接状态已变化，请核对后重试。", "The device or connection changed. Check the list and try again.") }
    static var revokeError: String { t("未能撤销信任，请检查设备列表后重试。", "Couldn’t revoke trust. Check the device list and try again.") }
    static var cancel: String { t("取消", "Cancel") }
}
