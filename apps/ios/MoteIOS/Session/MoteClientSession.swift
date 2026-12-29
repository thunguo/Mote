import Foundation
import Network
import SwiftUI

#if os(iOS)
import UIKit

public enum MoteConnectionState: Equatable {
    case disconnected
    case connecting(String)
    case connected(hostName: String)
    case reconnecting(String)
    case error(String)
}

public enum MoteMainTab: Hashable {
    case apps
    case terminal
    case files
}

public struct FilePreviewModel: Equatable, Identifiable {
    public let id = UUID()
    public let path: String
    public let mimeType: String
    public let content: Data
    public let truncated: Bool
    public let error: String

    public var fileName: String {
        URL(fileURLWithPath: path).lastPathComponent
    }
}

/// Central iOS v1.0 observable state store powering the unified 3-Tab Native App Shell:
/// - Tab 1 (Apps): Semantic + Visual Column Carving (`sourceRect`) + Option-A Native Popups + Auto-Follow
/// - Tab 2 (Terminal): Real macOS `/bin/zsh -l` POSIX PTY over QUIC
/// - Tab 3 (Files): Native Mac file browser & text/image previewer over QUIC
@MainActor
public final class MoteClientSession: ObservableObject {
    @Published public var connectionState: MoteConnectionState = .disconnected
    @Published public var isPairedConnectedShellVisible: Bool = false
    @Published public var selectedTab: MoteMainTab = .apps
    @Published public var savedHosts: [SavedMacHost] = []

    // Apps & Carved Window state
    @Published public var windows: [FfiWindowSummary] = []
    @Published public var dockApps: [FfiDockApp] = []
    @Published private(set) var favorites: FavoriteApps?
    @Published private(set) var awaitingPaneRestore = false
    private var windowMemory = WindowMemory()
    @Published private(set) var previousDocument: FfiWindowSummary?
    private var canvas = CanvasContinuity()
    @Published private(set) var viewRevision: UInt64 = 0
    private(set) var editingOrigin: Int?

    var videoRegion: VideoRegion {
        layoutMeta?.region(for: activePaneIndex) ?? .full
    }

