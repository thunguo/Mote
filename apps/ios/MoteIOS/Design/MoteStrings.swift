import Foundation

/// Automatic bilingual localization following iOS system language (`zh-Hans` / `en`).
public enum L10n {
    public static var isChinese: Bool {
        Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
    }

    public static func t(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }

    // Tabs
    public static var tabApps: String { t("应用", "Apps") }
    public static var tabTerminal: String { t("终端", "Terminal") }
    public static var tabFiles: String { t("文件", "Files") }

    // Pairing & Welcome
    public static var tagline: String { t("像原生手机应用一样，顺滑操控你的 Mac", "Control your Mac as naturally as a native iPhone app") }
    public static var yourMacs: String { t("我的 Mac", "Your Macs") }
    public static var tapToReconnect: String { t("轻点立即连接", "Tap to connect") }
    public static var scanMacQR: String { t("扫描 Mac 二维码", "Scan Mac QR Code") }
    public static var pastePairingCode: String { t("粘贴配对码…", "Paste Pairing Code…") }
    public static var networkAndRelay: String { t("网络与中继设置", "Network & Relay") }
    public static var pairWithCode: String { t("使用配对码连接", "Pair with Code") }
    public static var pairingTicketSection: String { t("配对码内容（JSON）", "Pairing Ticket JSON") }
    public static var cancel: String { t("取消", "Cancel") }
    public static var connect: String { t("连接", "Connect") }
    public static var done: String { t("完成", "Done") }
    public static var pointAtQR: String { t("对准 Mac 菜单栏中 Mote 的二维码", "Align the QR code shown in Mote on your Mac") }
    public static var cameraDeniedTitle: String { t("需要相机权限", "Camera Access Needed") }
    public static var cameraDeniedDesc: String { t("请前往系统设置允许 Mote 使用相机来扫描配对二维码。", "Allow camera access in Settings to scan your Mac’s pairing QR code.") }
    public static var openSettings: String { t("打开系统设置", "Open Settings") }
    public static func connectingTo(_ name: String) -> String { t("正在连接 \(name)…", "Connecting to \(name)…") }

    // Connection & Transport Paths
    public static var directShort: String { t("IP 直连", "Direct IP") }
    public static var relayShort: String { t("中继", "Relay") }
    public static var privateIPFull: String { t("IP 直连 · 私有或共享地址", "Direct IP · private or shared") }
    public static var otherIPFull: String { t("IP 直连 · 其他地址", "Direct IP · other address") }
    public static var relayFull: String { t("加密中继", "Encrypted Relay") }
    public static var quicConnecting: String { t("路径协商中", "Negotiating") }
    public static var reconnecting: String { t("正在重新连接…", "Reconnecting…") }
    public static var live: String { t("实时", "Live") }

    // Connection Settings Sheet
    public static var connectionTitle: String { t("连接与设置", "Connection") }
    public static var sectionStatus: String { t("实时链路", "Live Link") }
    public static var hostLabel: String { t("Mac 主机", "Mac Host") }
    public static var pathLabel: String { t("传输路径", "Transport Path") }
    public static var latencyLabel: String { t("控制往返", "Control RTT") }
    public static var sectionControls: String { t("远程隐私与音频", "Privacy & Audio") }
    public static var privacyCurtain: String { t("隐私幕布", "Privacy Curtain") }
    public static var privacyCurtainFooter: String { t("开启后将熄灭 Mac 物理屏幕，保护桌面内容不被旁人看到。", "Blanks your Mac’s physical displays while you control it remotely.") }
    public static var macAudioForward: String { t("Mac 实时音频转发", "Mac Live Audio") }
    public static var macAudioOn: String { t("声音已开", "Audio On") }
    public static var macAudioOff: String { t("Mac 声音", "Mac Audio") }
    public static var macAudioFooter: String { t("以 48 kHz Opus 低延迟将 Mac 系统声音转发到手机，支持后台与锁屏持续聆听。", "Streams 48 kHz Opus Mac system audio to iPhone and keeps playing in background.") }
    public static var sectionClipboard: String { t("剪贴板同步", "Clipboard Sync") }
    public static var autoSyncClipboard: String { t("切回前台自动同步到 Mac", "Auto-Sync on Return") }
    public static var pushClipboardToMac: String { t("一键推送手机剪贴板到 Mac", "Send iPhone Clipboard to Mac") }
    public static var clipboardFooter: String { t("Mac 复制文字或截图将全自动同步到手机（零弹窗）；点击上方系统按钮可免弹窗推送文字或图片到 Mac。", "Mac text & screenshots sync automatically to iPhone. Use the button above to send text or images to Mac with zero iOS prompt.") }
    public static var toastSyncedFromMacText: String { t("已同步 Mac 剪贴板", "Synced Mac Clipboard") }
    public static var toastSyncedFromMacImage: String { t("已同步 Mac 图片到剪贴板", "Synced Mac Image") }
    public static var toastPushedToMacText: String { t("已发送文字到 Mac 剪贴板", "Sent Text to Mac") }
    public static var toastPushedToMacImage: String { t("已发送图片到 Mac 剪贴板", "Sent Image to Mac") }
    public static var sectionCustomRelay: String { t("中继服务器", "Relay servers") }
    public static var saveAndReconnect: String { t("保存并应用", "Save & Apply") }
    public static var clearRelay: String { t("恢复默认", "Reset Default") }
    public static var disconnectMac: String { t("断开此 Mac 连接", "Disconnect Mac") }