    private func requireViewPresentation() {
        recovery = FrameRecovery()
        activity = VideoActivity()
        viewRevision &+= 1
        canvas.beginView(viewRevision)
    }
    @Published private(set) var performance = InteractionTimings()
    private var recovery = FrameRecovery()
    private var activity = VideoActivity()
    @Published private(set) var videoHints = VideoActivity.Hints()
    @Published var adaptiveVideo = UserDefaults.standard.object(forKey: "mote.ios.adaptive_video") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(adaptiveVideo, forKey: "mote.ios.adaptive_video")
            activity = VideoActivity()
            videoHints = .init()
        }
    }
    @Published private(set) var holdingPane = false
    private var routeRecovery = RouteRecovery()
    private var migrationWindow: WindowMemory.Window?
    @Published private(set) var verifyingRoute = false
    private var queuedPane: WindowMemory.Pane?
    private var reboundPane = false
    private var frameTimeout: Task<Void, Never>?
    private var inputTimeout: Task<Void, Never>?
    private var keystrokes = PendingKeystrokes()
    private var receipts = ActionReceipts()
    private var lastActionNotice: UInt64 = 0

    struct VideoCounts: Equatable {
        let captured, encoded, written, skipped: UInt64
    }
    @Published private(set) var videoCounts: VideoCounts?
    @Published private(set) var videoStalled = false
    private var videoWatch = VideoProgressWatch()
    private var stageProgress = VideoStageProgress()
    @Published private(set) var waitingStage: VideoStageProgress.Stage?

    private func resetProgress(_ stream: UInt64 = 0) {
        videoWatch = VideoProgressWatch(stream: stream)
        activity = VideoActivity()
        videoHints = .init()
        stageProgress = VideoStageProgress()
        waitingStage = nil
        videoCounts = nil
        videoStalled = false
    }

    var canSendCanvasInput: Bool {
        guard case .connected = connectionState, !backgrounded, opening == nil, pendingLaunch == nil,
              let meta = layoutMeta, meta.windowID == activeCarvedWindowID, meta.windowID == activeWindowID,
              meta.region(for: activePaneIndex) != nil, !awaitingPaneRestore, !isAwaitingFirstFrame,
              editorLayout == nil else { return false }
        return !verifyingRoute && !videoStalled && pendingPopupAction == nil && canvas.ready && canvas.stream == meta.streamID
    }
    private var waitingForResumeSnapshot = false
    private var opening: WindowMemory.Opening?
    @Published private(set) var pendingLaunch: String?
    private var windowTimeout: Task<Void, Never>?
    @Published public var activeWindowID: UInt32 = 0
    @Published public var activeCarvedWindowID: UInt32? = nil
    private var spotlightQuery = ""
    @Published public var spotlightResults: [FfiSpotlightEntry] = []

    // Carved Column & Semantic Input/Popup state
    @Published public var layoutMeta: FfiWindowLayoutMetaState?
    @Published public var videoPixelSize: CGSize = CGSize(width: 600, height: 900)
    @Published public var isAwaitingFirstFrame: Bool = false
    @Published public var activePaneIndex: Int = 0 // 249 includes the title bar, 255 excludes it
    @Published public var focusInput: FfiFocusInputStateData = .empty
    @Published private(set) var actionMenu: ActionMenu?
    @Published private(set) var collapsedPopup: ActionMenu.ID?
    @Published private var pendingPopupAction: UInt64?
    private var menuTimeout: Task<Void, Never>?
    private var activePopup: ActionMenu? {
        actionMenu?.id.kind == .application ? nil : actionMenu
    }
    @Published public var isInputBarPresented: Bool = false {
        didSet {
            if isInputBarPresented { returnPane = nil }
            if !isInputBarPresented && oldValue {
                resetTap()
                focusedTapID = 0
                inputTargetRevision &+= 1
            }
        }
    }
    @Published private var composition = CompositionGuard()
    var choosingCandidate: Bool { isInputBarPresented && composition.blocks(inputTargetRevision) }

    func setComposing(_ composing: Bool, revision: UInt64) {
        guard revision == inputTargetRevision, composition.blocks(revision) != composing else { return }
        composition.set(composing, revision: revision, current: inputTargetRevision)
    }

    func allowLeavingInput() -> Bool {
        guard isInputBarPresented, composition.blocks(inputTargetRevision) else { return true }
        showToast(L10n.t("请先选词或取消当前拼写", "Choose a candidate or cancel composition first."), icon: "character.textbox")
        return false
    }

    @Published private(set) var inputTargetRevision: UInt64 = 0
    @Published private(set) var focusedTapID: UInt64 = 0
    private(set) var lastTapPoint = CGPoint(x: 0.5, y: 0.5)
    @Published private var pendingTap: PaneFollow?
    var awaitingInputTarget: Bool {
        guard let tap = pendingTap else { return false }
        return tap.navigationHit == nil
    }
    private var returnPane: WindowMemory.InspectorVisit?
    @Published var followPanes = UserDefaults.standard.object(forKey: "mote.ios.followPanes") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(followPanes, forKey: "mote.ios.followPanes")
            if !followPanes { returnPane = nil }
        }
    }
    @Published private(set) var editorLayout: FfiWindowLayoutMetaState?
    @Published private(set) var savingLayout = false
    @Published var layoutWarning: String?
    private var editTimeout: Task<Void, Never>?
    private var expectedLayout: (edges: [Float], splits: [Float], preferred: Int, reset: Bool)?
    private let semanticQueue = DispatchQueue(label: "mote.ios.semantic.send", qos: .userInitiated)

    // Native Terminal (PTY) state
    private var terminalBuffer = TerminalTranscript()
    @Published public private(set) var terminalTranscript: String = ""
    @Published public var isTerminalRunning: Bool = false
    @Published public var terminalExitStatus: Int32? = nil

    // Native Files state
    @Published public var currentDirPath: String = "~"
    @Published public var parentDirPath: String = ""
    @Published public var fileEntries: [FfiFileEntry] = []
    @Published public var filesError: String? = nil
    @Published public var isLoadingFiles: Bool = false
    @Published public var activeFilePreview: FilePreviewModel? = nil

    // Session telemetry, audio, clipboard & keepalive
    @Published private(set) var curtain = CurtainFeedback()
    public var curtainEnabled: Bool { curtain.enabled }
    var curtainPending: Bool { curtain.pending != nil }
    private var curtainTimeout: Task<Void, Never>?
    @Published public var audioEnabled: Bool = false
    @Published var clipboard = ClipboardPreferences() {
        didSet {
            guard clipboard != oldValue else { return }
            clipboard.save()
            if clipboard.uploads != oldValue.uploads {
                lastClipboardChangeCount = clipboard.uploads ? UIPasteboard.general.changeCount : nil
                lastClipboardHash = 0
            }
            if clipboard.downloads != oldValue.downloads { updateClipboardSubscription() }
        }
    }
    @Published private(set) var toastMessage: String?
    private(set) var windowUnshared = false
    private(set) var toastIcon = "doc.on.clipboard.fill"
    private var menuRefreshStream: UInt64?
    var canReloadMenu: Bool {
        menuRefreshStream != nil && menuRefreshStream == layoutMeta?.streamID && canSendCanvasInput
            && actionMenu == nil && !isInputBarPresented && layoutMeta?.popupView == false
    }

    func reloadExpiredMenu() {
        guard canReloadMenu else { return }
        toastMessage = nil
        openActionDrawer()
    }
    @Published private(set) var readings = NetworkReadings()
    public var connectionPathKind: UInt8 { readings.phone.kind }
    @Published public var connectionPathDetail: String = ""
    /// Foreground UI reports matched control pongs only. Never substitute host QUIC RTT.
    public var rttMs: UInt32 { readings.control ?? 0 }
    private var pathGeneration: UInt64 = 0
    private var routeRevision: UInt64 = 0
    private var routeContinuity = RouteContinuity()
    struct TransportSnapshot {
        let relayOnline: Bool
        let sent, received: UInt64
        let quality: FfiPathQuality?
    }
    @Published private(set) var transport: TransportSnapshot?
    @Published public var decodedFps: Float = 0

    public let renderer: MetalVideoRenderer?
    private let audioPlayer = OpusAudioPlayer()
    private var decoder: HardwareVideoDecoder?
    private var ffiClient: FfiMoteClient?
    private let hostStore = SavedHostStore()
    private var currentHost: SavedMacHost? {
        didSet {
            guard oldValue?.endpointID != currentHost?.endpointID else { return }
            clearCarvedContext()
            activeCarvedWindowID = nil
            activeWindowID = 0
            windows = []
            dockApps = []
            windowMemory.resetSwipeOrder()
            favorites = currentHost.map { FavoriteApps(host: $0.endpointID) }
        }
    }
    private var userRequestedDisconnect = false
    private var reconnectTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private let pathMonitor = NWPathMonitor()
    private var lastPath: NWPath?
    private var pathChangeTask: Task<Void, Never>?
    struct SystemNetwork: Equatable {
        let status: NWPath.Status
        let wifi, cellular, wired, other, expensive, constrained: Bool
        var link: RouteContinuity.Link {
            guard status == .satisfied else { return .unavailable }
            if wired { return .wired }
            if wifi { return .wifi }
            if cellular { return .cellular }
            return .other
        }

        init(_ path: NWPath) {
            status = path.status
            wifi = path.usesInterfaceType(.wifi)
            cellular = path.usesInterfaceType(.cellular)
            wired = path.usesInterfaceType(.wiredEthernet)
            other = path.usesInterfaceType(.other)
            expensive = path.isExpensive
            constrained = path.isConstrained
        }
    }
    @Published private(set) var systemNetwork: SystemNetwork?

    private var statsTask: Task<Void, Never>?
    private let media = MediaTelemetry()
    private var bridge: ClientBridgeCallback?
    private var backgrounded = false
    private var connectionWatch = ConnectionWatch()
    @Published private(set) var mediaReport = MediaTelemetry.Report()
    @Published private(set) var targetKbps: UInt32 = 0
    @Published private(set) var playbackLimit: UInt32 = 0
    private var needsIDR = false
    private var lastClipboardChangeCount: Int?
    private var lastClipboardHash: UInt64 = 0

    private let impactLight = UIImpactFeedbackGenerator(style: .light)
    private let impactMedium = UIImpactFeedbackGenerator(style: .medium)

    public init() {
        self.renderer = MetalVideoRenderer()
        self.savedHosts = hostStore.loadAll()

        self.renderer?.onVideoSizeChange = { [weak self] size in
            Task { @MainActor in
                self?.videoPixelSize = size
            }
        }

        self.decoder = HardwareVideoDecoder(
            onDecoded: { [weak self] frame in
                guard let self else { return }
                self.media.decoded(capture: frame.captureTimestampUs, probe: LumaProbe.read(frame.pixelBuffer))
                self.renderer?.submit(pixelBuffer: frame.pixelBuffer, captureTimestampUs: frame.captureTimestampUs)
            },
            onNeedKeyframe: { [weak self] in
                Task { @MainActor in
                    self?.needsIDR = true
                }
            }
        )
        decoder?.onDroppedFrames = { [media] count in media.decoderDropped(count) }
        renderer?.onPresented = { [weak self, media] capture, time, revision, fresh in
            if fresh { media.presented(capture: capture, at: time) }
            Task { @MainActor in
                guard let self, !self.backgrounded, revision == self.viewRevision else { return }
                self.canvas.didPresent(capture, view: revision)
                if self.canvas.ready, self.canvas.stream == self.videoWatch.stream {
                    self.videoWatch.presented(capture, at: time)
                    if self.videoStalled && !self.videoWatch.stalled { self.videoStalled = false }
                }
                if self.isAwaitingFirstFrame, self.canvas.ready { self.frameReady() }
                if fresh, self.verifyingRoute, self.canvas.ready, capture >= self.canvas.stream {
                    self.checkRouteRecovery(at: time, fresh: capture)
                }
                guard self.canSendCanvasInput, capture >= self.canvas.stream else { return }
                if fresh { self.connectionWatch.heardHost(at: time) }
                if self.performance.waiting { self.performance.finish(route: self.connectionPathKind, at: time) }
                if fresh, let ms = self.recovery.presented(at: time) {
                    self.performance.add(.stall, route: self.connectionPathKind, ms: ms)
                }
            }
        }
        impactLight.prepare()
        impactMedium.prepare()
        startNetworkPathMonitor()
    }

    public var shortPathLabel: String {
        switch connectionPathKind {
        case 1, 2: return L10n.directShort
        case 3: return L10n.relayShort
        default: return L10n.quicConnecting
        }
    }

    public var fullPathLabel: String {
        switch connectionPathKind {
        case 1: return L10n.privateIPFull
        case 2: return L10n.otherIPFull
        case 3: return L10n.relayFull
        default: return L10n.quicConnecting
        }
    }

    public func reconnectWithFreshClient() {
        guard let host = currentHost ?? savedHosts.first else {
            let old = ffiClient
            ffiClient = nil
            Task.detached { old?.shutdown() }
            return
        }
        userRequestedDisconnect = false
        bridge?.invalidate()
        statsTask?.cancel()
        clearCarvedContext()
        connectionState = .reconnecting(host.hostName)
        scheduleAutoReconnect(forceFreshClient: true)
    }

    private func startNetworkPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self, self.lastPath != path else { return }
                let previous = self.systemNetwork?.link
                let network = SystemNetwork(path)
                self.lastPath = path
                if self.systemNetwork != network { self.systemNetwork = network }
                guard let previous, !self.userRequestedDisconnect, let client = self.ffiClient else { return }
                // Cellular metadata, cost flags and same-interface updates can
                // change while traffic is healthy. Still notify the endpoint
                // (including Wi-Fi to Wi-Fi) without restarting the input gate.
                guard RouteContinuity.needsMigration(from: previous, to: network.link) else {
                    if self.pathChangeTask == nil { client.networkChanged() }
                    return
                }
                self.pathChangeTask?.cancel()
                if case .connected = self.connectionState, !self.backgrounded {
                    self.suspendForMigration()
                    self.clearNetworkReadings()
                    self.media.reset()
                    self.media.beginStream(self.canvas.stream)
                }
                self.pathChangeTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, let self, !self.userRequestedDisconnect, self.ffiClient === client else { return }
                    self.pathChangeTask = nil
                    client.networkChanged()
                    if case .connected = self.connectionState, !self.backgrounded {
                        self.resumeFeedback(migrating: true)
                    }
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "mote.ios.nwpath"))
    }

    public func handleSceneBecameActive() {
        endBackgroundKeepaliveTask()
        let returningFromBackground = backgrounded
        if backgrounded, activeCarvedWindowID != nil {
            performance.start(.foreground, at: MediaTelemetry.now())
            canvas.awaitFreshFrame()
            waitForFrame()
        }
        backgrounded = false
        decoder?.setPaused(false)
        updateIdleTimer()
        guard !userRequestedDisconnect else { return }
        if case .reconnecting = connectionState {
            if reconnectTask == nil { scheduleAutoReconnect(forceFreshClient: false) }
        } else if case .disconnected = connectionState {
            autoConnectIfPaired()
        } else if case .connected = connectionState {
            // An interruption such as dismissing Control Center can leave
            // the scene inactive without ever pausing the media session.
            if returningFromBackground { resumeFeedback() }
            refreshStageSnapshot()
            if clipboard.uploads {
                syncPhoneClipboardIfChanged()
            }
        }
    }

    public func handleSceneEnteredBackground() {
        UIApplication.shared.isIdleTimerDisabled = false
        backgrounded = true
        endMigration()
        bridge?.invalidateActions()
        updateClipboardSubscription()
        clearNetworkReadings()
        resetProgress(canvas.stream)
        connectionWatch = ConnectionWatch()
        performance.cancel()
        recovery = FrameRecovery()
        frameTimeout?.cancel()
        invalidateInput()
        invalidateMenus()
        returnPane = nil
        decoder?.setPaused(true)
        guard isPairedConnectedShellVisible, !userRequestedDisconnect else { return }
        sendPlaybackState(force: true)
        // The OS decides how long this task and any active audio session can run.
        endBackgroundKeepaliveTask()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "MoteSessionKeepalive") { [weak self] in
            Task { @MainActor in
                self?.endBackgroundKeepaliveTask()
            }
        }
    }

    private func endBackgroundKeepaliveTask() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }

    public func updateIdleTimer() {
        let shouldKeepAwake = isPairedConnectedShellVisible
            && (activeCarvedWindowID != nil || selectedTab == .terminal)
        UIApplication.shared.isIdleTimerDisabled = shouldKeepAwake
    }

    public var connectedHostName: String {
        let raw: String
        if case let .connected(name) = connectionState { raw = name }
        else { raw = savedHosts.first?.hostName ?? "Mac" }
        return Self.prettyHostName(raw)
    }

    public static func prettyHostName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasSuffix(".local") {
            s = String(s.dropLast(6))
        }
        return s.replacingOccurrences(of: "-", with: " ")
    }

    public var activeWindowSummary: FfiWindowSummary? {
        guard let id = activeCarvedWindowID ?? (activeWindowID == 0 ? nil : activeWindowID) else { return nil }
        return windows.first(where: { $0.windowId == id })
    }

    // MARK: - Connection & Pairing

    private func makeBridge() -> ClientBridgeCallback {
        pathChangeTask?.cancel()
        pathChangeTask = nil
        bridge?.invalidate()
        statsTask?.cancel()
        receipts.clear()
        audioPlayer.stop()
        decoder?.reset()
        renderer?.reset()
        endMigration()
        clearNetworkReadings()
        media.reset()
        mediaReport = .init()
        needsIDR = false
        targetKbps = 0
        let current = ClientBridgeCallback(session: self, decoder: decoder, audioPlayer: audioPlayer, media: media)
        bridge = current
        return current
    }

    public func pairAndConnect(ticketJSON: String) {
        userRequestedDisconnect = false
        reconnectTask?.cancel()
        reconnectTask = nil
        let meta = SavedHostStore.extractHostMetadata(fromTicketJSON: ticketJSON)
        performance = InteractionTimings()
        currentHost = meta
        connectionState = .connecting(meta?.hostName ?? "Mac")
        let cb = makeBridge()
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let client = try await self.ensureClient(for: cb)
                guard cb.valid else { return }
                try client.connectWithTicketJson(ticketJson: ticketJSON, callback: cb)
                if let meta {
                    await MainActor.run {
                        guard cb.valid else { return }
                        self.hostStore.save(meta)
                        self.savedHosts = self.hostStore.loadAll()
                    }
                }
            } catch {
                await MainActor.run {
                    guard cb.valid else { return }
                    self.connectionState = .error(error.localizedDescription)
                }
            }
        }
    }

    public func connectSavedHost(_ host: SavedMacHost) {
        userRequestedDisconnect = false
        reconnectTask?.cancel()
        reconnectTask = nil
        if host.endpointID != currentHost?.endpointID { performance = InteractionTimings() }
        currentHost = host
        connectionState = .connecting(host.hostName)
        let cb = makeBridge()
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let client = try await self.ensureClient(for: cb)
                guard cb.valid else { return }
                do {
                    try client.connectTrustedHostJson(endpointAddrJson: host.endpointAddrJSON, callback: cb)
                } catch {
                    guard cb.valid else { return }
                    try client.connectTrustedHostId(endpointId: host.endpointID, callback: cb)
                }
                let updated = SavedMacHost(
                    endpointID: host.endpointID,
                    hostName: host.hostName,
                    endpointAddrJSON: host.endpointAddrJSON,
                    lastConnectedUnix: Date().timeIntervalSince1970
                )
                await MainActor.run {
                    guard cb.valid else { return }
                    self.currentHost = updated
                    self.hostStore.save(updated)
                    self.savedHosts = self.hostStore.loadAll()
                }
            } catch {
                await MainActor.run {
                    guard cb.valid else { return }
                    self.connectionState = .error(error.localizedDescription)
                }
            }
        }
    }

    public func autoConnectIfPaired() {
        guard case .disconnected = connectionState, let latest = savedHosts.first else { return }
        connectSavedHost(latest)
    }

    public func removeSavedHost(_ host: SavedMacHost) {
        hostStore.remove(endpointID: host.endpointID)
        savedHosts = hostStore.loadAll()
    }

    public func disconnect() {
        curtainTimeout?.cancel()
        curtain = CurtainFeedback()
        userRequestedDisconnect = true
        pathChangeTask?.cancel()
        pathChangeTask = nil
        receipts.clear()
        performance = InteractionTimings()
        bridge?.invalidate()
        bridge = nil
        renderer?.reset()
        media.reset()
        reconnectTask?.cancel()
        reconnectTask = nil
        statsTask?.cancel()
        statsTask = nil
        endBackgroundKeepaliveTask()
        audioPlayer.stop()
        audioEnabled = false
        decoder?.reset()
        UIApplication.shared.isIdleTimerDisabled = false
        let old = ffiClient
        ffiClient = nil
        Task.detached { old?.shutdown() }
        connectionState = .disconnected
        clearNetworkReadings()
        isPairedConnectedShellVisible = false
        activeCarvedWindowID = nil
        clearCarvedContext()
        isTerminalRunning = false
    }

    private func scheduleAutoReconnect(forceFreshClient: Bool, immediate: Bool = false) {
        guard !userRequestedDisconnect, let host = currentHost ?? savedHosts.first else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            let delaysNs: [UInt64] = [600_000_000, 1_200_000_000, 2_000_000_000, 3_000_000_000]
            var attempt = 0
            while !Task.isCancelled {
                guard let self, !self.userRequestedDisconnect else { return }
                let delay = delaysNs[min(attempt, delaysNs.count - 1)]
                if attempt > 0 || (!forceFreshClient && !immediate) {
                    try? await Task.sleep(nanoseconds: delay)
                }
                guard !Task.isCancelled, !self.userRequestedDisconnect else { return }

                let shouldReset = forceFreshClient || attempt >= 1
                if self.activeCarvedWindowID != nil && !self.backgrounded {
                    self.performance.start(.redial, at: MediaTelemetry.now())
                }
                let cb = self.makeBridge()
                let connected = await Task.detached(priority: .userInitiated) { [weak self] () -> Bool in
                    guard let self else { return false }
                    do {
                        if shouldReset {
                            let old = await MainActor.run { () -> FfiMoteClient? in
                                guard cb.valid else { return nil }
                                let c = self.ffiClient
                                self.ffiClient = nil
                                return c
                            }
                            old?.shutdown()
                        }
                        let client = try await self.ensureClient(for: cb)
                        guard cb.valid else { return false }
                        let privateOnly = RelaySettings().mode == .privateOnly
                        if (attempt == 0 && !forceFreshClient) || privateOnly {
                            do {
                                try client.connectTrustedHostJson(endpointAddrJson: host.endpointAddrJSON, callback: cb)
                            } catch {
                                guard cb.valid else { return false }
                                try client.connectTrustedHostId(endpointId: host.endpointID, callback: cb)
                            }
                        } else {
                            try client.connectTrustedHostId(endpointId: host.endpointID, callback: cb)
                        }
                        return true
                    } catch {
                        return false
                    }
                }.value

                if connected {
                    return
                }
                attempt += 1
            }
        }
    }

    private func ensureClient(for callback: ClientBridgeCallback) async throws -> FfiMoteClient {
        if ffiClient != nil {
            let writes = pendingClientWrites(control: controlQueue, semantic: semanticQueue)
            await withCheckedContinuation { continuation in
                writes.notify(queue: .main) { continuation.resume() }
            }
        }
        // The user may disconnect or select a different host while we wait.
        guard !userRequestedDisconnect, bridge === callback, callback.valid else { throw CancellationError() }
        if let existing = ffiClient { return existing }
        let docs = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let storageDir = docs.appendingPathComponent("MoteIOS", isDirectory: true).path
        let bounds = UIScreen.main.bounds
        let scale = UIScreen.main.scale
        let relay = RelaySettings()
        let customRelay = try makeRelayConfig(mode: relay.mode.rawValue, urls: relay.candidates)
        let cfg = FfiClientConfig(
            deviceName: UIDevice.current.name,
            platform: 2, // iOS
            storageDir: storageDir,
            enableMdns: relay.mode != .privateOnly,
            enableRelay: true,
            customRelayUrl: customRelay,
            maxWidth: UInt32(bounds.width * scale),
            maxHeight: UInt32(bounds.height * scale),
            maxFps: 60
        )
        let client = try FfiMoteClient.start(config: cfg)
        self.ffiClient = client
        return client
    }

    // MARK: - Apps & Carved Column Navigation

    public func sendViewportConfig(size: CGSize, preferredMode: UInt8 = 0) {
        let scale = Float(UIScreen.main.scale)
        sendControl(.viewportConfig(
            logicalWidth: UInt32(max(320, size.width)),
            logicalHeight: UInt32(max(480, size.height)),
            scaleFactor: min(2.0, scale),
            targetFps: 60,
            preferredMode: preferredMode
        ))
    }

    public func openCarvedWindow(_ windowID: UInt32, mode: UInt8? = nil) {
        windowMemory.resetSwipeOrder()
        openWindow(windowID, mode: mode)
    }

    var canSwitchDocument: Bool {
        guard case .connected = connectionState else { return false }
        return !verifyingRoute && !backgrounded && !waitingForResumeSnapshot && pendingPopupAction == nil && actionMenu == nil
    }

    private func refreshPreviousDocument() {
        let current = activeWindowSummary.flatMap(windowKey)
        let previous = current.flatMap { windowMemory.previous(from: $0, available: windows.compactMap(windowKey)) }
        previousDocument = previous.flatMap { target in windows.first { windowKey($0) == target } }
    }

    func returnToDocument(_ displayed: FfiWindowSummary) {
        guard canSendCanvasInput, canSwitchDocument, layoutMeta?.popupView == false,
              let current = activeViewport?.window, let expected = windowKey(displayed),
              windowMemory.previous(from: current, available: windows.compactMap(windowKey)) == expected
        else { return }
        switchDocument(displayed)
    }

    /// Only a deliberate switch inside the workspace overrides a saved
    /// default column. A stale row must never open a recycled window ID.
    func switchDocument(_ summary: FfiWindowSummary) {
        guard canSwitchDocument, allowLeavingInput(), summary.windowId != activeCarvedWindowID else { return }
        guard let key = windowKey(summary),
              windows.contains(where: { windowKey($0) == key }) else {
            showToast(L10n.t("窗口已改变，请重新选择。", "Window changed. Select again."), icon: "macwindow")
            refreshStageSnapshot()
            return
        }
        windowMemory.resetSwipeOrder()
        openWindow(summary.windowId, mode: nil, resume: true)
    }

    private func openWindow(_ windowID: UInt32, mode: UInt8?, resume: Bool = false) {
        guard !verifyingRoute, allowLeavingInput() else { return }
        impactLight.impactOccurred()
        performance.cancel()
        performance.start(.open, at: MediaTelemetry.now())
        clearCarvedContext()
        activeWindowID = windowID
        activeCarvedWindowID = windowID
        isInputBarPresented = false
        selectedTab = .apps
        updateIdleTimer()
        awaitWindow(resume ? .resume : mode == nil ? .automatic : .explicit)
        sendControl(.selectWindow(windowId: windowID, requestedMode: mode ?? 0, requestId: canvas.request, supportsWholeWindow: true))
    }

    private func awaitWindow(_ kind: WindowMemory.Opening?, launching bundle: String? = nil) {
        opening = kind
        if kind != nil {
            renderer?.setCaptureFloor(nil)
            canvas.beginWindow(UInt64.random(in: 1...UInt64.max))
            isAwaitingFirstFrame = true
        }
        pendingLaunch = bundle
        windowTimeout?.cancel()
        // A window can close between enumeration and activation. Never trap the user
        // behind the first-frame veil or accept a delayed layout for another window.
        windowTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(bundle == nil ? 10 : 16))
            guard !Task.isCancelled, let self else { return }
            if self.opening != nil || self.pendingLaunch != nil { self.windowUnavailable(4) }
        }
    }

    private func windowUnavailable(_ reason: UInt32 = 0) {
        performance.finish(route: connectionPathKind, at: MediaTelemetry.now(), failed: true)
        // A capture failure may mean that the previous frame belongs to
        // another window. Remove it without the normal navigation transition.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            renderer?.reset()
            renderer?.setCaptureFloor(nil)
            invalidateInput()
            leaveCarvedWindow()
        }
        let message = switch reason {
        case 1: L10n.t("窗口已关闭，请重新选择。", "Window closed. Select another window.")
        case 2: L10n.t("Mac 无法采集这个窗口。", "Mac couldn’t capture this window.")
        case 3: L10n.t("无法确认目标窗口，请重新选择。", "Couldn’t verify the target window. Select it again.")
        case 4: L10n.t("等待窗口响应超时，请检查连接。", "Window request timed out. Check the connection.")
        case 5: L10n.t("画面未能恢复，请检查连接。", "Video didn’t resume. Check the connection.")
        case 6: L10n.t("窗口画面不可用，已停止远程操作。请重新打开。", "Window capture stopped. Reopen the window.")
        case 7: L10n.t("窗口已移动或不可见，已停止远程操作。请重新打开。",
                       "Window moved or hidden. Remote input stopped. Reopen the window.")
        case 8: L10n.t("Mac 未共享这个窗口", "Mac isn’t sharing this window")
        case 9: L10n.t("应用已启动，但还没有可用窗口。请检查 Mac。", "The app opened without an available window. Check your Mac.")
        case 10: L10n.t("Mac 未能启动这个应用，请检查是否已安装。", "Your Mac couldn’t open the app. Check that it’s installed.")
        case 11: L10n.t("Mac 的共享列表里找不到这个窗口，请重试。", "This window isn’t in your Mac’s sharing list. Try again.")
        case 12: L10n.t("已找到窗口，但没收到可用画面。请重新打开。", "The window opened without a usable frame. Please reopen it.")
        default: L10n.t("窗口暂时无法显示，请重新选择。", "Window unavailable. Please select it again.")
        }
        showToast(message, icon: "exclamationmark.triangle", extended: reason >= 6, windowUnshared: reason == 8)
    }

    // The veil stays up until both the layout and a frame for this capture have arrived.
    private func waitForFrame() {
        isAwaitingFirstFrame = true
        frameTimeout?.cancel()
        frameTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, self?.backgrounded == false else { return }
            self?.sendFeedback(forceIDR: true)
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, let self, !self.backgrounded, self.isAwaitingFirstFrame,
                  self.editorLayout == nil, self.opening == nil, self.pendingLaunch == nil else { return }
            if self.awaitingPaneRestore {
                self.performance.finish(route: self.connectionPathKind, at: MediaTelemetry.now(), failed: true)
                self.openWindow(self.activeWindowID, mode: 0)
            } else {
                self.windowUnavailable(5)
            }
        }
    }

    private func frameReady() {
        frameTimeout?.cancel()
        let wasWaiting = isAwaitingFirstFrame
        isAwaitingFirstFrame = false
        holdingPane = false
        if canSendCanvasInput, let viewport = activeViewport { windowMemory.confirm(viewport) }
        if wasWaiting && canSendCanvasInput {
            refreshPreviousDocument()
            if performance.waiting { performance.finish(route: connectionPathKind, at: MediaTelemetry.now()) }
        }
        followPendingTap()
    }

    public func leaveCarvedWindow() {
        guard allowLeavingInput() else { return }
        performance.cancel()
        clearCarvedContext()
        activeCarvedWindowID = nil
        isInputBarPresented = false
        updateIdleTimer()
        sendControl(.selectWindow(windowId: 0, requestedMode: 254, requestId: 0, supportsWholeWindow: false))
        refreshStageSnapshot()
    }

    public func refreshStageSnapshot() {
        sendControl(.selectWindow(windowId: 0, requestedMode: 250, requestId: 0, supportsWholeWindow: false))
    }

    private func resetTap() {
        if !keystrokes.isEmpty {
            actionNotice(L10n.t("输入位置未确认，部分内容未发送。请重新点选。", "Input target unconfirmed. Some edits were not sent. Tap the field again."))
        }
        inputTimeout?.cancel()
        keystrokes = PendingKeystrokes()
        pendingTap = nil
    }

    private func invalidateInput() {
        resetTap()
        isInputBarPresented = false
        focusInput = .empty
        focusedTapID = 0
    }

    private func clearCarvedContext() {
        endMigration()
        resetProgress()
        previousDocument = nil
        waitingForResumeSnapshot = false
        windowMemory.clearBackPath()
        opening = nil
        holdingPane = false
        recovery = FrameRecovery()
        reboundPane = false
        queuedPane = nil
        frameTimeout?.cancel()
        invalidateMenus()
        isAwaitingFirstFrame = false
        awaitingPaneRestore = false
        pendingLaunch = nil
        windowTimeout?.cancel()
        invalidateInput()
        returnPane = nil
        finishEditing()
        layoutMeta = nil
        layoutWarning = nil
    }

    var backPane: Int? {
        guard let meta = layoutMeta, let view = activeViewport else { return nil }
        return windowMemory.backTarget(from: view, in: meta.panes.indices.map { meta.paneKey($0) },
                                       wholeAvailable: meta.geometry != nil)
    }

    @discardableResult
    func goBackInWindow() -> Bool {
        guard allowLeavingInput() else { return true }
        // Swallow a repeat back during transition instead of exiting the document.
        if holdingPane && isAwaitingFirstFrame { return true }
        guard let meta = layoutMeta, let view = activeViewport, backPane != nil else { return false }
        guard canSendCanvasInput, actionMenu == nil,
              let target = windowMemory.goBack(from: view, in: meta.panes.indices.map { meta.paneKey($0) },
                                               wholeAvailable: meta.geometry != nil) else { return true }
        selectPane(target)
        return true
    }

    /// Explicit overview always fits. Reopening a document or canceling the
    /// editor uses the ordinary restore path and retains the user's zoom.
    func showOverview() {
        guard allowLeavingInput() else { return }
        guard canNavigatePanes, let meta = layoutMeta else { return }
        if let window = activeWindowSummary.flatMap(windowKey) {
            windowMemory.fitOverview(window, wholeAvailable: meta.geometry != nil)
        }
        selectPane(meta.overviewIndex)
    }

    var canNavigatePanes: Bool {
        guard case .connected = connectionState, !backgrounded, !verifyingRoute, !videoStalled, opening == nil, pendingPopupAction == nil,
              let meta = layoutMeta, !meta.popupView, editorLayout == nil, actionMenu == nil,
              activeCarvedWindowID == meta.windowID, activeWindowID == meta.windowID else { return false }
        return !isAwaitingFirstFrame || holdingPane
    }

    public func selectPane(_ paneIndex: Int) {
        selectPane(paneIndex, origin: nil)
    }

    private func selectPane(_ paneIndex: Int, origin: WindowMemory.Viewport?) {
        guard allowLeavingInput() else { return }
        guard canNavigatePanes, let meta = layoutMeta,
              paneIndex == meta.overviewIndex || paneIndex == 255 || meta.panes.indices.contains(paneIndex)
        else { return }
        if followPanes, canSendCanvasInput, !isInputBarPresented, !meta.hasCustomLayout,
           meta.panes.indices.contains(paneIndex), meta.panes[paneIndex].role == "inspector",
           let current = activeViewport,
           windowMemory.resumeTarget(id: meta.windowID, available: windows.compactMap(windowKey)) == current.window {
            if paneIndex != activePaneIndex {
                returnPane = windowMemory.inspectorVisit(from: current, origin: origin, to: paneIndex,
                                                        in: meta.panes.indices.map { meta.paneKey($0) })
            }
        } else {
            returnPane = nil
        }
        invalidateInput()
        MoteHaptics.selection()
        if awaitingPaneRestore || activePaneIndex != paneIndex {
            performance.start(.pane, at: MediaTelemetry.now())
        }
        if awaitingPaneRestore {
            // Coalesce fast taps. Only the last selection will use the newly acknowledged stream.
            queuedPane = meta.paneKey(paneIndex)
        } else if activePaneIndex != paneIndex {
            restorePane(paneIndex, for: meta)
        }
    }

    /// A small region of a large window may have fewer encoded pixels than
    /// a dedicated capture. Let readers request the original Mac crop once.
    func requestPaneDetail() {
        guard allowLeavingInput() else { return }
        guard canNavigatePanes, canSendCanvasInput, let meta = layoutMeta,
              meta.activeMode == WindowMemory.entireWindow, meta.panes.indices.contains(activePaneIndex) else { return }
        invalidateInput()
        // Asking for sharper pixels in the same inspector is not navigation.
        if returnPane?.inspector.matches(meta.paneKey(activePaneIndex)) != true { returnPane = nil }
        performance.start(.pane, at: MediaTelemetry.now())
        requestMacPane(activePaneIndex, for: meta)
    }

    func beginLayoutEdit() {
        guard allowLeavingInput() else { return }
        guard canSendCanvasInput, actionMenu == nil, let meta = layoutMeta, !meta.popupView,
              meta.windowID == activeCarvedWindowID, meta.layoutID != 0 else { return }
        invalidateInput()
        returnPane = nil
        invalidateMenus()
        editingOrigin = activePaneIndex
        editorLayout = meta
        if meta.activeMode != 255 {
            restorePane(255, for: meta)
            editTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard let self, !Task.isCancelled, self.editorLayout?.layoutID == meta.layoutID,
                      !self.savingLayout, self.layoutMeta?.activeMode != 255 || self.isAwaitingFirstFrame else { return }
                self.cancelLayoutEdit()
                self.layoutWarning = L10n.t("未收到完整窗口画面，请重试。", "The full window didn’t arrive. Please try again.")
            }
        }
    }

    func cancelLayoutEdit() {
        guard let initial = editorLayout, let origin = editingOrigin, !savingLayout else { return }
        finishEditing()
        if initial.windowID == activeCarvedWindowID && initial.layoutID == layoutMeta?.layoutID {
            if awaitingPaneRestore {
                queuedPane = initial.paneKey(origin)
                waitForFrame()
            } else {
                if let current = layoutMeta, origin != activePaneIndex {
                    restorePane(origin, for: current)
                }
            }
        }
    }

    private func finishEditing() {
        editTimeout?.cancel()
        editTimeout = nil
        expectedLayout = nil
        editingOrigin = nil
        editorLayout = nil
        savingLayout = false
    }

    func saveLayout(edges: [Float] = [], splits: [Float] = [], preferred: Int = 0, reset: Bool = false) {
        guard let initial = editorLayout, !savingLayout, initial.windowID == activeCarvedWindowID,
              initial.layoutID == layoutMeta?.layoutID, layoutMeta?.activeMode == 255,
              !isAwaitingFirstFrame else { return }
        editTimeout?.cancel()
        savingLayout = true
        expectedLayout = (edges, splits, preferred, reset)
        sendSemantic(.paneLayoutEdit(windowId: initial.windowID, layoutId: initial.layoutID,
                                     rightEdges: edges, horizontalSplits: splits,
                                     preferredColumn: UInt32(preferred), reset: reset))
        // Only a new host layout closes a save. A failed write must not look like a success.
        editTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, !Task.isCancelled, self.savingLayout else { return }
            self.savingLayout = false
            self.layoutWarning = L10n.t("Mac 尚未确认布局，请检查连接后重试。", "Your Mac hasn't confirmed this layout. Check the connection and try again.")
        }
    }

    private func matchesRequestedLayout(_ panes: [FfiPaneRegion], custom: Bool, top: Float, preferred: UInt32) -> Bool {
        guard let request = expectedLayout, savingLayout else { return false }
        if request.reset { return !custom }
        let columns = panes.filter { $0.parentIndex == -1 }
        guard custom, top < 1, columns.count == request.edges.count,
              request.splits.count == columns.count, Int(preferred) == request.preferred else { return false }
        return columns.indices.allSatisfy { i in
            let rect = columns[i].boundsNorm
            let bottom = panes.first { $0.parentIndex == i && $0.role == "sub_bottom" }
            let split = bottom.map { ($0.boundsNorm.y - top) / (1 - top) } ?? 0
            return abs(rect.x + rect.width - request.edges[i]) < 0.0001 && abs(split - request.splits[i]) < 0.0001
        }
    }

    private func followPendingTap() {
        guard canSendCanvasInput, var tap = pendingTap, let meta = layoutMeta,
              !meta.popupView, tap.window == meta.windowID,
              tap.origin == nil || tap.origin?.window == activeWindowSummary.flatMap(windowKey),
              activePopup == nil, editorLayout == nil, !isInputBarPresented,
              let destination = tap.destination(in: meta.panes.map(\.role), enabled: followPanes,
                                                current: activePaneIndex,
                                                age: ProcessInfo.processInfo.systemUptime - tap.started),
              destination != activePaneIndex else { return }
        selectPane(destination, origin: tap.origin)
        if meta.panes[destination].role != "inspector" {
            // An inspector may open after the initial AX hit. Keep only that short-lived follow-up.
            tap.pane = destination
            tap.navigationHit = false
            pendingTap = tap
        }
    }

    /// Resizes the active Mac window without Space-switch lag:
    /// `251` = Fill Mac Screen (Maximize), `252` = Mobile Portrait Fit, `253` = Restore Original Size.
    public func setActiveWindowLayoutPreset(_ presetMode: UInt8) {
        guard canSendCanvasInput, layoutMeta?.popupView == false else { return }
        openWindow(activeWindowID, mode: presetMode)
    }

    public func switchAdjacentWindow(delta: Int) {
        guard let current = activeWindowSummary.flatMap(windowKey), opening == nil,
              !isInputBarPresented, editorLayout == nil, !isAwaitingFirstFrame,
              let next = windowMemory.adjacent(to: current, delta: delta, available: windows.compactMap(windowKey))
        else { return }
        openWindow(next.id, mode: nil, resume: true)
    }

    public func launchApp(bundleID: String) {
        guard !verifyingRoute, allowLeavingInput() else { return }
        guard !bundleID.isEmpty else { return }
        // A cached row may represent a closed or minimized document. Let
        // Launch Services choose the current window for an app-level intent.
        guard pendingLaunch != bundleID else { return }
        selectedTab = .apps
        windowMemory.resetSwipeOrder()
        impactLight.impactOccurred()
        clearCarvedContext()
        performance.cancel()
        performance.start(.open, at: MediaTelemetry.now())
        renderer?.setCaptureFloor(nil)
        canvas.beginWindow(UInt64.random(in: 1...UInt64.max))
        isAwaitingFirstFrame = activeCarvedWindowID != nil
        awaitWindow(nil, launching: bundleID)
        sendControl(.launchApp(bundleId: bundleID, requestId: canvas.request, supportsWholeWindow: true))
    }

    public func closeWindow(_ windowID: UInt32) {
        impactMedium.impactOccurred()
        sendControl(.closeWindow(windowId: windowID))
    }

    public func toggleCurtain() {
        guard case .connected = connectionState, !backgrounded, !verifyingRoute,
              let requested = curtain.request() else { return }
        impactLight.impactOccurred()
        sendControl(.toggleCurtain(enabled: requested))
        curtainTimeout?.cancel()
        curtainTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, self.curtain.pending == requested else { return }
            self.curtain.timeout()
            self.showToast(L10n.t("未收到幕布确认，请检查 Mac", "Curtain unconfirmed. Check your Mac."), icon: "eye.trianglebadge.exclamationmark")
        }
    }

    public func toggleAudio() {
        audioEnabled.toggle()
        MoteHaptics.soft()
        if audioEnabled {
            audioPlayer.start()
        } else {
            audioPlayer.stop()
        }
        sendControl(.toggleAudio(enabled: audioEnabled))
    }

    // MARK: - Explicit paste and directional automatic clipboard

    private func updateClipboardSubscription() {
        sendControl(.clipboardSubscription(enabled: clipboard.downloads && !backgrounded))
    }

    /// Called by iOS 16+ native `PasteButton` (ZERO system permission prompt!) to send text directly to Mac.
    public func pushClipboardTextToMac(_ text: String, alsoCommitToFocusedInput: Bool = false) {
        guard !text.isEmpty, let data = text.data(using: .utf8), data.count <= 2_000_000 else { return }
        let hash = Self.fnv1a64(data)
        lastClipboardHash = hash
        lastClipboardChangeCount = UIPasteboard.general.changeCount
        sendControl(.clipboardSync(mimeType: "text/plain", data: data, contentHash: hash))
        if alsoCommitToFocusedInput {
            commitText(text)
        }
        showToast(L10n.toastPushedToMacText)
    }

    /// Called by iOS 16+ native `PasteButton` (ZERO system permission prompt!) or foreground sync to send an image to Mac.
    public func pushClipboardImageToMac(_ image: UIImage) {
        guard let (mime, data) = Self.compressImageForClipboard(image) else { return }
        let hash = Self.fnv1a64(data)
        lastClipboardHash = hash
        lastClipboardChangeCount = UIPasteboard.general.changeCount
        sendControl(.clipboardSync(mimeType: mime, data: data, contentHash: hash))
        showToast(L10n.toastPushedToMacImage)
    }

    /// Only upload changes since opt-in on this connection
    /// and `UIPasteboard.general.changeCount` changed (avoiding aggressive 250ms polling!).
    public func syncPhoneClipboardIfChanged() {
        guard clipboard.uploads, !backgrounded, !verifyingRoute,
              case .connected = connectionState, !awaitingInputTarget, !focusInput.isSecure else { return }
        let pb = UIPasteboard.general
        let count = pb.changeCount
        let previous = lastClipboardChangeCount
        lastClipboardChangeCount = count
        guard let previous, count != previous else { return }

        if pb.hasStrings, let str = pb.string, !str.isEmpty, let data = str.data(using: .utf8), data.count <= 2_000_000 {
            let hash = Self.fnv1a64(data)
            guard hash != lastClipboardHash else { return }
            lastClipboardHash = hash
            sendControl(.clipboardSync(mimeType: "text/plain", data: data, contentHash: hash))
            showToast(L10n.toastPushedToMacText)
        } else if pb.hasImages, let img = pb.image, let (mime, data) = Self.compressImageForClipboard(img) {
            let hash = Self.fnv1a64(data)
            guard hash != lastClipboardHash else { return }
            lastClipboardHash = hash
            sendControl(.clipboardSync(mimeType: mime, data: data, contentHash: hash))
            showToast(L10n.toastPushedToMacImage)
        }
    }

    private func showToast(_ message: String, icon: String = "doc.on.clipboard.fill", extended: Bool = false,
                           windowUnshared: Bool = false) {
        self.windowUnshared = windowUnshared
        toastTask?.cancel()
        menuRefreshStream = nil
        toastIcon = icon
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            toastMessage = message
        }
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: !extended && self?.menuRefreshStream == nil ? 2_200_000_000 : 5_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                self?.toastMessage = nil
            }
        }
    }

    private static func compressImageForClipboard(_ image: UIImage) -> (String, Data)? {
        let maxDim: CGFloat = 1920
        let w = image.size.width * image.scale
        let h = image.size.height * image.scale
        let targetImage: UIImage
        if max(w, h) > maxDim {
            let ratio = maxDim / max(1, max(w, h))
            let newSize = CGSize(width: max(1, (w * ratio).rounded()), height: max(1, (h * ratio).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
            targetImage = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: newSize))
            }
        } else {
            targetImage = image
        }

        if let png = targetImage.pngData(), png.count <= 900_000 {
            return ("image/png", png)
        }
        if let jpg = targetImage.jpegData(compressionQuality: 0.82), jpg.count <= 3_500_000 {
            return ("image/jpeg", jpg)
        }
        if let jpgSmall = targetImage.jpegData(compressionQuality: 0.60), jpgSmall.count <= 3_500_000 {
            return ("image/jpeg", jpgSmall)
        }
        return nil
    }

    // MARK: - Touch, Scroll, IME, Menus & Option-A Popups

    public func sendPointer(phase: UInt8, xNorm: Float, yNorm: Float, magnetic: Bool = true) {
        guard canSendCanvasInput, actionMenu == nil, let meta = layoutMeta,
              let video = videoRegion.videoPoint(x: xNorm, y: yNorm) else { return }
        guard phase == 2 || allowLeavingInput() else { return }
        if phase == 0 || phase == 6 {
            impactLight.impactOccurred()
        }
        let isTap = phase == 0 || phase == 1
        if isTap {
            resetTap()
            inputTargetRevision &+= 1
            let now = MediaTelemetry.now()
            activity.input(at: now)
            recovery.input(at: now)
            media.tap(window: activeWindowID, id: inputTargetRevision)
            lastTapPoint = CGPoint(x: CGFloat(xNorm), y: CGFloat(yNorm))
            pendingTap = PaneFollow(window: activeWindowID, event: inputTargetRevision, pane: activePaneIndex,
                                    originalRoles: meta.panes.map(\.role), origin: activeViewport)
            let revision = inputTargetRevision
            inputTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.pendingTap?.event == revision else { return }
                if self.awaitingInputTarget { self.invalidateInput() }
                else { self.resetTap() }
            }
        } else if phase == 6 {
            invalidateInput()
        }
        sendSemantic(.pointerInput(
            windowId: activeWindowID,
            phase: phase,
            xNorm: video.x,
            yNorm: video.y,
            magneticAssist: magnetic,
            tapId: isTap ? inputTargetRevision : 0, streamId: meta.streamID
        ))
    }

    public func sendScroll(phase: UInt8, xNorm: Float, yNorm: Float, dx: Float, dy: Float) {
        guard canSendCanvasInput, actionMenu == nil, let meta = layoutMeta,
              let video = videoRegion.videoPoint(x: xNorm, y: yNorm) else { return }
        if phase == 0 {
            if awaitingInputTarget {
                if !composition.blocks(inputTargetRevision) { invalidateInput() }
            } else { resetTap() }
        }
        let now = MediaTelemetry.now()
        recovery.scroll(ended: phase == 3, at: now)
        activity.scroll(ended: phase == 3, at: now)
        sendSemantic(.scrollInput(
            windowId: activeWindowID,
            phase: phase,
            xNorm: video.x,
            yNorm: video.y,
            deltaX: dx,
            deltaY: dy, streamId: meta.streamID
        ))
    }

    public func commitText(_ text: String) {
        guard !text.isEmpty else { return }
        sendEdit(.text(text))
    }

    public func sendKeyCombo(keyCode: UInt32, modifiers: UInt32 = 0, haptic: Bool = true) {
        if haptic { impactLight.impactOccurred() }
        sendEdit(.key(keyCode, modifiers))
    }

    private func sendEdit(_ edit: PendingKeystrokes.Edit) {
        guard isInputBarPresented, canSendCanvasInput, actionMenu == nil, let meta = layoutMeta else { return }
        if awaitingInputTarget {
            if !keystrokes.append(edit) {
                actionNotice(L10n.t("等待确认的输入过多，暂存内容未发送。", "Too many pending edits. Buffered input was not sent."))
                invalidateInput()
            }
            return
        }
        let length: Int
        if case .text(let text) = edit { length = text.utf16.count } else { length = 0 }
        guard let id = reserveAction(.input(inputTargetRevision), for: meta, textUnits: length) else {
            invalidateInput()
            return
        }
        activity.input(at: MediaTelemetry.now())
        switch edit {
        case let .text(text):
            sendSemantic(.textCommit(text: text, windowId: meta.windowID, streamId: meta.streamID, tapId: focusedTapID, actionId: id), action: id)
        case let .key(code, modifiers):
            sendSemantic(.keyCombo(keyCode: code, modifiers: modifiers, isDown: true, isTap: true,
                                   windowId: meta.windowID, streamId: meta.streamID, tapId: focusedTapID, actionId: id), action: id)
        }
    }

    // Menu rows are scoped to a window, video stream, and Mac snapshot. Neither
    // SwiftUI dismissal nor a stale remote response should dispatch a keystroke.
    private func invalidateMenus() {
        menuTimeout?.cancel()
        menuTimeout = nil
        if actionMenu != nil { actionMenu = nil }
        if collapsedPopup != nil { collapsedPopup = nil }
        if pendingPopupAction != nil { pendingPopupAction = nil }
    }

    func openActionDrawer() {
        guard allowLeavingInput() else { return }
        guard canSendCanvasInput, activePopup == nil, let meta = layoutMeta, !meta.popupView else { return }
        invalidateInput()
        invalidateMenus()
        menuRefreshStream = nil
        impactMedium.impactOccurred()
        let id = ActionMenu.ID(window: meta.windowID, stream: meta.streamID,
                               revision: UInt64.random(in: 1...UInt64.max), kind: .application)
        actionMenu = ActionMenu(id: id, title: L10n.macMenus, phase: .loading)
        sendSemantic(.queryMenu(windowId: id.window, source: 0, xNorm: 0, yNorm: 0,
                                streamId: id.stream, requestId: id.revision))
        menuTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, self.actionMenu?.id == id,
                  self.actionMenu?.phase == .loading else { return }
            self.actionMenu = ActionMenu(id: id, title: L10n.macMenus, phase: .timedOut)
        }
    }

    func chooseCommand(_ node: UInt64, in snapshot: ActionMenu.ID) {
        guard let current = actionMenu, canSendCanvasInput, let meta = layoutMeta,
              current.allows(node, in: snapshot, window: meta.windowID, stream: meta.streamID) else { return }
        guard let id = reserveAction(snapshot.kind == .application ? .menu : .popup, for: meta) else {
            if snapshot.canCollapse { dismissMenu(snapshot) }
            return
        }
        invalidateMenus()
        if snapshot.canCollapse && id != 0 { pendingPopupAction = id }
        impactLight.impactOccurred()
        sendSemantic(.invokeMenuItem(windowId: snapshot.window, nodeId: node,
                                     streamId: snapshot.stream, menuId: snapshot.revision, actionId: id), action: id)
    }

    func dismissMenu(_ snapshot: ActionMenu.ID) {
        guard actionMenu?.id == snapshot else { return }
        if snapshot.canCollapse { collapsedPopup = snapshot }
        else { invalidateMenus() }
    }

    func reopenPopup(_ snapshot: ActionMenu.ID) {
        guard collapsedPopup == snapshot, actionMenu?.id == snapshot,
              canSendCanvasInput, snapshot.window == activeWindowID,
              snapshot.stream == layoutMeta?.streamID else { return }
        collapsedPopup = nil
    }

    func invokeRailItem(_ nodeID: UInt64) {
        guard allowLeavingInput() else { return }
        guard canSendCanvasInput, actionMenu == nil, let meta = layoutMeta, !meta.popupView,
              meta.railActions.contains(where: { $0.actionId == nodeID }),
              let id = reserveAction(.rail, for: meta) else { return }
        impactLight.impactOccurred()
        sendSemantic(.invokeMenuItem(windowId: meta.windowID, nodeId: nodeID,
                                     streamId: meta.streamID, menuId: 0, actionId: id), action: id)
    }

    public func querySpotlight(_ query: String) {
        spotlightQuery = query
        spotlightResults = []
        if !query.isEmpty { sendSemantic(.spotlightQuery(query: query, maxResults: 16)) }
    }

    // MARK: - Native Terminal (PTY) Commands

    public func startTerminal(cols: UInt32 = 58, rows: UInt32 = 30, cwd: String = "") {
        guard !verifyingRoute else { return }
        terminalBuffer = TerminalTranscript(cols: cols, rows: rows)
        terminalTranscript = ""
        terminalExitStatus = nil
        isTerminalRunning = true
        sendSemantic(.terminalCommand(kind: 0, data: Data(), cols: cols, rows: rows, cwd: cwd))
    }

    public func sendTerminalText(_ text: String) {
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        sendSemantic(.terminalCommand(kind: 1, data: data, cols: 0, rows: 0, cwd: ""))
    }

    public func sendTerminalBytes(_ bytes: [UInt8]) {
        impactLight.impactOccurred()
        sendSemantic(.terminalCommand(kind: 1, data: Data(bytes), cols: 0, rows: 0, cwd: ""))
    }

    public func resizeTerminal(cols: UInt32, rows: UInt32) {
        terminalBuffer.resize(cols: cols, rows: rows)
        sendSemantic(.terminalCommand(kind: 2, data: Data(), cols: cols, rows: rows, cwd: ""))
    }

    public func clearTerminalTranscript() {
        terminalBuffer.clear()
        terminalTranscript = ""
    }

    // MARK: - Native Files Commands

    public func listDirectory(_ path: String) {
        isLoadingFiles = true
        filesError = nil
        sendSemantic(.fileListRequest(path: path))
    }

    public func previewFile(_ path: String, maxBytes: UInt32 = 262_144) {
        impactLight.impactOccurred()
        sendSemantic(.filePreviewRequest(path: path, maxBytes: maxBytes))
    }

    // MARK: - Transport Helpers

    private let controlQueue = DispatchQueue(label: "mote.ios.control", qos: .userInitiated)
    private func sendControl(_ event: FfiControlEvent) {
        guard case .connected = connectionState, let client = ffiClient, let current = bridge else { return }
        if verifyingRoute {
            switch event {
            case .ping, .viewportConfig, .clipboardSubscription: break
            default: return
            }
        }
        let epoch = current.inputEpoch
        controlQueue.async {
            guard current.accepts(epoch) else { return }
            try? client.sendControlEvent(event: event)
        }
    }

    func explainEarlyTouch() {
        guard holdingPane || canSendCanvasInput, toastMessage == nil else { return }
        showToast(L10n.t("画面切换中，刚才的触碰未发送。请再点一次。", "View changing. Touch skipped. Tap again."), icon: "hand.tap")
    }

    private func actionNotice(_ message: String) {
        let now = MediaTelemetry.now()
        guard now >= lastActionNotice + 1_500_000 else { return }
        lastActionNotice = now
        showToast(message, icon: "exclamationmark.circle")
    }

    private func uncertainAction() {
        actionNotice(L10n.t("操作结果未确认，请先查看 Mac 画面。", "Result unconfirmed. Check the Mac before trying again."))
    }

    private func reserveAction(_ kind: ActionReceipts.Kind, for meta: FfiWindowLayoutMetaState, textUnits: Int = 0) -> UInt64? {
        let id = receipts.reserve(window: meta.windowID, stream: meta.streamID, kind: kind,
                                  supported: meta.supportsActionResults, now: MediaTelemetry.now(), textUnits: textUnits)
        if id == nil {
            actionNotice(L10n.t("等待确认的操作过多，本次未发送。", "Too many pending actions. This one was not sent."))
        }
        return id
    }

    private func finishAction(_ id: UInt64, window: UInt32, stream: UInt64, status: UInt32) {
        guard let kind = receipts.finish(id, window: window, stream: stream) else { return }
        if pendingPopupAction == id { pendingPopupAction = nil }
        guard window == activeCarvedWindowID, stream == layoutMeta?.streamID else {
            if case .input = kind, status != ActionReceipts.Status.dispatched.rawValue {
                actionNotice(L10n.t("切换前的输入未确认，请检查原窗口。", "Previous input unconfirmed. Check the original window."))
            }
            return
        }
        switch ActionReceipts.Status(rawValue: status) ?? .uncertain {
        case .dispatched: break
        case .targetLost:
            if case .input(let revision) = kind, inputTargetRevision == revision, !awaitingInputTarget { invalidateInput() }
            actionNotice(L10n.t("输入位置已改变，部分按键未发送。请重新点选。", "The input target changed. Some edits were not sent. Tap again."))
        case .failed:
            actionNotice(L10n.t("Mac 未能派发操作，请检查当前窗口。", "Mac couldn’t dispatch the action. Check the window."))
        case .stale:
            if kind == .menu {
                showToast(L10n.t("菜单已变更，命令未执行。", "Menu changed. Command skipped."), icon: "exclamationmark.circle")
                menuRefreshStream = stream
            } else {
                actionNotice(L10n.t("操作目标已改变，本次未执行。", "Target changed. Action skipped."))
            }
        case .uncertain:
            if case .input(let revision) = kind {
                if revision == inputTargetRevision && !awaitingInputTarget { invalidateInput() }
                actionNotice(L10n.t("可能只输入了部分内容，请检查原窗口后再继续。",
                                    "Some text may have been entered. Check the original window before continuing."))
            } else { uncertainAction() }
        }
    }

    private func sendSemantic(_ event: FfiSemanticEvent, action: UInt64? = nil) {
        if verifyingRoute {
            switch event {
            case .mediaStats, .playbackState, .fileListRequest, .filePreviewRequest, .spotlightQuery: break
            default: return
            }
        }
        guard case .connected = connectionState, let client = ffiClient, let current = bridge else {
            if action != nil { actionNotice(L10n.t("连接已断开，操作未发送。", "Disconnected. Action was not sent.")) }
            return
        }
        let epoch = current.inputEpoch
        semanticQueue.async { [weak self] in
            guard current.accepts(epoch) else { return }
            do { try client.sendSemanticEvent(event: event) }
            catch {
                guard let action else { return }
                Task { @MainActor in
                    guard let self, current.valid, self.bridge === current, let meta = self.layoutMeta else { return }
                    if self.pendingPopupAction == action { self.pendingPopupAction = nil }
                    if action == 0 || self.receipts.finish(action, window: meta.windowID, stream: meta.streamID) != nil {
                        self.actionNotice(L10n.t("连接异常，操作结果未确认。请先查看 Mac。", "Connection interrupted. Check the Mac before trying again."))
                    }
                }
            }
        }
    }

    // MARK: - Inbound Callbacks from Rust Core

    fileprivate func handleConnected(hostName: String) {
        curtainTimeout?.cancel()
        curtain = CurtainFeedback()
        performance.finish(.redial, route: connectionPathKind, at: MediaTelemetry.now())
        reconnectTask?.cancel()
        reconnectTask = nil
        canvas = CanvasContinuity()
        connectionState = .connected(hostName: hostName)
        lastClipboardChangeCount = clipboard.uploads ? UIPasteboard.general.changeCount : nil
        lastClipboardHash = 0
        isPairedConnectedShellVisible = true
        sendViewportConfig(size: UIScreen.main.bounds.size, preferredMode: 0)
        // Seamlessly resume active view & audio preference after a Wi-Fi <-> 5G or wake reconnect!
        if audioEnabled {
            audioPlayer.start()
            sendControl(.toggleAudio(enabled: true))
        }
        updateIdleTimer()
        if activeCarvedWindowID != nil {
            if !backgrounded { performance.start(.reconnect, at: MediaTelemetry.now()) }
            clearCarvedContext()
            awaitWindow(.reconnect)
            waitingForResumeSnapshot = true
            refreshStageSnapshot()
        } else if selectedTab == .files {
            listDirectory(currentDirPath)
        } else if selectedTab == .terminal && !isTerminalRunning {
            startTerminal(cols: 58, rows: 30)
        }
        resumeFeedback()
        startStatsAndClipboardLoop()
    }

    fileprivate func handleRelayInterruption() {
        guard case .connected = connectionState, !userRequestedDisconnect, !backgrounded else { return }
        // Rust has confirmed the selected relay went away. Let this session
        // prove itself first. A new relay registration alone cannot unlock it.
        suspendForMigration(relayInterruption: true)
        resumeFeedback(migrating: true)
    }

    fileprivate func handleDisconnected(reason: String, timedOut: Bool = false) {
        curtainTimeout?.cancel()
        curtain = CurtainFeedback()
        let immediate = timedOut || routeRecovery.shouldRedialImmediately(reason: reason)
        connectionWatch = ConnectionWatch()
        if !receipts.isEmpty {
            uncertainAction()
            receipts.clear()
        }
        if activeCarvedWindowID != nil && !backgrounded && !userRequestedDisconnect {
            performance.finish(route: connectionPathKind, at: MediaTelemetry.now(), failed: true)
            performance.start(.reconnect, at: MediaTelemetry.now())
        }
        bridge?.invalidate()
        clearNetworkReadings()
        audioPlayer.stop()
        decoder?.reset()
        renderer?.reset()
        clearCarvedContext()
        statsTask?.cancel()
        statsTask = nil
        guard !userRequestedDisconnect else { return }
        connectionState = .reconnecting(reason)
        scheduleAutoReconnect(forceFreshClient: false, immediate: immediate)
    }

    fileprivate func handleControlEvent(_ event: FfiControlEvent) {
        switch event {
        case let .sessionStatus(path, rtt, _, curtain, audio, warning, stream, latest, captured, encoded, written, skipped):
            let now = MediaTelemetry.now()
            if !backgrounded, stream != 0, stream == layoutMeta?.streamID, stream == canvas.stream {
                videoWatch.report(stream: stream, encoded: latest, at: now)
                if warning == "capture_stalled", videoWatch.sourceStopped(stream: stream, lastEncoded: latest, at: now) {
                    pauseForVideo()
                }
                let counts = VideoCounts(captured: captured, encoded: encoded, written: written, skipped: skipped)
                if videoCounts != counts { videoCounts = counts }
                let totals = media.totals
                stageProgress.update(captured: captured, encoded: encoded, written: written, received: totals.received,
                                     decoded: totals.decoded, displayed: totals.displayed, at: now)
            }
            connectionWatch.heardHost(at: now)
            if !backgrounded { readings.remote(.init(path, rtt), at: now) }
            var feedback = self.curtain
            let notice = feedback.report(enabled: curtain, warning: warning)
            if feedback != self.curtain { self.curtain = feedback }
            if feedback.pending == nil { curtainTimeout?.cancel() }
            switch notice {
            case .failed:
                showToast(L10n.t("未能遮住全部屏幕，幕布已关闭", "Could not cover every display. Curtain off."), icon: "exclamationmark.triangle")
            case .emergency:
                showToast(L10n.t("已从 Mac 解除幕布", "Curtain released on Mac"), icon: "eye")
            case nil: break
            }
            if self.audioEnabled != audio {
                self.audioEnabled = audio
                if audio { self.audioPlayer.start() } else { self.audioPlayer.stop() }
            }
        case let .pong(sentTsUs, hostUs):
            let now = MediaTelemetry.now()
            if !backgrounded, let rtt = media.pong(sentTsUs, host: hostUs, at: now) {
                connectionWatch.acknowledged(at: now)
                routeContinuity.acknowledged(sentTsUs)
                readings.acknowledged(rtt, at: now)
                routeRecovery.confirm(hostTime: hostUs, selected: connectionPathKind != 0)
                checkRouteRecovery(at: now)
            }
        case let .clipboardSync(mimeType, data, contentHash):
            guard clipboard.downloads, !backgrounded, !verifyingRoute,
                  !focusInput.isSecure, contentHash != lastClipboardHash else { return }
            lastClipboardHash = contentHash
            if mimeType.hasPrefix("text/"), let str = String(data: data, encoding: .utf8) {
                UIPasteboard.general.string = str
                lastClipboardChangeCount = UIPasteboard.general.changeCount
                showToast(L10n.toastSyncedFromMacText)
            } else if mimeType.hasPrefix("image/"), let img = UIImage(data: data) {
                UIPasteboard.general.image = img
                lastClipboardChangeCount = UIPasteboard.general.changeCount
                showToast(L10n.toastSyncedFromMacImage)
            }
        default:
            break
        }
    }

    fileprivate func handleSemanticEvent(_ event: FfiSemanticEvent) {
        switch event {
        case let .bitrateCommand(target, _, _):
            if targetKbps != target { targetKbps = target }
        case let .actionResult(window, stream, id, status):
            finishAction(id, window: window, stream: stream, status: status)
        case let .inputFrameMarker(window, id, injected, stream):
            if window == activeCarvedWindowID, let meta = layoutMeta,
               stream == meta.streamID || (stream == 0 && !meta.supportsActionResults) {
                if let ms = media.marker(window: window, id: id, injected: injected) {
                    performance.add(.tapReceipt, route: connectionPathKind, ms: ms)
                }
            }
        case let .stageSnapshot(windows, dockApps, activeWindowId):
            for w in windows where !w.thumbnailWebp.isEmpty {
                MoteAppIconCache.shared.store(bundleID: w.bundleId, pngData: w.thumbnailWebp)
            }
            for d in dockApps where !d.iconPng.isEmpty {
                MoteAppIconCache.shared.store(bundleID: d.bundleId, pngData: d.iconPng)
            }
            self.windows = windows
            self.dockApps = dockApps
            let keys = windows.compactMap(windowKey)
            if waitingForResumeSnapshot, opening == .reconnect, let id = activeCarvedWindowID {
                waitingForResumeSnapshot = false
                if windowMemory.resumeTarget(id: id, available: keys) != nil {
                    sendControl(.selectWindow(windowId: id, requestedMode: 0, requestId: canvas.request, supportsWholeWindow: true))
                } else {
                    windowUnavailable(keys.contains { $0.id == id } ? 3 : 1)
                }
            }
            if let host = currentHost { windowMemory.retainOpen(keys, on: host.endpointID) }
            // A stage snapshot can lag the live stream while Dock icons load. Only
            // windowLayoutMeta is authoritative for a change of the carved window.
            if activeCarvedWindowID == nil, activeWindowId != 0 {
                self.activeWindowID = activeWindowId
            } else if canSendCanvasInput, let viewport = activeViewport {
                windowMemory.confirm(viewport)
                refreshPreviousDocument()
            }
        case let .windowLayoutMeta(windowId, activeMode, frameWidth, frameHeight, scaleFactor, panes, railActions,
                                   layoutID, contentTop, hasCustomLayout, preferredColumn, streamID, requestID, popupView,
                                   supportsResults, unavailableReason, geometry):
            guard !waitingForResumeSnapshot else { return }
            let matchesBundle = pendingLaunch.map { bundle in
                selectedTab == .apps && windows.contains { $0.windowId == windowId && $0.bundleId == bundle }
            } ?? false
            if activeMode == 254 {
                guard canvas.acceptsRefusal(window: windowId, active: activeCarvedWindowID,
                                            stream: streamID, request: requestID, opening: opening != nil,
                                            launching: pendingLaunch != nil, matchesBundle: matchesBundle) else { return }
                windowUnavailable(unavailableReason)
                return
            }
            let launching = canvas.matchesLaunch(request: requestID, matchesBundle: matchesBundle)
            // An audio or geometry change can replace the video stream before
            // Mac receives selectPane. Preserve only that same window's intent.
            let interrupted = !launching && !popupView && windowId == activeCarvedWindowID
                && awaitingPaneRestore && canvas.pendingPane != Int(activeMode)
                && streamID > canvas.stream && requestID == canvas.request
            let followingWindow = !launching && opening == nil && windowId != activeCarvedWindowID
                && requestID == canvas.request && streamID > canvas.stream
            let previousIntent = interrupted ? canvas.pendingPane.flatMap { layoutMeta?.paneKey($0) } : nil
            guard launching || (pendingLaunch == nil && activeCarvedWindowID != nil),
                  opening == nil || activeCarvedWindowID == windowId,
                  activeMode == 255 || (activeMode == WindowMemory.entireWindow && (geometry != nil || popupView))
                      || panes.indices.contains(Int(activeMode)),
                  geometry == nil || (geometry?.revision == streamID && streamID != 0),
                  canvas.accept(stream: streamID, request: requestID, pane: Int(activeMode),
                                popup: popupView, launching: launching, allowReplacement: interrupted || followingWindow) else { return }
            if followingWindow { performance.cancel() }
            if verifyingRoute, let expected = migrationWindow, expected.id != windowId {
                windowUnavailable(3)
                return
            }
            if activeWindowID != windowId { clearCarvedContext() }
            if launching {
                activeCarvedWindowID = windowId
                pendingLaunch = nil
                windowTimeout?.cancel()
                updateIdleTimer()
            }
            let previous = layoutMeta
            if previous?.streamID != streamID {
                resetProgress(streamID)
                media.beginStream(streamID)
                recovery = FrameRecovery()
            }
            let meta = FfiWindowLayoutMetaState(
                windowID: windowId, activeMode: activeMode, frameWidth: frameWidth, frameHeight: frameHeight,
                scaleFactor: scaleFactor, panes: panes, railActions: railActions, layoutID: layoutID,
                contentTop: contentTop, hasCustomLayout: hasCustomLayout, preferredColumn: preferredColumn,
                streamID: streamID, popupView: popupView, supportsActionResults: supportsResults, geometry: geometry
            )
            let keys = panes.indices.map { meta.paneKey($0) }
            // Capture exclusions before invalidating any keyboard, editor or
            // popup. A dismissal must not revive a delayed navigation hint.
            let allowReflow = !isInputBarPresented && editorLayout == nil
                && actionMenu == nil && pendingPopupAction == nil && !popupView && previous?.popupView == false
                && !hasCustomLayout && previous?.hasCustomLayout == false && !backgrounded
            if let visit = returnPane,
               !allowReflow || !followPanes || opening != nil || interrupted
                || windowMemory.resumeTarget(id: windowId, available: windows.compactMap(windowKey)) != visit.origin.window
                || !visit.isValid(in: keys) {
                returnPane = nil
            }
            if let initial = editorLayout, initial.layoutID != layoutID || popupView {
                if !matchesRequestedLayout(panes, custom: hasCustomLayout, top: contentTop, preferred: preferredColumn) {
                    layoutWarning = L10n.t("窗口已改变，请重新调整分栏。", "The window changed. Please adjust the layout again.")
                }
                finishEditing()
            }
            // Mac can refresh labels, alter the layout or replace the video
            // while we are looking at one part of the whole-window stream.
            // Keep a local selection only when its identity is still unique.
            var selected = Int(activeMode)
            var continuedPane: Int?
            if let previous, !awaitingPaneRestore, !previous.popupView, !popupView,
               previous.windowID == windowId, previous.panes.indices.contains(activePaneIndex),
               previous.activeMode == WindowMemory.entireWindow, activeMode == WindowMemory.entireWindow {
                let old = previous.panes.indices.map { previous.paneKey($0) }
                if allowReflow, opening == nil, !isAwaitingFirstFrame,
                   previous.streamID == streamID, previous.geometry == geometry, old != keys,
                   let window = activeViewport?.window {
                    continuedPane = windowMemory.reflow(window, active: activePaneIndex, from: old, to: keys)
                } else {
                    let matches = keys.indices.filter { old[activePaneIndex].matches(keys[$0]) }
                    if matches.count == 1 { continuedPane = matches.first }
                }
                if let index = continuedPane, meta.region(for: index) != nil {
                    selected = index
                } else if returnPane == nil, let window = activeViewport?.window {
                    windowMemory.fitOverview(window, wholeAvailable: true)
                }
            }
            let changedView = previous?.streamID != streamID || activePaneIndex != selected
                || previous?.region(for: activePaneIndex) != meta.region(for: selected)
            if changedView || previous?.layoutID != layoutID {
                // Preserve only confirmed navigation evidence, never old editing authority.
                let follow = pendingTap
                invalidateInput()
                invalidateMenus()
                if allowReflow, previous?.streamID == streamID, var follow,
                   follow.navigationHit != nil, follow.pane == activePaneIndex, continuedPane == selected {
                    follow.pane = selected
                    pendingTap = follow
                }
            }
            activeWindowID = windowId
            activeCarvedWindowID = windowId
            layoutMeta = meta
            activePaneIndex = selected
            if changedView { requireViewPresentation() }
            awaitingPaneRestore = false
            let kind = opening
            opening = nil
            windowTimeout?.cancel()
            let shouldRebind = interrupted && queuedPane == nil && !reboundPane && editorLayout == nil
            let queued = queuedPane ?? (shouldRebind ? previousIntent : nil)
            queuedPane = nil
            if interrupted && queued == nil {
                performance.finish(route: connectionPathKind, at: MediaTelemetry.now(), failed: true)
                if editorLayout != nil { finishEditing() }
                actionNotice(L10n.t("窗口已改变，请重新选栏。", "The window changed. Select a pane again."))
            }
            if !popupView && editorLayout == nil {
                let window = activeWindowSummary.flatMap(windowKey)
                var target: Int?
                if let queued {
                    let matches = keys.indices.filter { queued.matches(keys[$0]) }
                    if queued == .entire { target = geometry == nil ? nil : WindowMemory.entireWindow }
                    else if queued == .whole { target = 255 }
                    else if matches.count == 1 { target = matches.first }
                    if target == nil {
                        performance.finish(route: connectionPathKind, at: MediaTelemetry.now(), failed: true)
                        actionNotice(L10n.t("所选分栏已改变，请重新选择。", "The selected pane changed. Please choose again."))
                    }
                } else if let window, previous == nil || kind != nil {
                    target = windowMemory.restore(window, panes: keys, opening: kind ?? .automatic,
                                                  custom: hasCustomLayout, wholeAvailable: geometry != nil)
                } else if let window, let previous, previous.popupView, previous.windowID == windowId,
                          previous.activeMode == WindowMemory.entireWindow, activeMode == WindowMemory.entireWindow {
                    // The host only knows the underlying physical stream. A
                    // dialog must not erase the last confirmed local camera.
                    target = windowMemory.restore(window, panes: keys, opening: .reconnect,
                                                  custom: hasCustomLayout, wholeAvailable: true)
                } else if let saved = returnPane, !panes.contains(where: { $0.role == "inspector" }) {
                    returnPane = nil
                    if let window, let previous, !isAwaitingFirstFrame,
                       panes.indices.contains(selected) || activeMode == WindowMemory.entireWindow {
                        let old = previous.panes.indices.map { previous.paneKey($0) }
                        target = windowMemory.closeInspector(saved, in: window, from: old, to: keys)
                    }
                }
                if let target, target != activePaneIndex {
                    restorePane(target, for: meta, rebound: shouldRebind)
                    return
                }
            }
            renderer?.setCaptureFloor(streamID)
            if canvas.ready { frameReady() } else { waitForFrame() }
        case let .focusInputState(isEditable, rect, role, _, isSecure, windowID, tapID, navigationHit,
                                  streamID, caretRect, refresh):
            guard canSendCanvasInput, actionMenu == nil, layoutMeta?.streamID == streamID else { return }
            let caret = caretRect.flatMap {
                videoRegion.paneRect(CGRect(x: CGFloat($0.x), y: CGFloat($0.y),
                                            width: CGFloat($0.width), height: CGFloat($0.height)))
            }
            if refresh {
                guard windowID == activeCarvedWindowID, isInputBarPresented, tapID != 0,
                      focusedTapID == tapID, !awaitingInputTarget else { return }
                if !isEditable { invalidateInput() }
                else if !focusInput.isSecure, let caret { focusInput.caretRectNorm = caret }
                return
            }
            guard var tap = pendingTap, tap.window == activeCarvedWindowID, tap.pane == activePaneIndex,
                  tap.navigationHit == nil, tap.event == inputTargetRevision,
                  tap.accepts(windowID: windowID, tapID: tapID, legacy: streamID == 0) else { return }
            focusInput = FfiFocusInputStateData(
                isEditable: isEditable,
                inputRectNorm: videoRegion.paneRect(CGRect(x: CGFloat(rect.x), y: CGFloat(rect.y),
                                                           width: CGFloat(rect.width), height: CGFloat(rect.height))) ?? .zero,
                role: role, isSecure: isSecure, caretRectNorm: isSecure ? nil : caret
            )
            isInputBarPresented = isEditable
            if isEditable {
                focusedTapID = tap.event
                let buffered = keystrokes.take()
                resetTap()
                for edit in buffered { sendEdit(edit) }
            } else {
                keystrokes = PendingKeystrokes()
                tap.navigationHit = navigationHit
                pendingTap = tap
                followPendingTap()
            }
        case let .menuTreeResponse(window, source, items, stream, request):
            guard let menu = actionMenu, window == activeCarvedWindowID, stream == layoutMeta?.streamID,
                  menu.acceptsResponse(window: window, stream: stream, request: request, source: source) else { return }
            menuTimeout?.cancel()
            menuTimeout = nil
            actionMenu = ActionMenu(id: menu.id, title: L10n.macMenus,
                                    items: ActionMenu.Item.read(items))
        case let .spotlightResults(query, entries):
            if !query.isEmpty && query == spotlightQuery { spotlightResults = entries }
        case let .nativePopupEvent(isOpen, kind, title, message, actions, window, stream, popup):
            guard !backgrounded, !verifyingRoute, window == activeCarvedWindowID, stream != 0, popup != 0,
                  stream == layoutMeta?.streamID else { return }
            if !isOpen {
                if actionMenu?.id.matchesPopup(window: window, stream: stream, popup: popup) == true {
                    invalidateMenus()
                }
                return
            }
            let items = actions.compactMap(ActionMenu.Item.init)
            guard !items.isEmpty, ["menu", "sheet", "dialog"].contains(kind) else { return }
            let id = ActionMenu.ID(window: window, stream: stream, revision: popup,
                                   kind: kind == "menu" ? .context : .dialog)
            guard id != actionMenu?.id else { return }
            // The host sends this revision only once. Do not lose the
            // remote modal while the local layout editor covers the canvas.
            if editorLayout != nil {
                finishEditing()
                actionNotice(L10n.t("Mac 弹窗中断了分栏调整，请稍后核对布局。",
                                    "A Mac dialog interrupted editing. Check your layout afterwards."))
            }
            invalidateInput()
            invalidateMenus()
            impactLight.impactOccurred()
            let heading = kind == "menu" ? L10n.t("快捷菜单", "Context Menu") : (title.isEmpty ? L10n.macAlert : title)
            actionMenu = ActionMenu(id: id, title: heading, message: message, items: items)
        case let .terminalOutput(data, exited, exitCode):
            let transcript = terminalBuffer.append(data, exited: exited)
            if transcript != terminalTranscript { terminalTranscript = transcript }
            if exited {
                self.isTerminalRunning = false
                self.terminalExitStatus = exitCode
            }
        case let .fileListResponse(path, parentPath, entries, error):
            self.isLoadingFiles = false
            self.currentDirPath = path
            self.parentDirPath = parentPath
            self.fileEntries = entries
            self.filesError = error.isEmpty ? nil : error
        case let .filePreviewResponse(path, mimeType, content, truncated, error):
            self.activeFilePreview = FilePreviewModel(
                path: path,
                mimeType: mimeType,
                content: content,
                truncated: truncated,
                error: error
            )
        default:
            break
        }
    }

    private func ping() {
        let token = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        routeContinuity.sent(token)
        media.probe(token)
        sendControl(.ping(sentTsUs: token))
    }

    private func clearNetworkReadings() {
        pathGeneration &+= 1
        routeRevision = 0
        routeContinuity = .init()
        transport = nil
        readings = NetworkReadings()
        connectionPathDetail = ""
        stageProgress = VideoStageProgress()
        waitingStage = nil
        videoCounts = nil
        activity = VideoActivity()
        videoHints = .init()
    }

    private func suspendForMigration(relayInterruption: Bool = false) {
        let now = MediaTelemetry.now()
        routeRecovery.begin(at: now, relayInterruption: relayInterruption)
        bridge?.invalidateActions()
        guard !verifyingRoute else { return }
        verifyingRoute = true
        if activeCarvedWindowID != nil {
            performance.start(.network, at: now)
            migrationWindow = activeWindowSummary.flatMap(windowKey)
        }
        if !receipts.isEmpty { receipts.clear(); uncertainAction() }
        invalidateInput()
        invalidateMenus()
        if editorLayout != nil { finishEditing() }
    }

    private func endMigration() {
        routeRecovery = .init()
        migrationWindow = nil
        if verifyingRoute { verifyingRoute = false }
    }

    private func checkRouteRecovery(at now: UInt64, fresh: UInt64? = nil) {
        guard verifyingRoute, !backgrounded else { return }
        let needsVideo = activeCarvedWindowID != nil
        let readyPath = connectionPathKind != 0 && pathChangeTask == nil
        switch routeRecovery.poll(at: now, canvas: needsVideo, selected: readyPath, fresh: fresh) {
        case .idle: break
        case .requestFrame: sendFeedback(forceIDR: true)
        case .reconnect:
            handleDisconnected(reason: L10n.t("网络切换超时", "Network change timed out"), timedOut: true)
        case .resume:
            if needsVideo {
                guard let expected = migrationWindow, activeWindowSummary.flatMap(windowKey) == expected,
                      layoutMeta?.windowID == expected.id, canvas.stream == layoutMeta?.streamID else {
                    windowUnavailable(3)
                    return
                }
            }
            endMigration()
        case .reopen:
            // An idle capture may never produce the requested IDR. Reacquire
            // this document once on the existing connection after a new snapshot.
            guard let expected = migrationWindow, activeWindowSummary.flatMap(windowKey) == expected,
                  windowMemory.resumeTarget(id: expected.id, available: windows.compactMap(windowKey)) == expected else {
                windowUnavailable(3)
                return
            }
            clearCarvedContext()
            awaitWindow(.reconnect)
            waitingForResumeSnapshot = true
            refreshStageSnapshot()
        }
    }

    private func resumeFeedback(migrating: Bool = false) {
        updateClipboardSubscription()
        clearNetworkReadings()
        if migrating { videoWatch.migrated(at: MediaTelemetry.now()) }
        media.reset()
        media.beginStream(canvas.stream)
        recovery = FrameRecovery()
        mediaReport = .init()
        sendPlaybackState(force: true)
        guard !backgrounded else { return }
        connectionWatch.begin(at: MediaTelemetry.now(), migrating: migrating)
        ping()
        sendFeedback(forceIDR: true)
    }

    private func sendPlaybackState(force: Bool = false) {
        let process = ProcessInfo.processInfo
        let limit: UInt32
        switch process.thermalState {
        case .critical: limit = 20
        case .serious: limit = 30
        default: limit = process.isLowPowerModeEnabled ? 30 : 60
        }
        guard force || limit != playbackLimit else { return }
        playbackLimit = limit
        sendSemantic(.playbackState(videoPaused: backgrounded, fpsLimit: limit))
    }

    private func sendFeedback(forceIDR: Bool = false) {
        let now = MediaTelemetry.now()
        let stage = stageProgress.waiting(at: now)
        if stage != waitingStage { waitingStage = stage }
        let report = media.drain(at: now)
        for ms in report.changes { performance.add(.visibleChange, route: connectionPathKind, ms: ms) }
        if let ms = recovery.timeout(at: now) { performance.add(.stall, route: connectionPathKind, ms: ms) }
        if mediaReport != report { mediaReport = report }
        if decodedFps != report.decodedFPS { decodedFps = report.decodedFPS }
        guard activeCarvedWindowID != nil else { return }
        let stream = layoutMeta?.streamID ?? canvas.stream
        let enabled = adaptiveVideo && !verifyingRoute && !isAwaitingFirstFrame && !backgrounded
            && stream != 0 && stream == videoWatch.stream && connectionPathKind != 0
        let path = systemNetwork?.status == .satisfied ? systemNetwork : nil
        let hints = activity.feedback(at: now, enabled: enabled, displayedFPS: report.displayedFPS,
                                      stage: stage, lag: videoWatch.lagMs(at: now),
                                      expensive: path?.expensive == true, constrained: path?.constrained == true)
        if videoHints != hints { videoHints = hints }
        sendSemantic(.mediaStats(
            decodedFps: report.decodedFPS,
            renderDelayMs: report.renderMs ?? 0,
            droppedFrames: report.dropped,
            requestIdr: recovery.needsRecovery(at: now, drops: report.dropped, forced: forceIDR || needsIDR,
                                               allowSharpen: hints.bottleneck == 0 && hints.videoLagMs < 500),
            estimatedRttMs: rttMs,
            activity: hints.activity.rawValue, bottleneck: hints.bottleneck, networkCost: hints.networkCost,
            videoLagMs: hints.videoLagMs, streamId: stream, routeRevision: routeRevision
        ))
        needsIDR = false
    }

    private func pauseForVideo() {
        videoStalled = true
        invalidateInput()
        invalidateMenus()
        needsIDR = true
    }

    private func startStatsAndClipboardLoop() {
        statsTask?.cancel()
        statsTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, !Task.isCancelled else { return }
                guard !self.backgrounded else { continue }
                tick += 1
                var samples = self.readings
                samples.expire(at: MediaTelemetry.now())
                if self.readings.phone != samples.phone || self.readings.host != samples.host
                    || self.readings.control != samples.control {
                    self.readings = samples
                    if samples.phone.kind == 0 { self.transport = nil }
                }
                if self.receipts.expire(now: MediaTelemetry.now()) {
                    if let id = self.pendingPopupAction, !self.receipts.contains(id) { self.pendingPopupAction = nil }
                    self.uncertainAction()
                }
                if self.activeCarvedWindowID != nil, !self.isAwaitingFirstFrame, self.opening == nil,
                   self.canvas.ready, self.canvas.stream == self.videoWatch.stream {
                    switch self.videoWatch.poll(at: MediaTelemetry.now(), rttMS: self.rttMs) {
                    case .idle: break
                    case .requestFrame:
                        self.pauseForVideo()
                    case .reconnect:
                        self.handleDisconnected(reason: L10n.t("画面未更新，正在重连", "Video stopped updating"), timedOut: true)
                        return
                    }
                }
                self.sendFeedback()
                if tick % 4 == 0 { self.sendPlaybackState() }
                if tick == 1 || tick % 6 == 0 || self.verifyingRoute, let client = self.ffiClient {
                    let generation = self.pathGeneration
                    let info = await Task.detached(priority: .utility) {
                        client.connectionPathInfo()
                    }.value
                    guard !Task.isCancelled else { return }
                    guard !self.backgrounded, generation == self.pathGeneration else { continue }
                    if self.pathChangeTask == nil {
                        let path = NetworkReadings.Path(info.pathKind, info.rttMs)
                        let wasUnknown = self.connectionPathKind == 0
                        switch self.routeContinuity.observe(
                            old: self.connectionPathKind, new: path.kind, previous: self.routeRevision,
                            revision: info.routeRevision, controlMS: self.readings.control,
                            recovering: self.verifyingRoute, at: MediaTelemetry.now()
                        ) {
                        case .keep: break
                        case .probe: self.ping()
                        case .suspend:
                            self.suspendForMigration()
                            self.resumeFeedback(migrating: true)
                        }
                        self.readings.local(path, at: MediaTelemetry.now())
                        self.routeRevision = info.routeRevision
                        self.connectionPathDetail = path.kind == 0 ? "" : info.detail
                        self.transport = TransportSnapshot(relayOnline: info.relayOnline, sent: info.sentPackets,
                                                           received: info.receivedPackets,
                                                           quality: path.kind == 0 ? nil : info.quality)
                        if wasUnknown, path.kind != 0, self.verifyingRoute { self.ping() }
                    }
                }
                if self.routeContinuity.timedOut(at: MediaTelemetry.now()) {
                    self.suspendForMigration()
                    self.resumeFeedback(migrating: true)
                }
                self.checkRouteRecovery(at: MediaTelemetry.now())
                guard case .connected = self.connectionState, !self.backgrounded else { continue }
                let canvas = self.selectedTab == .apps && self.activeCarvedWindowID != nil && self.opening == nil
                switch self.connectionWatch.poll(at: MediaTelemetry.now(), canvas: canvas,
                                                 route: self.connectionPathKind, rttMS: self.rttMs) {
                case .idle: break
                case .ping: self.ping()
                case .timeout(let quietMS):
                    if canvas { self.performance.add(.probeWait, route: self.connectionPathKind, ms: quietMS) }
                    self.handleDisconnected(reason: L10n.t("连接超时", "Connection timed out"), timedOut: canvas)
                    return
                }
            }
        }
    }

    private static func fnv1a64(_ data: Data) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for b in data {
            hash ^= UInt64(b)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }
}

public struct FfiWindowLayoutMetaState: Equatable {
    public let windowID: UInt32
    public let activeMode: UInt8 // 249 = entire window, 255 = content only
    public let frameWidth: UInt32
    public let frameHeight: UInt32
    public let scaleFactor: Float
    public let panes: [FfiPaneRegion]
    public let railActions: [FfiRailActionItem]
    public let layoutID: UInt64
    public let contentTop: Float
    public let hasCustomLayout: Bool
    public let preferredColumn: UInt32
    public let streamID: UInt64
    public let popupView: Bool
    public let supportsActionResults: Bool
    public let geometry: FfiWindowGeometry?

    var overviewIndex: Int { geometry == nil ? WindowMemory.contentOnly : WindowMemory.entireWindow }
}

public struct FfiFocusInputStateData: Equatable {
    public let isEditable: Bool
    public let inputRectNorm: CGRect
    public let role: String
    public let isSecure: Bool
    public var caretRectNorm: CGRect?

    public static let empty = FfiFocusInputStateData(isEditable: false, inputRectNorm: .zero, role: "", isSecure: false)
}

extension MoteClientSession {
    private func restorePane(_ target: Int, for initial: FfiWindowLayoutMetaState, rebound: Bool = false) {
        // No extra image, no Mac round trip. The same authorized, live
        // window is already present in the decoder, including its title bar.
        if initial.activeMode == WindowMemory.entireWindow, initial.region(for: target) != nil {
            invalidateMenus()
            if canSendCanvasInput { holdingPane = true }
            activePaneIndex = target
            requireViewPresentation()
            renderer?.setCaptureFloor(initial.streamID)
            waitForFrame()
            return
        }

        requestMacPane(target, for: initial, rebound: rebound)
    }