    // Apps Home (Stage)
    public static var searchMacApps: String { t("搜索 Mac 应用与窗口", "Search Mac apps & windows") }
    public static var continueActive: String { t("继续当前工作", "Continue") }
    public static var openAction: String { t("进入", "Open") }
    public static var runningWindows: String { t("打开的窗口", "Open Windows") }
    public static var quickLaunch: String { t("快速启动", "Quick Launch") }
    public static var dockTitle: String { t("Mac 程序坞", "Mac Dock") }
    public static var privacyOn: String { t("隐私幕布已开启", "Privacy On") }
    public static var privacyOff: String { t("隐私幕布", "Privacy Curtain") }
    public static var connectionDetails: String { t("链路详情", "Connection") }
    public static var activeBadge: String { t("活跃", "Active") }
    public static var noOpenWindows: String { t("暂无打开的窗口", "No Open Windows") }
    public static var noOpenWindowsDesc: String { t("从下方程序坞打开应用，或直接切换到「终端」与「文件」标签。", "Launch an app from your Dock below, or switch to Terminal or Files.") }
    public static var openCarvedColumns: String { t("按默认布局打开", "Open Default Layout") }
    public static var openFullWindow: String { t("保持 Mac 尺寸打开", "Keep Mac Window Size") }
    public static var closeWindow: String { t("关闭窗口", "Close Window") }
    public static var runningStatus: String { t("运行中", "Running") }
    public static var applicationStatus: String { t("应用程序", "Application") }

    // Carved App Workspace
    public static var railButton: String { t("边栏", "Rail") }
    public static var adjustLayout: String { t("调整分栏", "Edit Columns") }
    public static var followPanes: String { t("跟随操作切栏", "Follow Navigation") }
    public static var layoutControls: String { t("布局与控制", "Layout and Controls") }
    public static var fullPane: String { t("全窗", "Window") }
    public static var wholeColumn: String { t("整体", "Whole") }
    public static var fitColumn: String { t("恢复适配", "Fit Column") }
    public static var fillMacScreen: String { t("铺满 Mac 屏幕", "Fill Mac Screen") }
    public static var portraitMobileFit: String { t("适合竖屏", "Fit Portrait") }
    public static var restoreOriginalSize: String { t("恢复 Mac 原尺寸", "Restore Original Size") }
    public static var connectingApp: String { t("正在切换画面…", "Switching view…") }
    public static var macMenus: String { t("应用菜单", "App Menus") }
    public static var searchCommands: String { t("搜索菜单命令…", "Search commands…") }
    public static var noMenuItems: String { t("暂无可用菜单", "No Menu Items") }
    public static var noMenuItemsDesc: String { t("请确认 Mac 端已授予 Mote 辅助功能权限。", "Make sure Accessibility permission is granted to Mote on your Mac.") }
    public static var macAlert: String { t("Mac 提示", "Mac Alert") }
    public static var actionsTitle: String { t("操作", "Actions") }
    public static var dismiss: String { t("关闭", "Dismiss") }

    public static func localizePaneLabel(_ raw: String) -> String {
        guard isChinese else { return raw }
        if raw.hasPrefix("Column "), let n = Int(raw.dropFirst(7)) { return "第 \(n) 栏" }
        switch raw.lowercased() {
        case "sidebar": return "侧栏"
        case "main": return "主区"
        case "right", "inspector": return "右栏"
        case "nav": return "导航"
        case "rail": return "边栏"
        case "top": return "上半"
        case "bottom": return "下半"
        case "full": return "全窗"
        default: return raw
        }
    }

    // Native Input Bar
    public static var paste: String { t("粘贴", "Paste") }
    public static var typeToMac: String { t("输入或语音听写发送到 Mac…", "Type or dictate to Mac…") }
    public static var typeSecureToMac: String { t("安全输入到 Mac…", "Type securely to Mac…") }

    // Native Terminal
    public static var startingShell: String { t("正在连接 Mac 终端 (/bin/zsh -l)…", "Starting Mac shell (/bin/zsh -l)…") }
    public static var runCommandPlaceholder: String { t("在 Mac 上执行命令…", "Run command on Mac…") }
    public static var fontLarger: String { t("增大字号", "Larger Text") }
    public static var fontSmaller: String { t("减小字号", "Smaller Text") }
    public static var fontReset: String { t("默认字号 (13 pt)", "Default Size (13 pt)") }
    public static var clearScreen: String { t("清空终端屏幕", "Clear Screen") }
    public static var restartShell: String { t("重启终端会话", "Restart Shell") }

    // Native Files
    public static var homeDir: String { t("个人", "Home") }
    public static var desktopDir: String { t("桌面", "Desktop") }
    public static var downloadsDir: String { t("下载", "Downloads") }
    public static var documentsDir: String { t("文稿", "Documents") }
    public static var filterFolder: String { t("筛选当前目录…", "Filter folder…") }
    public static var sortBy: String { t("排序方式", "Sort By") }
    public static var sortName: String { t("按名称", "Name") }
    public static var sortDate: String { t("按修改日期", "Date Modified") }
    public static var sortSize: String { t("按大小", "Size") }
    public static var cannotOpenFolder: String { t("无法打开文件夹", "Cannot Open Folder") }
    public static var loadingFiles: String { t("正在读取 Mac 目录…", "Loading Mac files…") }
    public static var emptyFolder: String { t("空文件夹", "Empty Folder") }
    public static var previewFailed: String { t("预览失败", "Preview Failed") }
    public static var binaryFile: String { t("二进制文件", "Binary File") }
    public static var binaryFileDesc: String { t("暂不支持以纯文本方式渲染此文件。", "Cannot render this file as plain text.") }
    public static var copyText: String { t("复制", "Copy") }
    public static var copiedText: String { t("已复制", "Copied") }
    public static func linesCount(_ count: Int) -> String {
        t("\(count) 行", "\(count) lines")
    }
    public static func truncatedBanner(_ sizeStr: String) -> String {
        t("仅展示前 \(sizeStr) 内容", "Showing first \(sizeStr)")
    }
}