    private func requestMacPane(_ target: Int, for initial: FfiWindowLayoutMetaState, rebound: Bool = false) {
        reboundPane = rebound
        invalidateMenus()
        if canSendCanvasInput && !initial.popupView { holdingPane = true }

        // A manually selected default or the editor can be a real partial
        // stream. Acquire the complete window once before switching locally.
        var requested = target
        if !rebound, initial.geometry != nil, !initial.popupView,
           initial.activeMode != WindowMemory.entireWindow, initial.panes.indices.contains(target),
           VideoRegion(bounds: initial.paneKey(target).bounds) != nil {
            requested = WindowMemory.entireWindow
            queuedPane = initial.paneKey(target)
        }
        renderer?.setCaptureFloor(nil)
        recovery = FrameRecovery()
        awaitingPaneRestore = true
        activePaneIndex = target
        canvas.beginPane(requested)
        waitForFrame()
        sendSemantic(.selectPane(windowId: initial.windowID, paneIndex: UInt32(requested), streamId: initial.streamID))
    }

    private func windowKey(_ summary: FfiWindowSummary) -> WindowMemory.Window? {
        guard let host = currentHost else { return nil }
        return WindowMemory.Window(host: host.endpointID, id: summary.windowId, pid: summary.pid, bundle: summary.bundleId)
    }

    var activeViewport: WindowMemory.Viewport? {
        guard let meta = layoutMeta, meta.windowID == activeCarvedWindowID, editorLayout == nil, !meta.popupView,
              let window = activeWindowSummary.flatMap(windowKey) else { return nil }
        let index = awaitingPaneRestore ? Int(meta.activeMode) : activePaneIndex
        guard index == meta.overviewIndex || index == 255 || meta.panes.indices.contains(index) else { return nil }
        return WindowMemory.Viewport(window: window, pane: meta.paneKey(index))
    }

    var previousRegion: Int? {
        guard let meta = layoutMeta, let current = activeViewport, current.pane == .entire else { return nil }
        return windowMemory.previousRegion(current.window, panes: meta.panes.indices.map { meta.paneKey($0) })
    }

    func restoredCamera() -> WindowMemory.Camera {
        guard let viewport = activeViewport else { return .init() }
        return windowMemory.camera(for: viewport)
    }

    func rememberCamera(center: CGPoint, zoom: CGFloat) {
        guard !isInputBarPresented, let viewport = activeViewport else { return }
        windowMemory.saveCamera(.init(center: center, zoom: zoom), for: viewport)
    }

    var recentWindows: [FfiWindowSummary] {
        guard !windowMemory.recent.isEmpty else { return [] }
        let byID = Dictionary(windows.map { ($0.windowId, $0) }, uniquingKeysWith: { first, _ in first })
        return windowMemory.recent.compactMap { key in
            guard let summary = byID[key.id], windowKey(summary) == key else { return nil }
            return summary
        }
    }

    var orderedWindows: [FfiWindowSummary] {
        let recent = recentWindows
        let seen = Set(recent.map(\.windowId))
        return recent + windows.filter { !seen.contains($0.windowId) }
    }

    func toggleFavorite(_ bundle: String) {
        favorites?.toggle(bundle)
    }
}

private extension FfiWindowLayoutMetaState {
    func region(for index: Int) -> VideoRegion? {
        if index == Int(activeMode) { return .full }
        guard activeMode == WindowMemory.entireWindow, !popupView, streamID != 0,
              geometry?.revision == streamID, panes.indices.contains(index) else { return nil }
        return VideoRegion(bounds: paneKey(index).bounds)
    }

    func paneKey(_ index: Int) -> WindowMemory.Pane {
        if index == WindowMemory.entireWindow { return .entire }
        if index == 255 { return .whole }
        let pane = panes[index]
        let parent = Int(pane.parentIndex)
        let rect = pane.boundsNorm
        return .init(role: pane.role, parent: panes.indices.contains(parent) ? panes[parent].role : nil,
                     bounds: CGRect(x: CGFloat(rect.x), y: CGFloat(rect.y),
                                    width: CGFloat(rect.width), height: CGFloat(rect.height)),
                     custom: hasCustomLayout)
    }
}

private final class ClientBridgeCallback: ClientEventCallback, @unchecked Sendable {
    private weak var session: MoteClientSession?
    private let decoder: HardwareVideoDecoder?
    private let audioPlayer: OpusAudioPlayer
    private let media: MediaTelemetry
    private let lock = NSLock()
    private var active = true
    private var epoch: UInt64 = 0
    private var pendingInterruptions = 0
    var inputEpoch: UInt64 { lock.withLock { epoch } }
    func invalidateActions() { lock.withLock { epoch &+= 1 } }
    func accepts(_ expected: UInt64) -> Bool {
        lock.withLock { active && pendingInterruptions == 0 && epoch == expected }
    }
    var valid: Bool { lock.withLock { active } }
    func invalidate() { lock.withLock { active = false } }

    init(session: MoteClientSession, decoder: HardwareVideoDecoder?, audioPlayer: OpusAudioPlayer, media: MediaTelemetry) {
        self.media = media
        self.session = session
        self.decoder = decoder
        self.audioPlayer = audioPlayer
    }

    func onConnected(hostName: String, ackProto: Data) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.valid else { return }
            self.session?.handleConnected(hostName: hostName)
        }
    }
    func onRelayInterruption() {
        // Stop queue admission immediately, even if the main actor is busy.
        // The main actor installs the normal migration gate before new sends.
        lock.withLock { pendingInterruptions += 1 }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let current = self.lock.withLock {
                self.pendingInterruptions -= 1
                self.epoch &+= 1
                return self.active
            }
            if current { self.session?.handleRelayInterruption() }
        }
    }
    func onDisconnected(reason: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.valid else { return }
            self.session?.handleDisconnected(reason: reason)
        }
    }
    func onControlEvent(event: FfiControlEvent) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.valid else { return }
            self.session?.handleControlEvent(event)
        }
    }
    func onSemanticEvent(event: FfiSemanticEvent) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.valid else { return }
            self.session?.handleSemanticEvent(event)
        }
    }
    func onVideoFrame(frame: FfiVideoFrame) {
        // Zero MainActor hop on the 60/120fps hot video path.
        lock.lock()
        defer { lock.unlock() }
        guard active else { return }
        media.received(id: frame.frameId, capture: frame.captureTsUs)
        let codec: MobileVideoCodec = (frame.codec == 1) ? .h264 : .hevc
        decoder?.enqueue(
            annexBData: frame.payload,
            codec: codec,
            frameId: frame.frameId,
            captureTimestampUs: frame.captureTsUs,
            isKeyframe: frame.isKeyframe
        )
    }
    func onAudioFrame(frame: FfiAudioFrame) {
        // Zero MainActor hop on the 50fps 20ms Opus audio hot path.
        lock.lock()
        defer { lock.unlock() }
        guard active else { return }
        audioPlayer.enqueue(seq: frame.seq, opusPacket: frame.payload)
    }
}
#endif
