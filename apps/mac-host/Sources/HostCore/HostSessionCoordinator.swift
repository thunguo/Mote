import AppKit
import CaptureEngine
import CoreGraphics
import Foundation
import MoteFFIBindings
import Network
import OSLog
import SemanticEngine
import VirtualDisplay

public struct HostTelemetrySnapshot: Sendable {
    public var connectedDevice: String?
    public var connectedPeerID: String?
    public var sessionID: UInt64
    public var curtainFailed: Bool
    public var activeWindowTitle: String?
    public var activeLayoutMode: String
    public var network: HostNetwork
    public var targetBitrateKbps: UInt32
    public var curtainEnabled: Bool
    public var audioEnabled: Bool
    public var isStreaming: Bool

    public init(
        connectedDevice: String? = nil,
        connectedPeerID: String? = nil,
        sessionID: UInt64 = 0,
        curtainFailed: Bool = false,
        activeWindowTitle: String? = nil,
        activeLayoutMode: String = "Carved Pane",
        network: HostNetwork = .init(),
        targetBitrateKbps: UInt32 = 10_000,
        curtainEnabled: Bool = false,
        audioEnabled: Bool = false,
        isStreaming: Bool = false
    ) {
        self.connectedDevice = connectedDevice
        self.connectedPeerID = connectedPeerID
        self.sessionID = sessionID
        self.curtainFailed = curtainFailed
        self.activeWindowTitle = activeWindowTitle
        self.activeLayoutMode = activeLayoutMode
        self.network = network
        self.targetBitrateKbps = targetBitrateKbps
        self.curtainEnabled = curtainEnabled
        self.audioEnabled = audioEnabled
        self.isStreaming = isStreaming
    }
}

/// Complete Mac Host v1.0 runtime orchestrator wiring:
/// - `FfiMoteHost` (iroh 1.7 QUIC P2P + typed Control/Semantic events)
/// - `WindowDecomposer` (Universal Hybrid AX + 2ms Visual Vertical-Seam Column Carving)
/// - `ScreenCaptureManager` (`SCStreamConfiguration.sourceRect` zero-copy GPU column carving) + `LowLatencyVideoEncoder`
/// - `PopupInspector` (Option-A real-time native popup/menu/sheet detection & `AXPress` execution)
/// - `PtyTerminalService` (Real macOS `/bin/zsh -l` POSIX PTY shell)
/// - `FileSystemService` (Native Mac directory & text/image preview over QUIC)
/// - `SemanticInspector` + `InputInjector` (Magnetic tap, scroll, IME text, key combos, App Menus, Spotlight, Clipboard)
public final class HostSessionCoordinator: HostEventCallback, @unchecked Sendable {
    public static let concealedPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    private let lock = NSLock()
    private var ffiHost: FfiMoteHost?
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "app.mote.host.network", qos: .utility)
    private var pathUpdates = HostPathUpdates()
    private var systemNetwork: HostSystemNetwork?

    private let capture = ScreenCaptureManager()
    private let semantic = SemanticInspector()
    private let decomposer = WindowDecomposer()
    private let popupInspector = PopupInspector()
    private let input = InputInjector()
    private let keepalive = PowerKeepaliveManager(
        preventSleepEnabled: UserDefaults.standard.object(forKey: "mote.host.prevent_sleep") as? Bool ?? true
    )
    private var ptyService: PtyTerminalService?
    private var encoder: LowLatencyVideoEncoder?

    private var viewportLogicalWidth: UInt32 = 430
    private var viewportLogicalHeight: UInt32 = 932
    private var viewportScale: Float = 2.0
    private var targetFPS: UInt32 = 60

    // Active carved window & pane state
    private var activeWindowID: CGWindowID?
    private var activeWindowPID: pid_t?
    private var activeAppName: String = ""
    private var activeWindowTitle: String = ""
    private var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var activeWindowFrame: CGRect = .zero
    private var activeTopBarHeight: CGFloat = 38.0
    private var activeAppBundleID: String = ""
    private var activeDecomposeStrategy: String = ""
    private var activePanes: [DecomposedRegion] = []
    private var activeRailActions: [DecomposedRailAction] = []
    private var activePaneIndex: Int = 0 // 249 includes chrome, 255 is the editor content
    private var activeStreamBounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private var activeLayoutLabel: String = "Idle"
    private let paneStore = PaneLayoutStore()
    private var customLayout: SavedPaneLayout?
    private var scrollCalibration: ScrollCalibration?
    private var acceptedScrollCuts: [CGFloat] = []
    private var lastLayoutScroll: TimeInterval = -.infinity
    private var layoutID: UInt64 = 0
    private var interaction = InteractionContext()
    private var admission = CaptureAdmission()
    private var announced: (window: CGWindowID, request: UInt64, stream: UInt64)?
    private var followUntil: TimeInterval = 0
    private var latestSelection: UInt64 = 0
    private static let switchLog = Logger(subsystem: "Mote", category: "WindowSwitch")
    private var recentVisits = RecentWindowVisits()
    private var caretTask: Task<Void, Never>?
    private var popupCrop: CGRect?
    private var popupMisses = 0
    private var changingPopupCrop = false
    private enum GestureKind { case drag, scroll, hover }
    private var verifiedGesture: (kind: GestureKind, stream: UInt64, signature: String?, until: TimeInterval)?
    private var tapCheck: Task<Void, Never>?
    private var inputGeneration: UInt64 = 0
    // Advanced only by the ordered consumer after the prior connection's work drains.
    private var servingGeneration: UInt64 = 0
    private var mediaSessionID: UInt64 = 0
    private enum OrderedEvent {
        case input(FfiSemanticEvent)
        case window(FfiControlEvent, UInt64)
        case captureRate
        case sourceStalled(UInt64, UInt64)
        case captureLost(UInt64, WindowRefusal)
        case popupCrop(CGWindowID, UInt64, CGRect?, String?)
        case connected(replacing: Bool)
        case disconnected
        case automaticWindow(CGWindowID, UInt64, SemanticWindowInfo)
        case applyLayout(UInt64, @Sendable () async -> Void)
    }
    private let inputEvents = AsyncStream<(UInt64, OrderedEvent)>.makeStream()
    private var videoPaused = false
    private var clientFPSLimit: UInt32 = 0

    private var currentBitrateKbps: UInt32 = 0
    private var videoBudget = HostVideoBudget()
    private var framePacer = HostFramePacer<(CVPixelBuffer, UInt64)>()
    private let pacingQueue = DispatchQueue(label: "app.mote.host.pacing", qos: .userInitiated)
    // Protected by the session lock. No window identity or pixels leave this accounting.
    private var capturedFrames: UInt64 = 0
    private var encodedFrames: UInt64 = 0
    private var sourceProgress = SourceProgress()
    private var latestEncodedCaptureUs: UInt64 = 0
    private var lastTapTimestamp: TimeInterval = 0
    private var lastTapPoint: CGPoint = .zero
    private let curtainOwner = UUID()
    private var curtain = HostCurtainState()
    private var audioEnabled = false
    private var connectedDevice: String?
    private var connectedPeerID: String?

    private var monitorTask: Task<Void, Never>?
    private var layoutRecheckTask: Task<Void, Never>?
    private var isRecheckingLayout: Bool = false
    private var pendingLayoutCandidateSig: String?
    private var clipboard = ClipboardSubscription()
    private var lastInjectedClipboardHash: UInt64 = 0
    private var lastEditableFocus: Bool = false
    private var lastPopupSignature: String?
    private var isActivatingWindow: Bool = false

    private let onTelemetryChange: @Sendable (HostTelemetrySnapshot) -> Void
    private let onPairingComplete: @Sendable (String) -> Void

    public init(
        onTelemetryChange: @escaping @Sendable (HostTelemetrySnapshot) -> Void = { _ in },
        onPairingComplete: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.onTelemetryChange = onTelemetryChange
        self.onPairingComplete = onPairingComplete
        // A tap can suspend for AX hit testing. Never let its text, delete, or Return overtake it.
        let events = inputEvents.stream
        Task { [weak self] in
            for await (generation, event) in events {
                guard let self else { break }
                if case .disconnected = event {
                    // Finish restoring old windows before any new session resizes them.
                    await self.cleanupActiveSession()
                    self.emitTelemetry()
                    continue
                }
                guard self.withLock({ generation == self.inputGeneration }) else { continue }
                switch event {
                case let .connected(replacing):
                    if replacing { await self.cleanupActiveSession() }
                    guard self.withLock({ () -> Bool in
                        guard generation == self.inputGeneration else { return false }
                        self.servingGeneration = generation
                        return true
                    }) else { continue }
                    self.startBackgroundWatchers()
                    Task { [weak self] in await self?.pushStageSnapshot() }
                case .disconnected: break
                case let .sourceStalled(stream, count):
                    guard self.verifiedGeometry(stream),
                          let target = self.withLock({ self.canvasTarget }),
                          SemanticInspector.frontWindowMatches(pid: target.pid, id: target.window),
                          self.withLock({
                              guard self.canCheckSource(stream), self.encodedFrames == count else { return false }
                              self.sourceProgress.restarting(at: ProcessInfo.processInfo.systemUptime)
                              return true
                          }) else { continue }
                    Self.switchLog.notice("Window changed without video progress. Restarting verified capture.")
                    await self.startCarvedPaneCapture(paneIndex: WindowView.entire)
                case let .captureLost(stream, reason):
                    guard let window = self.withLock({ () -> CGWindowID? in
                        guard self.interaction.stream == stream, self.admission.refusal == reason else { return nil }
                        return self.activeWindowID
                    }) else { continue }
                    // A missing surface can be the first signal of a moved
                    // or closed window. Prefer the more specific diagnosis.
                    let target = self.withLock { self.canvasTarget }
                    let failure = reason == .unavailable ? target?.currentRefusal() ?? reason : reason
                    await self.reportUnavailable(window, reason: failure.rawValue)
                case let .automaticWindow(window, stream, target):
                    guard self.withLock({
                        guard self.activeWindowID == window, self.interaction.stream == stream,
                              self.lastPopupSignature == nil, self.popupCrop == nil, !self.changingPopupCrop,
                              self.admission.allows(stream), !self.videoPaused else { return false }
                        guard ProcessInfo.processInfo.systemUptime <= self.followUntil else { return false }
                        self.followUntil = 0
                        return true
                    }) else { continue }
                    guard SemanticInspector.frontWindowMatches(pid: target.pid, id: target.windowID) else { continue }
                    await self.activateWindowStream(windowID: target.windowID, requestedMode: 0, skipAutoResize: true)
                case let .applyLayout(stream, apply):
                    guard self.withLock({ self.interaction.stream == stream && self.admission.allows(stream) && !self.videoPaused
                        && self.popupCrop == nil && self.lastPopupSignature == nil }) else { continue }
                    await apply()
                case let .popupCrop(window, stream, rect, signature):
                    let pane = self.withLock { () -> Int? in
                        guard window == self.activeWindowID, stream == self.interaction.stream,
                              self.admission.allows(stream), !self.videoPaused, !self.isActivatingWindow, self.changingPopupCrop else { return nil }
                        self.popupCrop = rect
                        self.lastPopupSignature = signature
                        return self.activePaneIndex
                    }
                    if let pane { await self.startCarvedPaneCapture(paneIndex: pane) }
                case .captureRate:
                    let (fps, pane) = self.withLock { (self.captureFPS, self.activePaneIndex) }
                    if !(await self.capture.updateVideoRate(fps: fps)), fps > 2,
                       self.withLock({ self.activeWindowID != nil && !self.videoPaused }) {
                        await self.startCarvedPaneCapture(paneIndex: pane)
                    }
                case .input(let input): await self.handleSemanticEvent(input)
                case .window(let selection, let ticket): await self.handleControlEvent(selection, ticket: ticket)
                }
            }
        }
    }

    deinit {
        pathMonitor.cancel()
        inputEvents.continuation.finish()
    }

    public func start(config: FfiHostConfig) throws -> String {
        let host = try FfiMoteHost.start(config: config, callback: self)
        keepalive.startAppNapGuard()
        withLock {
            self.ffiHost = host
            self.ptyService = PtyTerminalService { [weak self] data, exited, exitCode in
                self?.sendSemantic(.terminalOutput(data: data, exited: exited, exitCode: exitCode))
            }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let network = HostSystemNetwork(path)
            let ticket = self.withLock {
                self.systemNetwork = network
                return self.pathUpdates.observed()
            }
            self.emitTelemetry()
            guard let ticket else { return }
            self.pathQueue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                guard let self, let host = self.withLock({
                    self.pathUpdates.current(ticket) ? self.ffiHost : nil
                }) else { return }
                host.networkChanged()
            }
        }
        pathMonitor.start(queue: pathQueue)
        emitTelemetry()
        return host.endpointId()
    }

    public func setPreventSleepWhileConnected(_ enabled: Bool) {
        keepalive.setPreventSleepEnabled(enabled)
    }

    public func createPairingTicketJSON(ttlSecs: UInt64 = 90) throws -> String {
        guard let host = withLock({ self.ffiHost }) else {
            throw NSError(domain: "HostSessionCoordinator", code: 1, userInfo: [NSLocalizedDescriptionKey: "Host not started"])
        }
        return try host.createPairingTicketJson(ttlSecs: ttlSecs)
    }

    public func listTrustedPeers() -> [FfiTrustedPeer] {
        guard let host = withLock({ self.ffiHost }) else { return [] }
        return (try? host.listTrustedPeers()) ?? []
    }

    public enum DeviceResult {
        case stale, failed, revoked
        case restarting(Task<Void, Never>)
    }

    /// Revocation ends only the matching connection in the transport.
    /// A temporary disconnect retains trust and is scoped to this session.
    public func performDeviceAction(_ action: HostDeviceAction, peer: FfiTrustedPeer) -> DeviceResult {
        guard peer.endpointId == action.peerID, listTrustedPeers().contains(peer),
              let host = withLock({
                  !self.pathUpdates.stopped && action.matches(connectedPeer: self.connectedPeerID,
                                                              session: self.mediaSessionID) ? self.ffiHost : nil
              }) else { return .stale }
        if action.revoke {
            return (try? host.revokePeer(peerId: action.peerID)) == true ? .revoked : .failed
        }
        guard let stopped = stopHost(peerID: action.peerID, session: action.sessionID) else { return .stale }
        return .restarting(stopped)
    }

    public func setCurtainEnabled(_ enabled: Bool) {
        guard let (generation, ticket) = withLock({ () -> (UInt64, UInt64)? in
            guard self.connectedPeerID != nil, !self.pathUpdates.stopped else { return nil }
            return (self.inputGeneration, self.curtain.request())
        }) else { return }
        Task { @MainActor [self] in
            guard self.withLock({ self.curtain.revision == ticket }) else { return }
            PrivacyCurtainController.shared.setEnabled(enabled, owner: self.curtainOwner) { [weak self] result, ids in
                guard let self, let revision = self.withLock({ () -> UInt64? in
                    guard self.inputGeneration == generation else { return nil }
                    // The local escape shortcut wins over queued remote taps.
                    if result == .emergency { return self.curtain.reset() }
                    guard self.curtain.confirm(ticket, ids: ids, failed: result == .failed) else { return nil }
                    return ticket
                }) else { return }
                self.emitTelemetry()
                Task { await self.sendSessionStatus(curtainRevision: revision, warning: result.rawValue) }
            }
        }
    }

    // Called under the session lock before any asynchronous media cleanup.
    private func resetCurtainLocked() {
        let ticket = curtain.reset()
        Task { @MainActor in
            guard self.withLock({ self.curtain.revision == ticket }) else { return }
            PrivacyCurtainController.shared.release(owner: self.curtainOwner)
        }
    }

    @discardableResult
    public func shutdown() -> Task<Void, Never> {
        stopHost() ?? Task {}
    }

    private func stopHost(peerID: String? = nil, session: UInt64? = nil) -> Task<Void, Never>? {
        guard withLock({
            guard !self.pathUpdates.stopped,
                  peerID == nil || self.connectedPeerID == peerID,
                  session == nil || self.mediaSessionID == session else { return false }
            self.pathUpdates.stop()
            self.framePacer.reset()
            self.inputGeneration &+= 1
            self.admission.begin(0)
            self.mediaSessionID = 0
            self.clipboard.set(false, session: 0)
            self.resetCurtainLocked()
            return true
        }) else { return nil }
        pathMonitor.cancel()
        keepalive.stopAll()
        return Task {
            await cleanupActiveSession()
            let host = self.withLock { () -> FfiMoteHost? in
                let h = self.ffiHost
                self.ffiHost = nil
                return h
            }
            host?.shutdown()
        }
    }

    // MARK: - HostEventCallback

    public func onClientPaired(peerId: String, deviceName: String) {
        onPairingComplete(deviceName)
    }

    public func onClientConnected(peerId: String, deviceName: String, sessionId: UInt64) {
        guard let (generation, replacing) = withLock({ () -> (UInt64, Bool)? in
            guard !self.pathUpdates.stopped else { return nil }
            let replacing = self.connectedPeerID != nil
            if replacing { self.resetCurtainLocked() }
            self.inputGeneration &+= 1
            self.interaction = InteractionContext()
            self.admission.begin(0)
            self.announced = nil
            self.followUntil = 0
            self.latestSelection = 0
            self.recentVisits = RecentWindowVisits()
            self.videoPaused = false
            self.clientFPSLimit = 0
            self.framePacer.reset()
            self.videoBudget = HostVideoBudget()
            self.currentBitrateKbps = 0
            self.mediaSessionID = sessionId
            self.clipboard.set(false, session: 0)
            self.lastInjectedClipboardHash = 0
            self.connectedPeerID = peerId
            self.connectedDevice = deviceName
            return (self.inputGeneration, replacing)
        }) else { return }
        keepalive.setClientConnected(true)
        emitTelemetry()
        inputEvents.continuation.yield((generation, .connected(replacing: replacing)))
    }

    public func onClientDisconnected(peerId: String, reason: String) {
        guard let generation = withLock({ () -> UInt64? in
            guard !self.pathUpdates.stopped, self.connectedPeerID == peerId else { return nil }
            self.inputGeneration &+= 1
            self.resetCurtainLocked()
            self.tapCheck?.cancel()
            self.interaction = InteractionContext()
            self.admission.begin(0)
            self.announced = nil
            self.followUntil = 0
            self.latestSelection = 0
            self.recentVisits = RecentWindowVisits()
            self.mediaSessionID = 0
            self.clipboard.set(false, session: 0)
            self.lastInjectedClipboardHash = 0
            self.framePacer.reset()
            self.videoBudget = HostVideoBudget()
            self.currentBitrateKbps = 0
            self.connectedPeerID = nil
            self.connectedDevice = nil
            return self.inputGeneration
        }) else { return }
        keepalive.setClientConnected(false)
        inputEvents.continuation.yield((generation, .disconnected))
    }

    // Read under the coordinator lock. Keep audio active while the phone sleeps.
    private var captureFPS: Int {
        if videoPaused { return 2 }
        return Int(clientFPSLimit == 0 ? targetFPS : min(targetFPS, clientFPSLimit))
    }

    public func onControlEvent(event: FfiControlEvent) {
        guard withLock({ !self.pathUpdates.stopped }) else { return }
        // Issue a ticket in callback order, never call back into Tokio here.
        if case let .toggleCurtain(enabled) = event {
            setCurtainEnabled(enabled)
            return
        }
        // A restore sent immediately after layout metadata must run after activation.
        switch event {
        case .clipboardSubscription(let enabled):
            // Apply in wire order. Do not create an unstructured task for toggles.
            withLock { self.clipboard.set(enabled, session: self.mediaSessionID) }
            return
        case .selectWindow(_, 250, _, _): break
        case .selectWindow, .toggleAudio, .launchApp, .closeWindow, .clipboardSync:
            let (generation, ticket) = withLock {
                switch event {
                case .selectWindow, .launchApp: self.latestSelection &+= 1
                default: break
                }
                return (self.inputGeneration, self.latestSelection)
            }
            inputEvents.continuation.yield((generation, .window(event, ticket)))
            return
        default: break
        }
        Task {
            await handleControlEvent(event)
        }
    }

    public func onSemanticEvent(event: FfiSemanticEvent) {
        guard withLock({ !self.pathUpdates.stopped }) else { return }
        switch event {
        case let .playbackState(paused, limit):
            // Keep order on the callback thread. Never call back into Tokio here.
            withLock {
                if self.videoPaused != paused { self.framePacer.reset() }
                self.videoPaused = paused
                self.clientFPSLimit = limit == 0 ? 0 : min(120, max(15, limit))
            }
            if paused { invalidateTransientActions() }
            inputEvents.continuation.yield((withLock { self.inputGeneration }, .captureRate))
        case .pointerInput, .scrollInput, .textCommit, .keyCombo, .selectPane, .paneLayoutEdit, .invokeMenuItem, .queryMenu:
            let generation = withLock { self.inputGeneration }
            inputEvents.continuation.yield((generation, .input(event)))
        default:
            Task { await handleSemanticEvent(event) }
        }
    }

    public func onBitrateUpdated(decision: FfiBitrateDecision) {
        withLock {
            let stream = self.interaction.stream
            guard self.inputGeneration == self.servingGeneration,
                  !self.videoPaused, self.admission.allows(stream), let encoder = self.encoder,
                  HostVideoBudget.accepts(session: self.mediaSessionID, stream: stream,
                                          reportSession: decision.sessionId, reportStream: decision.streamId)
            else { return }
            self.videoBudget.fpsLimit = decision.fpsLimit
            self.currentBitrateKbps = decision.targetBitrateKbps
            // Both calls enqueue work on the encoder's serial queue. Keep
            // keyframe requests and any immediately due frame in that order.
            encoder.updateBitrate(targetKbps: decision.targetBitrateKbps,
                                  maxKbps: decision.maxBitrateKbps, forceIDR: decision.forceIdr)
            if decision.forceIdr,
               let (buffer, timestamp) = self.framePacer.forceKeyframe(now: DispatchTime.now().uptimeNanoseconds / 1_000) {
                encoder.encode(pixelBuffer: buffer, captureTimestampUs: timestamp)
            }
        }
        // The periodic telemetry snapshot already updates the menu.
    }

    // MARK: - Control Event Handlers

    /// This affects only the video budget. It never admits a new action.
    private func noteVerifiedInput(stream: UInt64) {
        withLock {
            guard self.servingGeneration == self.inputGeneration,
                  !self.videoPaused, self.interaction.stream == stream,
                  self.admission.allows(stream) else { return }
            self.videoBudget.input(at: DispatchTime.now().uptimeNanoseconds / 1_000)
        }
    }

    private func handleControlEvent(_ event: FfiControlEvent, ticket: UInt64 = 0) async {
        switch event {
        case let .viewportConfig(logicalWidth, logicalHeight, scaleFactor, fps, _):
            withLock {
                self.viewportLogicalWidth = max(320, logicalWidth)
                self.viewportLogicalHeight = max(480, logicalHeight)
                self.viewportScale = max(1.0, min(3.0, scaleFactor))
                self.targetFPS = max(15, min(120, fps))
            }

        case let .selectWindow(windowId, requestedMode, requestID, wholeWindow):
            if windowId == 0 && requestedMode == 250 {
                // On-demand Stage snapshot refresh (e.g. pull-to-refresh on iOS Apps list)
                await pushStageSnapshot()
            } else if windowId == 0 && requestedMode == 254 {
                // Client switched to native Terminal/Files tab or Apps Home -> pause video stream to save power.
                await pauseVideoStream()
            } else {
                guard selectionIsCurrent(ticket) else { return }
                prepareSelection(requestID, wholeWindow: wholeWindow)
                await activateWindowStream(windowID: CGWindowID(windowId), requestedMode: requestedMode, selection: ticket)
            }

        case let .launchApp(bundleId, requestID, wholeWindow):
            guard selectionIsCurrent(ticket) else { return }
            prepareSelection(requestID, wholeWindow: wholeWindow)
            let deadline = ProcessInfo.processInfo.systemUptime + 9
            let pid = await semantic.requestApplication(bundleID: bundleId) { [weak self] in
                self?.selectionIsCurrent(ticket) == true
            }
            guard selectionIsCurrent(ticket) else { return }
            guard let pid else {
                await reportUnavailable(0, reason: WindowRefusal.launchFailed.rawValue)
                return
            }
            // The process can exist well before it owns a usable window. A
            // transient splash or a sibling behind the front window is not a target.
            var candidate: CGWindowID?
            var sawWindow = false
            repeat {
                guard selectionIsCurrent(ticket) else { return }
                let windows = await semantic.listWindows()
                let owned = windows.filter { $0.pid == pid && $0.bundleID == bundleId }
                sawWindow = sawWindow || !owned.isEmpty
                if let win = owned.first(where: \.isFocused) {
                    if candidate == win.windowID {
                        // Keep the ID and bundle association ordered before the
                        // layout, including failures before any frame exists.
                        await publishStage(windows)
                        guard selectionIsCurrent(ticket) else { return }
                        await activateWindowStream(windowID: win.windowID, requestedMode: 0,
                                                   selection: ticket, launchedPID: pid)
                        return
                    }
                    candidate = win.windowID
                } else { candidate = nil }
                try? await Task.sleep(for: .milliseconds(100))
            } while ProcessInfo.processInfo.systemUptime < deadline && !Task.isCancelled
            guard selectionIsCurrent(ticket) else { return }
            let reason: WindowRefusal = sawWindow ? .focus : .noWindow
            await reportUnavailable(0, reason: reason.rawValue)

        case let .closeWindow(windowId):
            let windows = await semantic.listWindows()
            if let target = windows.first(where: { $0.windowID == CGWindowID(windowId) }) {
                _ = await semantic.closeWindow(window: target)
                try? await Task.sleep(nanoseconds: 250_000_000)
                await pushStageSnapshot()
            }

        case .toggleCurtain:
            break // Processed synchronously in onControlEvent.

        case let .toggleAudio(enabled):
            let (changed, activePane, hasActiveVideo, host) = withLock { () -> (Bool, Int, Bool, FfiMoteHost?) in
                let diff = self.audioEnabled != enabled
                self.audioEnabled = enabled
                return (diff, self.activePaneIndex, self.activeWindowID != nil && self.encoder != nil, self.ffiHost)
            }
            host?.resetAudioEncoder()
            if changed {
                if hasActiveVideo {
                    // Restart live carved capture seamlessly with audio enabled/disabled
                    await startCarvedPaneCapture(paneIndex: activePane)
                } else if enabled {
                    await startAudioOnlyPipeline()
                } else {
                    await capture.stop()
                }
            }
            await sendSessionStatus()
            emitTelemetry()

        case let .clipboardSync(mimeType, data, contentHash):
            // Explicit paste is independent of the Mac-to-phone subscription.
            await MainActor.run {
                guard self.withLock({ self.servingGeneration == self.inputGeneration && self.mediaSessionID != 0 }) else { return }
                let pb = NSPasteboard.general
                if mimeType == "text/plain", data.count <= 2_000_000, let str = String(data: data, encoding: .utf8) {
                    pb.clearContents()
                    pb.setString(str, forType: .string)
                } else if mimeType.hasPrefix("image/"), data.count <= 3_500_000, let img = NSImage(data: data) {
                    pb.clearContents()
                    pb.writeObjects([img])
                } else { return }
                self.withLock {
                    self.lastInjectedClipboardHash = contentHash
                    self.clipboard.injected(pb.changeCount)
                }
            }

        case let .ping(sentTsUs):
            let nowUs = UInt64(Date().timeIntervalSince1970 * 1_000_000)
            sendControl(.pong(sentTsUs: sentTsUs, recvTsUs: nowUs))

        case .requestUnlock, .sessionStatus, .pong, .clipboardSubscription:
            break
        }
    }

    // MARK: - Semantic, Carving, Popup, PTY & Files Handlers

    // MARK: - Per-crop input and action ownership

    private func prepareSelection(_ request: UInt64, wholeWindow: Bool) {
        withLock {
            self.admission.begin(0)
            self.framePacer.reset()
            self.sourceProgress = SourceProgress()
            self.interaction.selectWindow(requestID: request, supportsWholeWindow: wholeWindow)
            self.announced = nil
            self.followUntil = 0
        }
    }

    /// Called by both the media callback and the ordered input path. Revoke
    /// synchronously, then let the ordered consumer stop the encoder and report.
    private func revokeCapture(_ stream: UInt64, reason: WindowRefusal) {
        let generation: UInt64? = withLock {
            guard self.interaction.stream == stream, self.servingGeneration == self.inputGeneration,
                  self.admission.reject(stream, reason) else { return nil }
            self.framePacer.reset()
            self.tapCheck?.cancel()
            self.caretTask?.cancel()
            self.layoutRecheckTask?.cancel()
            self.verifiedGesture = nil
            return self.servingGeneration
        }
        if let generation { inputEvents.continuation.yield((generation, .captureLost(stream, reason))) }
    }

    // Read only under lock.
    private var canvasTarget: CanvasTarget? {
        guard let window = activeWindowID, let pid = activeWindowPID else { return nil }
        return CanvasTarget(window: window, pid: pid, frame: activeWindowFrame, dialog: popupCrop)
    }

    private func verifiedGeometry(_ stream: UInt64, at point: CGPoint? = nil) -> Bool {
        let (epoch, target, shields) = withLock { (self.interaction.stream, self.canvasTarget, self.curtain.ids) }
        guard let target, epoch != 0, stream == 0 || stream == epoch else { return false }
        if let reason = target.currentRefusal() {
            revokeCapture(epoch, reason: reason)
            return false
        }
        if let point, !target.permitsPointer(point, curtainIDs: shields) { return false }
        return withLock { self.interaction.stream == epoch && self.admission.allows(epoch) }
    }

    // Protected by the session lock. Capture recovery and control traffic
    // must keep running while stale canvas inputs are rejected.
    private var sourceHeld: Bool {
        sourceProgress.blocks(stream: interaction.stream, encoded: encodedFrames)
    }

    private func acceptsInput(_ window: UInt32, _ stream: UInt64, allowPopup: Bool = false,
                              selectingPane: Bool = false) -> Bool {
        withLock {
            self.servingGeneration == self.inputGeneration && self.connectedPeerID != nil
                && self.admission.allows(self.interaction.stream, selectingPane: selectingPane)
                && !self.videoPaused && !self.isActivatingWindow
                && !self.changingPopupCrop && !self.sourceHeld
                && (allowPopup || (self.interaction.popup == 0 && self.popupMisses == 0
                    && (self.popupCrop == nil || self.lastPopupSignature != nil)))
                && self.interaction.accepts(stream, window: window, active: self.activeWindowID)
        }
    }

    private func invalidateTransientActions(preservingCrop: Bool = false) {
        let keepDialog = withLock {
            self.tapCheck?.cancel()
            self.caretTask?.cancel()
            self.verifiedGesture = nil
            self.lastTapTimestamp = 0
            self.interaction.tap = 0
            self.interaction.menu = 0
            self.interaction.popup = 0
            self.changingPopupCrop = false
            if preservingCrop && self.popupCrop != nil && self.lastPopupSignature != nil { return true }
            self.lastPopupSignature = nil
            self.popupMisses = 0
            return false
        }
        semantic.invalidateMenu()
        semantic.discardTappedTarget()
        if !keepDialog { popupInspector.invalidate() }
    }

    private static func ffiRect(_ box: CGRect) -> FfiRectF {
        FfiRectF(x: Float(box.minX), y: Float(box.minY), width: Float(box.width), height: Float(box.height))
    }

    /// Check the front document or the exact modal, even when it has its own CG window.
    /// Continuous gestures reuse a short-lived check between AX polls. A tap, key,
    /// new gesture or changed crop always requires fresh validation.
    private func validateCanvasTarget(window: UInt32, stream: UInt64, gesture: GestureKind? = nil,
                                      starts: Bool = false) async -> Bool {
        guard acceptsInput(window, stream) else { return false }
        let (pid, active, epoch, signature, previous) = withLock {
            (self.activeWindowPID, self.activeWindowID, self.interaction.stream,
             self.lastPopupSignature, self.verifiedGesture)
        }
        guard let pid, let active else { return false }
        if let gesture, !starts, let previous, previous.kind == gesture, previous.stream == epoch,
           previous.signature == signature, previous.until > ProcessInfo.processInfo.systemUptime {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                withLock { self.verifiedGesture = nil }
                return false
            }
            return true
        }
        withLock { self.verifiedGesture = nil }
        if let signature {
            guard await popupInspector.validatePopup(pid: pid, windowID: active, signature: signature) else { return false }
        } else {
            guard SemanticInspector.frontWindowMatches(pid: pid, id: active) else { return false }
        }
        guard !Task.isCancelled, acceptsInput(window, stream) else { return false }
        return withLock {
            guard self.interaction.stream == epoch, self.lastPopupSignature == signature else { return false }
            self.verifiedGesture = gesture.map { ($0, epoch, signature, ProcessInfo.processInfo.systemUptime + 0.12) }
            return true
        }
    }

    private func validateInput(window: UInt32, stream: UInt64, tap: UInt64, refresh: Bool = false,
                               commit: SemanticInspector.TextTarget? = nil) async -> Bool {
        guard acceptsInput(window, stream), verifiedGeometry(stream) else { return false }
        let (pid, active, frame, scope, dialog) = withLock {
            (self.activeWindowPID, self.activeWindowID, self.activeStreamBounds, self.interaction, self.popupCrop != nil)
        }
        guard let pid, let active, scope.acceptsTap(tap) else { return false }
        let result = await semantic.checkInputTarget(pid: pid, windowID: dialog ? 0 : active,
                                                    tapID: tap, stream: frame, includeCaret: refresh, commit: commit)
        if dialog && result.valid && !refresh {
            guard await validateCanvasTarget(window: window, stream: stream) else { return false }
        }
        guard !Task.isCancelled, acceptsInput(window, stream),
              withLock({ self.interaction.stream == scope.stream && self.interaction.acceptsTap(tap) }) else { return false }
        if tap != 0 && (!result.valid || (refresh && result.caret != nil)) {
            if !result.valid { withLock { self.interaction.tap = 0 } }
            sendSemantic(.focusInputState(
                isEditable: result.valid, inputRectNorm: Self.ffiRect(.zero), role: "", hasSelection: false,
                isSecure: false, windowId: active, tapId: tap, navigationHit: false,
                streamId: scope.stream, caretRectNorm: result.caret.map(Self.ffiRect), refresh: true
            ))
        }
        return result.valid && verifiedGeometry(stream)
    }

    private func scheduleCaretUpdate(window: UInt32, stream: UInt64, tap: UInt64) {
        guard tap != 0 else { return }
        withLock {
            self.caretTask?.cancel()
            self.caretTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 55_000_000)
                guard let self, !Task.isCancelled else { return }
                _ = await self.validateInput(window: window, stream: stream, tap: tap, refresh: true)
            }
        }
    }

    // Called only from the ordered Swift task, never within a Tokio callback.
    private func performAction(_ id: UInt64, window: UInt32, stream: UInt64,
                               operation: () async -> CommandDispatch) async {
        let claimed = withLock { self.interaction.claim(id, stream: stream) }
        let status = claimed ? await operation() : CommandDispatch.uncertain
        guard id != 0, withLock({ self.servingGeneration == self.inputGeneration }) else { return }
        sendSemantic(.actionResult(windowId: window, streamId: stream, actionId: id, status: status.rawValue))
    }

    private func invokeAction(window: UInt32, stream: UInt64, menu: UInt64, node: UInt64) async -> CommandDispatch {
        let outcome: CommandDispatch
        guard acceptsInput(window, stream, allowPopup: true), verifiedGeometry(stream) else { return .stale }
        let (scope, pid, signature) = withLock { (self.interaction, self.activeWindowPID, self.lastPopupSignature) }
        guard let pid else { return .stale }
        if node == 0 || PopupInspector.isPopupAction(node) {
            guard scope.acceptsMenu(menu, popupAction: true), let signature else { return .stale }
            if node == 0 {
                guard await popupInspector.validatePopup(pid: pid, windowID: window, signature: signature),
                      acceptsInput(window, stream, allowPopup: true),
                      withLock({ self.lastPopupSignature == signature && self.interaction.popup == menu }) else { return .stale }
                outcome = input.sendKeyCombo(keyCode: 53, modifiers: 0, isDown: true, isTap: true) ? .dispatched : .failed
            } else {
                outcome = await popupInspector.invokeAction(nodeID: node, windowID: window) { [weak self] in
                    guard let self else { return false }
                    return self.acceptsInput(window, stream, allowPopup: true) && self.verifiedGeometry(scope.stream)
                }
            }
            // Force a fresh snapshot if the press failed or revealed a submenu.
            if withLock({ self.interaction.stream == scope.stream && self.lastPopupSignature == signature }) {
                invalidateTransientActions()
            }
        } else if SemanticInspector.isMenuAction(node) {
            guard scope.acceptsMenu(menu, popupAction: false), acceptsInput(window, stream) else { return .stale }
            withLock { self.interaction.menu = 0 }
            outcome = await semantic.invokeMenuItem(nodeID: node, windowID: window) { [weak self] in
                guard let self else { return false }
                return self.acceptsInput(window, stream) && self.verifiedGeometry(scope.stream)
            }
        } else {
            guard menu == 0, node >= 200_000, acceptsInput(window, stream),
                  withLock({ self.popupCrop == nil && self.activeRailActions.contains(where: { $0.actionID == node }) }),
                  SemanticInspector.frontWindowMatches(pid: pid, id: window) else { return .stale }
            let result = decomposer.invokeRailAction(actionID: node)
            if result.status == .actionUnsupported, let point = result.fallbackPoint {
                guard acceptsInput(window, stream), verifiedGeometry(stream, at: point),
                      SemanticInspector.frontWindowMatches(pid: pid, id: window) else { return .stale }
                outcome = input.click(at: point, rightButton: false, clickCount: 1) ? .dispatched : .failed
            } else {
                outcome = CommandDispatch.classify(result.status)
            }
        }
        if outcome == .dispatched { allowFollowingAction() }
        scheduleInteractiveLayoutRecheck()
        return outcome
    }

    private func updatePopup(window: UInt32, pid: pid_t) async {
        let (stream, generation) = withLock { (self.interaction.stream, self.inputGeneration) }
        guard stream != 0, acceptsInput(window, stream, allowPopup: true) else { return }
        let snapshot = await popupInspector.inspectActivePopup(pid: pid, windowID: window)
        guard !Task.isCancelled, acceptsInput(window, stream, allowPopup: true), verifiedGeometry(stream) else { return }
        var newCrop: CGRect?
        var recrop = false
        var popupID: UInt64 = 0
        let changed = withLock { () -> Bool in
            guard self.interaction.stream == stream, self.inputGeneration == generation else { return false }
            if snapshot == nil && self.popupCrop != nil {
                self.popupMisses += 1
                if self.popupMisses < 2 { return false }
            } else {
                self.popupMisses = 0
            }
            if let snapshot, snapshot.requiresFullView {
                if let box = snapshot.frame, box.width > 32, box.height > 20, !box.isInfinite {
                    newCrop = box
                } else {
                    newCrop = self.activeWindowFrame
                }
            }
            // Different dialogs can occupy precisely the same rectangle. They
            // still need different stream IDs so delayed input cannot cross over.
            recrop = newCrop != self.popupCrop || (newCrop != nil && self.lastPopupSignature != snapshot?.signature)
            if recrop {
                self.changingPopupCrop = true
                return true
            }
            guard self.lastPopupSignature != snapshot?.signature else { return false }
            self.lastPopupSignature = snapshot?.signature
            if snapshot?.requiresFullView == true { return false }
            self.interaction.menu = 0
            self.verifiedGesture = nil
            if snapshot != nil {
                self.scrollCalibration?.reset()
                self.tapCheck?.cancel()
                self.caretTask?.cancel()
                self.interaction.tap = 0
                self.interaction.popup = UInt64.random(in: 1...UInt64.max)
            }
            popupID = self.interaction.popup
            if snapshot == nil { self.interaction.popup = 0 }
            return true
        }
        guard changed else { return }
        semantic.invalidateMenu()
        if recrop {
            let signature = newCrop == nil ? nil : snapshot?.signature
            inputEvents.continuation.yield((generation, .popupCrop(window, stream, newCrop, signature)))
            return
        }
        guard popupID != 0 else { return }
        let actions = snapshot?.actions.map {
            FfiPopupActionItem(nodeId: $0.nodeID, title: $0.title, shortcut: $0.shortcut,
                               enabled: $0.enabled, isDefault: $0.isDefault, isDestructive: $0.isDestructive,
                               checked: $0.checked, children: $0.children.map(Self.convertMenuNode))
        } ?? []
        sendSemantic(.nativePopupEvent(isOpen: snapshot != nil, kind: snapshot?.kind ?? "",
                                       title: snapshot?.title ?? "", message: snapshot?.message ?? "",
                                       actions: actions, windowId: window, streamId: stream, popupId: popupID))
    }

    private func handleSemanticEvent(_ event: FfiSemanticEvent) async {
        switch event {
        case let .paneLayoutEdit(windowID, id, edges, splits, preferred, reset):
            let edit = SavedPaneLayout(rightEdges: edges, splits: splits, preferred: Int(preferred))
            guard reset || edit.isValid else { return }
            await applyLayoutEdit(reset ? nil : edit, windowID: windowID, id: id)

        case let .selectPane(windowID, paneIndex, stream):
            guard paneIndex == 254 || (acceptsInput(windowID, stream, selectingPane: true)
                && withLock({ self.popupCrop == nil })) else { return }
            guard withLock({ windowID == self.activeWindowID || (windowID == 0 && paneIndex == 254) }) else { return }
            if paneIndex == 254 {
                await pauseVideoStream()
            } else {
                await switchActivePane(to: Int(paneIndex))
            }

        case let .pointerInput(windowID, phase, xNorm, yNorm, magneticAssist, tapID, stream):
            guard xNorm.isFinite, yNorm.isFinite, acceptsInput(windowID, stream) else { return }
            let gesture: GestureKind? = switch phase {
            case 2: .hover
            case 3...5: .drag
            default: nil
            }
            let (bounds, id) = withLock { (self.activeStreamBounds, self.layoutID) }
            guard bounds.width > 1, bounds.height > 1,
                  withLock({ self.activeWindowID == windowID && !self.isActivatingWindow }) else { return }
            if phase == 0 || phase == 1 || phase == 3 || phase == 6 {
                withLock {
                    self.tapCheck?.cancel()
                    self.caretTask?.cancel()
                    self.interaction.tap = 0
                }
                semantic.discardTappedTarget()
            }
            guard let rawPt = WindowView.point(x: xNorm, y: yNorm, in: bounds) else { return }
            let pt: CGPoint
            if magneticAssist && (phase == 0 || phase == 1) {
                pt = await semantic.magneticSnapPoint(screenPoint: rawPt, maxRadiusPt: 10.0)
            } else {
                pt = rawPt
            }

            guard bounds.contains(pt),
                  await validateCanvasTarget(window: windowID, stream: stream, gesture: gesture, starts: phase == 3),
                  verifiedGeometry(stream, at: pt),
                  withLock({ self.activeWindowID == windowID && self.layoutID == id
                && self.activeStreamBounds == bounds && !self.isActivatingWindow }) else { return }
            switch phase {
            case 0, 1:
                let now = Date().timeIntervalSince1970
                let isDouble = phase == 1 || withLock { () -> Bool in
                    let quick = (now - self.lastTapTimestamp) <= 0.28
                        && hypot(pt.x - self.lastTapPoint.x, pt.y - self.lastTapPoint.y) <= 22.0
                    self.lastTapTimestamp = quick ? 0 : now
                    self.lastTapPoint = pt
                    return quick
                }
                // A synthetic down alone can leave the previous cursor shape in place.
                input.moveCursor(to: pt)
                let clicks = SemanticInspector.expectedClickCount()
                guard input.click(at: pt, rightButton: false, clickCount: isDouble ? 2 : 1) else { return }
                noteVerifiedInput(stream: stream)
                allowFollowingAction()
                if tapID != 0 {
                    sendSemantic(.inputFrameMarker(windowId: windowID, tapId: tapID,
                        injectedTsUs: UInt64(Date().timeIntervalSince1970 * 1_000_000), streamId: stream))
                }
                scheduleTapEditableCheck(at: pt, tapID: tapID, clicks: clicks)
                scheduleInteractiveLayoutRecheck()
            case 2, 4:
                input.moveCursor(to: pt)
            case 3:
                input.mouseDown(at: pt)
            case 5:
                input.mouseUp(at: pt)
            case 6:
                if input.click(at: pt, rightButton: true, clickCount: 1) { noteVerifiedInput(stream: stream) }
            default:
                input.moveCursor(to: pt)
            }

        case let .scrollInput(windowID, phase, xNorm, yNorm, deltaX, deltaY, stream):
            guard xNorm.isFinite, yNorm.isFinite,
                  let dx = Int32(exactly: deltaX.rounded()), let dy = Int32(exactly: deltaY.rounded()),
                  await validateCanvasTarget(window: windowID, stream: stream, gesture: .scroll, starts: phase == 0)
            else { return }
            let (activeID, bounds) = withLock { (self.activeWindowID, self.activeStreamBounds) }
            guard activeID == windowID, bounds.width > 1, bounds.height > 1,
                  let pt = WindowView.point(x: xNorm, y: yNorm, in: bounds),
                  verifiedGeometry(stream, at: pt), acceptsInput(windowID, stream) else { return }
            let (calibration, localPanes) = withLock { () -> (ScrollCalibration?, [DecomposedRegion]?) in
                self.lastLayoutScroll = ProcessInfo.processInfo.systemUptime
                guard self.activeWindowID == windowID, self.activeStreamBounds == bounds,
                      self.lastPopupSignature == nil, self.popupCrop == nil,
                      !self.isActivatingWindow, self.customLayout == nil else { return (nil, nil) }
                // When the phone crops locally the stream remains a whole window.
                // Learn only within a verified main column, never a legacy stream.
                if self.activePaneIndex == WindowView.entire && self.activePanes.count > 1 {
                    guard stream != 0, stream == self.interaction.stream, bounds == self.activeWindowFrame
                    else { return (nil, nil) }
                    if phase == 0 { self.pendingLayoutCandidateSig = nil }
                    return (self.scrollCalibration, self.activePanes)
                }
                let overview = self.activePaneIndex == WindowView.entire || self.activePaneIndex == WindowView.content
                let index = overview && self.activePanes.count == 1 ? 0 : self.activePaneIndex
                let eligible = self.activePanes.indices.contains(index) && self.activePanes[index].role == .main
                    && !self.activePanes.contains(where: { $0.parentIndex == index })
                return (eligible ? self.scrollCalibration : nil, nil)
            }
            input.moveCursor(to: pt)
            if phase == 0 {
                noteVerifiedInput(stream: stream)
                withLock { self.tapCheck?.cancel() }
            }
            input.scroll(deltaX: dx, deltaY: dy)
            let point = CGPoint(x: CGFloat(xNorm), y: CGFloat(yNorm))
            if phase == 0, let localPanes {
                calibration?.beginLocalScroll(at: point, panes: localPanes.map {
                    .init(rect: $0.rect, isMain: $0.role == .main, parentIndex: $0.parentIndex)
                })
            } else if phase == 1 || phase == 2 {
                calibration?.scroll(at: point, dx: deltaX, dy: deltaY, local: localPanes != nil)
            } else if phase == 3 {
                if localPanes != nil { calibration?.endLocalScroll(at: point) }
                if calibration?.hasProposal == true { scheduleInteractiveLayoutRecheck() }
            }

        case let .textCommit(text, window, stream, tap, action):
            await performAction(action, window: window, stream: stream) {
                guard !text.isEmpty else { return .failed }
                let (target, epoch, signature, selection) = withLock {
                    (self.canvasTarget, self.interaction.stream, self.lastPopupSignature, self.latestSelection)
                }
                guard let target else { return .targetLost }
                let binding = InputInjector.needsMultipleEvents(text) ? SemanticInspector.TextTarget() : nil
                let result = await input.commitText(text, acknowledged: { units in
                    guard let binding else { return true }
                    return await self.semantic.awaitTextReceipt(binding, units: units)
                }) {
                    guard await self.validateInput(window: window, stream: stream, tap: tap, commit: binding),
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid,
                          PopupInspector.matchesOwner(pid: target.pid, windowID: target.window, modalFrame: target.dialog),
                          self.acceptsInput(window, stream) else { return false }
                    let verified = self.withLock {
                        self.interaction.stream == epoch && self.interaction.acceptsTap(tap)
                            && self.lastPopupSignature == signature && self.latestSelection == selection
                    }
                    if verified { self.noteVerifiedInput(stream: stream) }
                    return verified
                }
                switch result {
                case .sent:
                    scheduleCaretUpdate(window: window, stream: stream, tap: tap)
                    return .dispatched
                case .rejected: return .targetLost
                case .failed: return .failed
                case .partial: return .uncertain // Never replay a possibly delivered prefix.
                }
            }

        case let .keyCombo(keyCode, modifiers, isDown, isTap, window, stream, tap, action):
            await performAction(action, window: window, stream: stream) {
                guard let code = CGKeyCode(exactly: keyCode) else { return .failed }
                guard await validateInput(window: window, stream: stream, tap: tap) else { return .targetLost }
                guard input.sendKeyCombo(keyCode: code, modifiers: modifiers, isDown: isDown, isTap: isTap) else { return .failed }
                noteVerifiedInput(stream: stream)
                allowFollowingAction()
                scheduleCaretUpdate(window: window, stream: stream, tap: tap)
                if modifiers != 0 { scheduleInteractiveLayoutRecheck() }
                return .dispatched
            }

        case let .queryMenu(window, source, x, y, stream, request):
            if source == 1 {
                // A context menu comes from the actual hit, never the menu bar.
                guard acceptsInput(window, stream) else { return }
                await handleSemanticEvent(.pointerInput(windowId: window, phase: 6, xNorm: x, yNorm: y,
                                                       magneticAssist: false, tapId: 0, streamId: stream))
                return
            }
            let benchmark = window == 0 && stream == 0 && withLock { self.activeWindowID == nil }
            guard benchmark || (acceptsInput(window, stream) && verifiedGeometry(stream)) else { return }
            let pid = withLock { () -> pid_t? in
                self.interaction.menu = request
                return self.activeWindowPID
            } ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            let tree = await semantic.fetchMenuBarTree(pid: pid, windowID: window)
            guard benchmark || (acceptsInput(window, stream) && withLock({ self.interaction.menu == request })) else { return }
            sendSemantic(.menuTreeResponse(windowId: window, source: source, items: tree.map(Self.convertMenuNode),
                                           streamId: stream, requestId: request))

        case let .invokeMenuItem(window, node, stream, menu, action):
            await performAction(action, window: window, stream: stream) {
                await invokeAction(window: window, stream: stream, menu: menu, node: node)
            }

        case let .spotlightQuery(query, maxResults):
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let limit = Int(max(1, min(30, maxResults)))
            let windows = await semantic.listWindows()
            let apps = await semantic.listRunningAndInstalledApps()
            var entries: [FfiSpotlightEntry] = []

            for w in windows where trimmed.isEmpty || w.appName.lowercased().contains(trimmed) || w.title.lowercased().contains(trimmed) {
                entries.append(FfiSpotlightEntry(
                    id: "win:\(w.windowID)",
                    title: w.title,
                    subtitle: w.appName,
                    bundleId: w.bundleID,
                    kind: "window"
                ))
            }
            for app in apps where trimmed.isEmpty || app.appName.lowercased().contains(trimmed) || app.bundleID.lowercased().contains(trimmed) {
                entries.append(FfiSpotlightEntry(
                    id: "app:\(app.bundleID)",
                    title: app.appName,
                    subtitle: app.isRunning ? "Running" : "Application",
                    bundleId: app.bundleID,
                    kind: "app"
                ))
            }
            sendSemantic(.spotlightResults(query: query, entries: Array(entries.prefix(limit))))

        case let .terminalCommand(kind, data, cols, rows, cwd):
            let pty = withLock { self.ptyService }
            switch kind {
            case 0: // Start / restart PTY
                pty?.start(
                    cols: UInt16(max(20, min(240, cols))),
                    rows: UInt16(max(10, min(120, rows))),
                    cwd: cwd
                )
            case 1: // Write stdin bytes
                pty?.writeInput(data)
            case 2: // Resize PTY
                pty?.resize(
                    cols: UInt16(max(20, min(240, cols))),
                    rows: UInt16(max(10, min(120, rows)))
                )
            case 3: // Stop PTY
                pty?.stop()
            default:
                break
            }

        case let .fileListRequest(path):
            let resp = FileSystemService.listDirectory(path: path)
            sendSemantic(resp)

        case let .filePreviewRequest(path, maxBytes):
            let resp = FileSystemService.previewFile(path: path, maxBytes: maxBytes)
            sendSemantic(resp)

        default:
            break
        }
    }

    // MARK: - Universal Live Semantic Column Carving (`SCStreamConfiguration.sourceRect`)

    /// Only follow focus changes plausibly caused by a recent remote action.
    private func allowFollowingAction() {
        withLock { self.followUntil = ProcessInfo.processInfo.systemUptime + 1.2 }
    }

    private func selectionIsCurrent(_ id: UInt64) -> Bool {
        withLock { self.servingGeneration == self.inputGeneration && self.latestSelection == id }
    }

    private enum ForegroundResult {
        case stable(SemanticWindowInfo, polls: Int, retried: Bool)
        case unavailable(WindowRefusal)
    }

    // Wait for activation, deminiaturization and Stage Manager animations
    // without accepting a different document if the requested one disappears.
    private func settledWindow(_ id: CGWindowID, pid: pid_t, selection: UInt64,
                               onSample: (((SemanticWindowInfo, WindowRecord)?) -> Void)? = nil) async -> ForegroundResult? {
        var samples = ForegroundSamples()
        // AX can acknowledge a raise while the previous document remains
        // frontmost. Permit one retry only within the same uninterrupted pair.
        var sibling = onSample != nil ? withLock { self.activeWindowPID == pid ? self.activeWindowID : nil } : nil
        var refusal: WindowRefusal = .moved
        var retried = false
        polling: for attempt in 0..<40 {
            if attempt > 0 {
                // Catch the actual raise promptly, but keep the full stability
                // interval once we have the first matching geometry.
                try? await Task.sleep(for: .milliseconds(samples.previous == nil && attempt <= 5 ? 12 : 55))
            }
            guard !Task.isCancelled, selectionIsCurrent(selection) else { return nil }
            var sample: (SemanticWindowInfo, WindowRecord)?
            refusal = .moved
            if let record = WindowRecord.current(id), record.pid == pid, record.visible,
               CGDisplayBounds(Self.displayContaining(rect: record.frame)).contains(
                CGPoint(x: record.frame.midX, y: record.frame.midY)) {
                let live = SemanticInspector.frontDocument(pid: pid)
                if let live, live.windowID == id {
                    sibling = nil
                    if live.frame == record.frame { sample = (live, record) }
                } else {
                    refusal = .focus
                    if live?.windowID != sibling || !record.allowsSharing {
                        sibling = nil
                    } else if attempt == 4, let old = sibling {
                        // Retry while the next poll is still short. A matching
                        // result always starts a new full stability interval.
                        sibling = nil
                        retried = true
                        await semantic.retryDocumentRaise(id: id, pid: pid, frame: record.frame, from: old) { [weak self] in
                            self?.selectionIsCurrent(selection) == true
                        }
                    }
                }
            } else { sibling = nil }
            switch samples.observe(sample?.1) {
            case .stable: return sample.map { .stable($0.0, polls: attempt + 1, retried: retried) }
            case .first: onSample?(sample)
            case .reset:
                onSample?(nil)
                // During restoration the sharing flag can lag the geometry.
                // Never resize, analyze or transmit an unshared surface.
                guard let (_, record) = sample else { continue }
                refusal = record.sharing == 0 ? .notShared : .unavailable
                if attempt >= 8 { break polling }
            }
        }
        guard selectionIsCurrent(selection) else { return nil }
        if WindowRecord.current(id)?.pid != pid { refusal = .closed }
        return .unavailable(refusal)
    }

    // A refusal can restart audio capture. Only handle it after retiring the
    // old capture, and never on behalf of a superseded selection.
    private func resolveForeground(_ result: ForegroundResult?, id: CGWindowID, selection: UInt64) async -> SemanticWindowInfo? {
        guard !Task.isCancelled, selectionIsCurrent(selection), let result else { return nil }
        switch result {
        case .stable(let window, _, _): return window
        case .unavailable(let reason):
            await reportUnavailable(id, reason: reason.rawValue)
            return nil
        }
    }

    private func retireCapture(_ requested: Bool) async -> TimeInterval {
        if requested { await capture.stop() }
        return ProcessInfo.processInfo.systemUptime
    }

    private func activateWindowStream(windowID: CGWindowID, requestedMode: UInt8,
                                      skipAutoResize: Bool = false, selection ticket: UInt64? = nil,
                                      launchedPID: pid_t? = nil) async {
        let selection = ticket ?? withLock { self.latestSelection }
        let alreadyActivating = withLock { () -> Bool in
            if self.isActivatingWindow { return true }
            self.isActivatingWindow = true
            self.tapCheck?.cancel()
            self.layoutRecheckTask?.cancel()
            return false
        }
        guard !alreadyActivating else { return }
        defer { withLock { self.isActivatingWindow = false } }
        invalidateTransientActions()
        withLock { self.popupCrop = nil }

        guard selectionIsCurrent(selection) else { return }
        let start = ProcessInfo.processInfo.systemUptime
        // prepareSelection revoked the old stream. Overlap its teardown with
        // both activation and foreground sampling, but never a new stream.
        let explicit = ticket != nil && windowID != 0 && launchedPID == nil
        async let retiring = retireCapture(explicit)
        let previous = explicit && requestedMode == 0
            ? WindowRecord.current(windowID) : nil
        let selectedID: CGWindowID
        let selectedPID: pid_t?
        if let launchedPID {
            selectedID = windowID
            selectedPID = launchedPID
        } else if ticket != nil && windowID != 0 {
            // An on-screen snapshot cannot resolve a minimized window. Look
            // up exactly the tapped ID, also when it has since gone off-screen.
            selectedID = windowID
            selectedPID = await semantic.restoreWindow(id: windowID) { [weak self] in
                self?.selectionIsCurrent(selection) == true
            }
        } else {
            let windows = await semantic.listWindows()
            let found = windows.first(where: { windowID == 0 ? $0.isFocused : $0.windowID == windowID })
            selectedID = found?.windowID ?? windowID
            selectedPID = found?.pid
        }
        guard selectionIsCurrent(selection) else { return }
        guard let selectedPID else {
            _ = await retiring
            guard selectionIsCurrent(selection) else { return }
            await reportUnavailable(windowID, reason: WindowRefusal.closed.rawValue)
            return
        }
        let activated = ProcessInfo.processInfo.systemUptime
        // A return can overlap layout discovery with stabilization. It never
        // bypasses target checks or grants access before a new stream.
        var speculative: (sample: SemanticWindowInfo, task: Task<DecomposedWindowReport?, Never>)?
        defer { speculative?.task.cancel() }
        let settledTarget = await settledWindow(selectedID, pid: selectedPID, selection: selection) { sample in
            speculative?.task.cancel()
            speculative = nil
            guard let (live, record) = sample, previous?.pid == live.pid, previous?.id == live.windowID,
                  previous?.allowsSharing == true,
                  self.withLock({ self.recentVisits.matches(record, now: ProcessInfo.processInfo.systemUptime) }) else { return }
            let single = self.withLock {
                self.interaction.supportsWholeWindow && self.recentVisits.matches(
                    record, now: ProcessInfo.processInfo.systemUptime, singleOnly: true)
            } && CGDisplayBounds(Self.displayContaining(rect: record.frame)).contains(record.frame)
                && self.paneStore.lookup(live.bundleID, size: record.frame.size) == nil
            speculative = (live, Task {
                guard !Task.isCancelled, self.selectionIsCurrent(selection),
                      WindowRecord.current(record.id) == record,
                      SemanticInspector.frontWindowMatches(pid: live.pid, id: record.id) else { return nil }
                let report = await self.decomposer.decomposeWindowHybrid(windowID: record.id, pid: live.pid,
                    appName: live.appName, bundleID: live.bundleID, title: live.title, windowFrame: record.frame,
                    deferSingleWindowVision: single)
                guard !Task.isCancelled, self.selectionIsCurrent(selection) else { return nil }
                return report
            })
        }
        let sampled = ProcessInfo.processInfo.systemUptime
        let retired = await retiring
        let drained = ProcessInfo.processInfo.systemUptime
        guard let win = await resolveForeground(settledTarget, id: selectedID, selection: selection) else { return }
        var activeWin = win

        // Size a regular window at most once automatically. An explicit
        // portrait request is the only path that narrows it for the phone.
        let displayID = Self.displayContaining(rect: win.frame)
        if !skipAutoResize, let visible = await Self.quartzVisibleFrame(for: displayID) {
            let manual = paneStore.lookup(win.bundleID, size: win.frame.size) != nil
            let adjusted = await semantic.adjustWindow(win, mode: requestedMode, displayID: displayID,
                                                       visible: visible, manualLayout: manual) { [weak self] in
                self?.selectionIsCurrent(selection) == true
            }
            // Even when AX accepts a size, apps can constrain it. Only the
            // stable, shared WindowServer frame is valid for the next layout.
            if adjusted {
                speculative?.task.cancel()
                speculative = nil
                let result = await settledWindow(win.windowID, pid: win.pid, selection: selection)
                guard let updated = await resolveForeground(result, id: win.windowID, selection: selection) else { return }
                activeWin = updated
            }
        }

        guard selectionIsCurrent(selection) else { return }
        let settled = ProcessInfo.processInfo.systemUptime
        let report: DecomposedWindowReport
        let overlapped: Bool
        if let (sample, task) = speculative, sample.windowID == activeWin.windowID, sample.pid == activeWin.pid,
           sample.bundleID == activeWin.bundleID, sample.frame == activeWin.frame, sample.title == activeWin.title,
           let candidate = await task.value {
            report = candidate
            overlapped = true
        } else {
            speculative?.task.cancel()
            guard selectionIsCurrent(selection) else { return }
            report = await decomposer.decomposeWindowHybrid(windowID: activeWin.windowID, pid: activeWin.pid,
                appName: activeWin.appName, bundleID: activeWin.bundleID, title: activeWin.title,
                windowFrame: activeWin.frame)
            overlapped = false
        }

        var columnPanes = report.regions.filter { $0.role != .inputArea && $0.role != .topBar }
        guard selectionIsCurrent(selection) else { return }
        if columnPanes.isEmpty {
            let contentTop = activeWin.frame.minY + report.topBarHeight
            let contentH = activeWin.frame.height - report.topBarHeight
            let fullRect = CGRect(x: activeWin.frame.minX, y: contentTop, width: activeWin.frame.width, height: contentH)
            let fullNorm = CGRect(
                x: 0,
                y: report.topBarHeight / max(1, activeWin.frame.height),
                width: 1,
                height: contentH / max(1, activeWin.frame.height)
            )
            columnPanes = [
                DecomposedRegion(role: .main, label: "Main", rect: fullRect, normRect: fullNorm, axRole: "Window", axSubrole: "")
            ]
        }

        let saved = paneStore.lookup(activeWin.bundleID, size: activeWin.frame.size)
        if let saved {
            columnPanes = saved.panes(window: activeWin.frame, top: report.topBarHeight)
        }

        // A saved column is an explicit instruction. Heuristic labels alone
        // do not establish which portion of an unfamiliar document the user wants.
        let finalDisplayID = Self.displayContaining(rect: activeWin.frame)
        let wholeAvailable = withLock { self.interaction.supportsWholeWindow }
            && CGDisplayBounds(finalDisplayID).contains(activeWin.frame)
        let preferred = saved.flatMap { columnPanes.indices.contains($0.preferred) ? $0.preferred : nil }
        let topIndices = columnPanes.indices.filter { columnPanes[$0].parentIndex == -1 && columnPanes[$0].role != .railDrawer }
        let automatic = topIndices.first(where: { columnPanes[$0].role == .main })
            ?? topIndices.max(by: { columnPanes[$0].rect.width < columnPanes[$1].rect.width }) ?? 0
        let primaryIdx = WindowView.opening(mode: requestedMode, wholeAvailable: wholeAvailable,
                                            preferred: preferred, automatic: automatic)

        guard selectionIsCurrent(selection) else { return }
        // AX resize and layout discovery can suspend while a different document
        // moves in front. Never start a display crop using the previous target.
        guard SemanticInspector.frontWindowMatches(pid: win.pid, id: win.windowID) else {
            await reportUnavailable(windowID, reason: 3)
            return
        }
        let finalTarget = CanvasTarget(window: activeWin.windowID, pid: activeWin.pid, frame: activeWin.frame, dialog: nil)
        if let failure = finalTarget.currentRefusal() {
            await reportUnavailable(win.windowID, reason: failure.rawValue)
            return
        }

        withLock {
            self.layoutID = UInt64.random(in: 1...UInt64.max)
            self.scrollCalibration = nil
            self.acceptedScrollCuts = []
            self.customLayout = saved
            self.activeWindowID = activeWin.windowID
            self.activeWindowPID = activeWin.pid
            self.activeAppName = activeWin.appName
            self.activeAppBundleID = activeWin.bundleID
            self.activeWindowTitle = activeWin.title
            self.activeDisplayID = finalDisplayID
            self.activeWindowFrame = activeWin.frame
            self.activeTopBarHeight = report.topBarHeight
            self.activeDecomposeStrategy = report.strategyUsed
            self.activePanes = columnPanes
            self.activeRailActions = report.railActions
            self.activePaneIndex = primaryIdx
            self.pendingLayoutCandidateSig = nil
            self.lastPopupSignature = nil
        }

        let prepared = ProcessInfo.processInfo.systemUptime
        await startCarvedPaneCapture(paneIndex: primaryIdx)
        let finished = ProcessInfo.processInfo.systemUptime
        guard withLock({ () -> Bool in
            guard self.servingGeneration == self.inputGeneration, self.latestSelection == selection,
                  self.announced?.window == selectedID, self.announced?.stream == self.interaction.stream,
                  self.admission.refusal == nil else { return false }
            self.recentVisits.announced(finalTarget, stream: self.interaction.stream, selection: selection,
                admission: self.admission, analyzed: report.completedVision,
                single: self.activePanes.count == 1 && self.activePanes.first?.role == .main
                    && self.customLayout == nil && self.activeRailActions.isEmpty && primaryIdx == WindowView.entire,
                now: finished)
            return true
        }) else { return }
        if overlapped && primaryIdx == WindowView.entire && columnPanes.count == 1 && saved == nil {
            scheduleInteractiveLayoutRecheck()
        }
        // Durations only. Capture setup ends at layout publication, not phone presentation.
        let raiseMs = Int((activated - start) * 1000)
        let settleMs = Int((settled - activated) * 1000)
        let layoutMs = Int((prepared - settled) * 1000)
        let captureMs = Int((finished - prepared) * 1000)
        let stopMs = explicit ? Int((retired - start) * 1000) : 0
        let sampleMs = Int((sampled - activated) * 1000)
        let stopWaitMs = Int((drained - sampled) * 1000)
        let adjustMs = Int((settled - drained) * 1000)
        if case let .stable(_, polls, retried)? = settledTarget {
            Self.switchLog.debug("raiseMs=\(raiseMs) settleMs=\(settleMs) remainingLayoutMs=\(layoutMs) captureMs=\(captureMs) overlap=\(overlapped) stopMs=\(stopMs) sampleMs=\(sampleMs) stopWaitMs=\(stopWaitMs) adjustMs=\(adjustMs) polls=\(polls) retried=\(retried)")
        }
        // Input is ready with the layout. Slow Dock enumeration must not block the first tap.
        Task { [weak self] in await self?.pushStageSnapshot() }
    }

    // MARK: - Live Dynamic Column Re-Decomposition (Adapts as Conversations / Sidebars Open or Close!)

    /// One final response per tap, even when the application publishes its focus late.
    private func scheduleTapEditableCheck(at screenPoint: CGPoint, tapID: UInt64, clicks: UInt32) {
        let (pid, winID, frame, id, stream, dialog) = withLock {
            (self.activeWindowPID, self.activeWindowID, self.activeStreamBounds, self.layoutID, self.interaction.stream, self.popupCrop != nil)
        }
        guard let pid, let winID, frame.width > 1, frame.height > 1 else { return }
        let check = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let focus = await self.semantic.inspectInputAfterTap(
                pid: pid,
                screenPoint: screenPoint,
                windowFrame: frame, tapID: tapID, windowID: dialog ? 0 : winID, clicks: clicks
            )
            guard !Task.isCancelled, await self.validateCanvasTarget(window: winID, stream: stream),
                  self.withLock({ () -> Bool in
                guard !Task.isCancelled, self.activeWindowID == winID, self.layoutID == id,
                      self.activeStreamBounds == frame, self.interaction.stream == stream,
                      !self.videoPaused, !self.isActivatingWindow else { return false }
                self.interaction.tap = focus.isEditable ? tapID : 0
                return true
            }) else { return }
            self.sendSemantic(.focusInputState(
                isEditable: focus.isEditable,
                inputRectNorm: FfiRectF(
                    x: Float(focus.inputRectNorm.minX),
                    y: Float(focus.inputRectNorm.minY),
                    width: Float(focus.inputRectNorm.width),
                    height: Float(focus.inputRectNorm.height)
                ),
                role: focus.role,
                hasSelection: false,
                isSecure: focus.isSecure,
                windowId: winID, tapId: tapID, navigationHit: focus.navigationHit,
                streamId: stream, caretRectNorm: focus.caretRectNorm.map(Self.ffiRect), refresh: false
            ))
        }
        withLock { self.tapCheck?.cancel(); self.tapCheck = check }
    }

    private func applyLayoutEdit(_ edit: SavedPaneLayout?, windowID: UInt32, id: UInt64) async {
        guard verifiedGeometry(withLock({ self.interaction.stream })) else { return }
        // Stale editors (window changed, resized, reconnected) must not persist a layout on a new target.
        let windows = await semantic.listWindows()
        guard let live = windows.first(where: { $0.windowID == windowID }) else { return }
        let refresh = withLock { () -> Bool in
            guard !self.isActivatingWindow, self.activeWindowID == windowID,
                  self.inputGeneration == self.servingGeneration, self.admission.allows(self.interaction.stream),
                  self.popupCrop == nil,
                  self.lastPopupSignature == nil, !self.changingPopupCrop, self.interaction.stream != 0,
                  live.bundleID == self.activeAppBundleID, !live.bundleID.isEmpty,
                  self.layoutID == id, id != 0, self.activePaneIndex == 255 else { return false }
            // Refresh even for small moves below the background watcher's threshold.
            if live.frame == self.activeWindowFrame {
                self.paneStore.set(edit, bundle: live.bundleID, size: live.frame.size, top: self.activeTopBarHeight)
            }
            return true
        }
        guard refresh else { return }
        // Rebuild automatic rails and columns on reset without changing the window size.
        await activateWindowStream(windowID: windowID, requestedMode: 0, skipAutoResize: true)
    }

    /// Schedules a lightweight re-check right after a user tap/shortcut/menu action so when switching
    /// conversations or toggling sidebars, pane pills & carved boundaries adapt automatically (~300ms).
    private func scheduleInteractiveLayoutRecheck() {
        let check = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.recheckActiveWindowLayout(requireConfirmation: false)
            // Second pass in case a heavy panel animation settled slightly later
            try? await Task.sleep(nanoseconds: 480_000_000)
            guard !Task.isCancelled else { return }
            await self.recheckActiveWindowLayout(requireConfirmation: false)
        }
        withLock {
            self.layoutRecheckTask?.cancel()
            self.layoutRecheckTask = check
        }
    }

    // Under the lock. A change outside a dedicated crop must not count
    // as progress inside it. Only compare complete, confirmed windows.
    private func canCheckSource(_ stream: UInt64) -> Bool {
        interaction.stream == stream && admission.allows(stream) && !videoPaused && !isActivatingWindow
            && servingGeneration == inputGeneration && activePaneIndex == WindowView.entire
            && customLayout == nil && popupCrop == nil && lastPopupSignature == nil && !changingPopupCrop
    }

    private func checkSource(_ stream: UInt64, token: Int) {
        let (decision, generation, count, pause) = withLock { () -> (SourceProgress.Decision, UInt64, UInt64, Bool) in
            guard self.canCheckSource(stream) else { return (.wait, 0, 0, false) }
            let held = self.sourceHeld
            let decision = self.sourceProgress.observe(stream: stream, encoded: self.encodedFrames, token: token,
                                                       now: ProcessInfo.processInfo.systemUptime)
            let pause = !held && self.sourceHeld
            if pause {
                self.tapCheck?.cancel()
                self.caretTask?.cancel()
                self.verifiedGesture = nil
            }
            return (decision, self.servingGeneration, self.encodedFrames, pause)
        }
        if pause { Task { [weak self] in await self?.sendSessionStatus() } }
        switch decision {
        case .wait: break
        case .restart: inputEvents.continuation.yield((generation, .sourceStalled(stream, count)))
        case .stop: revokeCapture(stream, reason: .unavailable)
        }
    }

    private func recheckActiveWindowLayout(requireConfirmation: Bool) async {
        let state = withLock { () -> (CGWindowID, pid_t, String, String, String, CGRect, CGFloat, String, [DecomposedRegion], Int, CGRect, UInt64, ScrollCalibration?, [CGFloat])? in
            guard self.admission.allows(self.interaction.stream),
                  !self.isActivatingWindow, !self.isRecheckingLayout, self.customLayout == nil,
                  self.popupCrop == nil, self.lastPopupSignature == nil,
                  let winID = self.activeWindowID, winID != 0,
                  let pid = self.activeWindowPID,
                  self.activeWindowFrame.width > 50 else {
                return nil
            }
            self.isRecheckingLayout = true
            return (
                winID, pid, self.activeAppName, self.activeAppBundleID, self.activeWindowTitle,
                self.activeWindowFrame, self.activeTopBarHeight, self.activeDecomposeStrategy,
                self.activePanes, self.activePaneIndex, self.activeStreamBounds,
                self.layoutID, self.scrollCalibration, self.acceptedScrollCuts
            )
        }
        guard let (winID, pid, appName, bundleID, title, winFrame, topBarH, strategy, oldPanes, oldIdx,
                   oldStreamBounds, id, calibration, accepted) = state else {
            return
        }
        defer { withLock { self.isRecheckingLayout = false } }
        guard verifiedGeometry(withLock({ self.interaction.stream })) else { return }

        // A confirmed cut survives re-carving. A fresh suggestion waits for
        // scroll inertia to finish, then faces the ordinary AX + Vision checks.
        let pending = calibration?.settledProposal()
        let cuts = accepted.isEmpty ? pending?.cuts ?? [] : accepted
        // An accepted upper pane is the complete numeric hint for subsequent
        // checks, even when the user has switched to a child stream.
        let upper = oldPanes.first { $0.role == .subTop && $0.axSubrole == "scroll-horizontal" }?.rect
            ?? pending?.upperPane
        if upper != nil && withLock({ ProcessInfo.processInfo.systemUptime - self.lastLayoutScroll <= 0.24 }) { return }
        let observed = withLock { self.interaction.stream }
        var sample: (@Sendable (Int) -> Void)?
        if requireConfirmation, oldIdx == WindowView.entire {
            sample = { [weak self] token in self?.checkSource(observed, token: token) }
        }
        let recheck = await decomposer.recheckColumnsFast(
            windowID: winID,
            pid: pid,
            appName: appName,
            bundleID: bundleID,
            title: title,
            windowFrame: winFrame,
            previousStrategy: strategy,
            topBarHeight: topBarH,
            scrollCuts: cuts,
            scrollUpperPane: upper, onVisualSample: sample
        )
        let newPanes = recheck.regions
        let newRailActions = recheck.railActions
        guard !newPanes.isEmpty, !Task.isCancelled,
              withLock({ self.layoutID == id && self.scrollCalibration === calibration
                  && self.activePaneIndex == oldIdx && !self.isActivatingWindow }) else { return }
        let usedProposal = pending?.upperPane != nil
            ? newPanes.contains(where: { $0.axSubrole == "scroll-horizontal" }) : recheck.usedScrollCuts
        if let pending {
            guard calibration?.settledProposal() == pending, withLock({ self.lastPopupSignature == nil }) else { return }
            if !usedProposal { calibration?.reset() }
        }

        let oldRailCount = withLock { self.activeRailActions.count }
        // Check if layout materially changed (pane count changed OR any boundary shifted > 28pt OR rail buttons changed).
        let changed = Self.panesDifferSignificantly(oldPanes, newPanes, tolerancePt: 28.0) || newRailActions.count != oldRailCount
        if !changed {
            withLock {
                self.pendingLayoutCandidateSig = nil
                if !recheck.usedScrollCuts { self.acceptedScrollCuts = [] }
            }
            return
        }

        // A transient missing child would throw the phone back to the
        // overview, even if the same terminal returns on the next sample.
        let lostRegion = oldIdx == WindowView.entire && PaneChange.losesRegion(
            previous: oldPanes.map { $0.role.rawValue }, next: newPanes.map { $0.role.rawValue })
        let sig = Self.paneSignature(newPanes)
        if requireConfirmation || upper != nil || lostRegion {
            let confirmed = withLock { () -> Bool in
                if self.pendingLayoutCandidateSig == sig {
                    self.pendingLayoutCandidateSig = nil
                    return true
                }
                self.pendingLayoutCandidateSig = sig
                return false
            }
            guard confirmed else { return }
        } else {
            withLock { self.pendingLayoutCandidateSig = nil }
        }

        // Smartly preserve the user's current column role when mapping to the new layout!
        let nextIdx: Int
        if oldIdx == WindowView.content || oldIdx == WindowView.entire {
            nextIdx = oldIdx
        } else if recheck.usedScrollCuts, let pending, !pending.cuts.isEmpty, let touched = newPanes.firstIndex(where: {
            $0.parentIndex == -1 && $0.normRect.minX <= pending.anchorX && pending.anchorX < $0.normRect.maxX
        }) {
            // The user may be scrolling a narrow list next to a wider document.
            nextIdx = touched
        } else if oldIdx < oldPanes.count {
            let oldRole = oldPanes[oldIdx].role
            if let sameRoleIdx = newPanes.indices.filter({ newPanes[$0].role == oldRole }).min(by: {
                abs(newPanes[$0].rect.midX - oldPanes[oldIdx].rect.midX)
                    < abs(newPanes[$1].rect.midX - oldPanes[oldIdx].rect.midX)
            }) {
                nextIdx = sameRoleIdx
            } else if let mainIdx = newPanes.firstIndex(where: { $0.parentIndex == -1 && $0.role == .main }) {
                // E.g. user was on Right or Bottom panel and it just closed -> smoothly land on Main!
                nextIdx = mainIdx
            } else {
                nextIdx = 0
            }
        } else {
            nextIdx = newPanes.firstIndex(where: { $0.parentIndex == -1 && $0.role == .main }) ?? 0
        }

        // Probe off the input queue. Only the final state change and capture restart
        // must serialize with manual switching, popup cropping and encoder changes.
        let (generation, stream) = withLock { (self.inputGeneration, self.interaction.stream) }
        inputEvents.continuation.yield((generation, .applyLayout(stream) { [weak self] in
            guard let self else { return }
            // A sheet can be frontmost before the AX popup poll completes.
            // Never replace the document's columns with the sheet's controls.
            guard !Task.isCancelled, SemanticInspector.frontWindowMatches(pid: pid, id: winID),
                  self.withLock({ () -> Bool in
                guard self.activeWindowID == winID, self.activeWindowFrame == winFrame,
                      self.lastPopupSignature == nil, self.popupCrop == nil, !self.changingPopupCrop,
                      self.layoutID == id, !self.isActivatingWindow, self.activePaneIndex == oldIdx,
                      self.scrollCalibration === calibration, self.customLayout == nil else { return false }
                if upper != nil && ProcessInfo.processInfo.systemUptime - self.lastLayoutScroll <= 0.24 { return false }
                if usedProposal, let pending {
                    guard self.lastPopupSignature == nil, calibration?.settledProposal() == pending else { return false }
                }
                self.acceptedScrollCuts = recheck.usedScrollCuts ? cuts : []
                self.scrollCalibration?.reset()
                self.activePanes = newPanes
                if newPanes.count > 1, self.admission.allows(stream), let target = self.canvasTarget {
                    self.recentVisits.remember(target, now: ProcessInfo.processInfo.systemUptime)
                }
                self.activeRailActions = newRailActions
                self.activePaneIndex = nextIdx
                return true
            }) else { return }

            // Decide whether we need to restart GPU sourceRect carving or just silently update the pane pills!
            let needsRecarve: Bool
            if nextIdx == WindowView.content || nextIdx == WindowView.entire {
                needsRecarve = false
            } else {
                let newRect = newPanes[nextIdx].rect
                needsRecarve = abs(newRect.minX - oldStreamBounds.minX) > 24.0
                    || abs(newRect.width - oldStreamBounds.width) > 24.0
                    || abs(newRect.minY - oldStreamBounds.minY) > 24.0
                    || abs(newRect.height - oldStreamBounds.height) > 24.0
            }

            if needsRecarve {
                await self.startCarvedPaneCapture(paneIndex: nextIdx)
            } else {
                // Current carved column (e.g. Sidebar) didn't move — update top pills & rail actions with ZERO video blink!
                let bounds = self.withLock { self.activeStreamBounds }
                self.sendLayoutMeta(
                    windowID: winID,
                    activeIndex: nextIdx,
                    bounds: bounds,
                    scale: Float(min(2, 2160 / max(bounds.width, bounds.height))),
                    panes: newPanes,
                    railActions: newRailActions
                )
            }
        }))
    }

    private static func panesDifferSignificantly(
        _ a: [DecomposedRegion],
        _ b: [DecomposedRegion],
        tolerancePt: CGFloat
    ) -> Bool {
        if a.count != b.count { return true }
        for i in 0..<a.count {
            if a[i].role != b[i].role { return true }
            if abs(a[i].rect.minX - b[i].rect.minX) > tolerancePt { return true }
            if abs(a[i].rect.width - b[i].rect.width) > tolerancePt { return true }
            if abs(a[i].rect.minY - b[i].rect.minY) > tolerancePt { return true }
            if abs(a[i].rect.height - b[i].rect.height) > tolerancePt { return true }
        }
        return false
    }

    private static func paneSignature(_ panes: [DecomposedRegion]) -> String {
        panes.map { p in
            let xBucket = Int((p.rect.minX / 24.0).rounded())
            let wBucket = Int((p.rect.width / 24.0).rounded())
            let yBucket = Int((p.rect.minY / 24.0).rounded())
            let hBucket = Int((p.rect.height / 24.0).rounded())
            return "\(p.role.rawValue):\(p.parentIndex):\(xBucket):\(wBucket):\(yBucket):\(hBucket)"
        }.joined(separator: "|")
    }

    private func switchActivePane(to paneIndex: Int) async {
        guard withLock({
            guard self.activeWindowID != nil, !self.isActivatingWindow,
                  paneIndex == WindowView.content || self.activePanes.indices.contains(paneIndex)
                  || (paneIndex == WindowView.entire && self.interaction.supportsWholeWindow
                      && CGDisplayBounds(self.activeDisplayID).contains(self.activeWindowFrame)) else { return false }
            self.tapCheck?.cancel()
            self.layoutRecheckTask?.cancel()
            self.activePaneIndex = paneIndex
            return true
        }) else { return }
        await startCarvedPaneCapture(paneIndex: paneIndex)
        // A navigation tap can reveal details after the first fast switch to the main pane.
        if paneIndex < WindowView.entire { scheduleInteractiveLayoutRecheck() }
    }

    private func startCarvedPaneCapture(paneIndex: Int) async {
        let (winID, windowDisplay, winFrame, topBarH, panes, railActions, appName) = withLock {
            (
                self.activeWindowID ?? 0,
                self.activeDisplayID,
                self.activeWindowFrame,
                self.activeTopBarHeight,
                self.activePanes,
                self.activeRailActions,
                self.activeAppName
            )
        }
        guard winID != 0, winFrame.width > 50, winFrame.height > 50 else { return }

        guard let target = withLock({ self.canvasTarget }), target.window == winID else { return }
        if let failure = target.currentRefusal() {
            await reportUnavailable(winID, reason: failure.rawValue)
            return
        }
        let dialog = target.dialog
        let displayID = dialog.map { Self.displayContaining(rect: $0) } ?? windowDisplay
        let displayBounds = CGDisplayBounds(displayID)
        let targetGlobalRect: CGRect
        let selectedLabel: String
        let effectiveIndex: Int

        if let popup = dialog {
            targetGlobalRect = popup
            selectedLabel = "Dialog"
            effectiveIndex = paneIndex
        } else if paneIndex == WindowView.entire {
            guard displayBounds.contains(winFrame), withLock({ self.interaction.supportsWholeWindow }) else {
                await reportUnavailable(winID, reason: WindowRefusal.moved.rawValue)
                return
            }
            targetGlobalRect = winFrame
            selectedLabel = "Window"
            effectiveIndex = WindowView.entire
        } else if paneIndex == WindowView.content || panes.isEmpty {
            let contentTop = winFrame.minY + topBarH
            targetGlobalRect = CGRect(
                x: winFrame.minX,
                y: contentTop,
                width: winFrame.width,
                height: winFrame.height - topBarH
            )
            selectedLabel = "Content"
            effectiveIndex = 255
        } else {
            let clamped = max(0, min(paneIndex, panes.count - 1))
            targetGlobalRect = panes[clamped].rect
            selectedLabel = panes[clamped].label
            effectiveIndex = clamped
        }

        // Clamp strictly within displayBounds so ScreenCaptureKit sourceRect is always valid!
        let clipped = targetGlobalRect.intersection(displayBounds).intersection(dialog ?? winFrame)
        let minimum: CGFloat = withLock { self.customLayout == nil && dialog == nil ? 48 : 12 }
        // Falling back to a larger area would break input geometry.
        let carvedGlobal = clipped
        guard !carvedGlobal.isNull, carvedGlobal.width >= minimum, carvedGlobal.height >= minimum,
              (dialog ?? winFrame).insetBy(dx: -1, dy: -1).contains(carvedGlobal) else {
            await reportUnavailable(winID)
            return
        }

        // Display-local sourceRect in points
        let sourceRect = CGRect(
            x: carvedGlobal.minX - displayBounds.minX,
            y: carvedGlobal.minY - displayBounds.minY,
            width: carvedGlobal.width,
            height: carvedGlobal.height
        )

        // Crisp 2x Retina pixel output capped at 2160px on longest side (preserving exact aspect ratio!)
        let pixelScale = min(2.0, 2160.0 / max(1.0, max(sourceRect.width, sourceRect.height)))
        let pixelW = max(64, (Int((sourceRect.width * pixelScale).rounded()) + 1) & ~1)
        let pixelH = max(64, (Int((sourceRect.height * pixelScale).rounded()) + 1) & ~1)

        let content = CGRect(x: winFrame.minX, y: winFrame.minY + topBarH,
                             width: winFrame.width, height: winFrame.height - topBarH)
        invalidateTransientActions(preservingCrop: true)
        // A queued rate, audio or pane change must not undo a revocation.
        guard withLock({ () -> Bool in
            guard self.admission.refusal == nil, self.servingGeneration == self.inputGeneration else { return false }
            self.framePacer.reset()
            self.interaction.changeStream(0)
            return true
        }) else { return }
        let calibration = withLock { () -> ScrollCalibration? in
            self.activePaneIndex = effectiveIndex
            self.pendingLayoutCandidateSig = nil
            self.activeStreamBounds = carvedGlobal
            self.activeLayoutLabel = "\(appName) · \(selectedLabel)"
            let parent = panes.count > 1 && panes.indices.contains(effectiveIndex)
                && panes[effectiveIndex].role == .main ? panes[effectiveIndex].rect : nil
            self.scrollCalibration = self.customLayout == nil && self.popupCrop == nil
                ? ScrollCalibration(content: content, captured: carvedGlobal, parent: parent,
                                    wholeWindow: effectiveIndex == WindowView.entire) : nil
            return self.scrollCalibration
        }

        await startCapturePipeline(
            target: .carved(display: displayID, window: winID, pid: target.pid, frame: winFrame, dialog: dialog),
            sourceRect: sourceRect,
            width: pixelW,
            height: pixelH,
            streamKind: 1,
            calibration: calibration
        )
        guard withLock({ self.inputGeneration == self.servingGeneration }) else { return }
        if let reason = withLock({ self.admission.refusal }) {
            await reportUnavailable(winID, reason: reason.rawValue)
            return
        }
        guard withLock({ self.interaction.stream != 0 }) else {
            await reportUnavailable(winID)
            return
        }

        sendLayoutMeta(
            windowID: winID,
            activeIndex: effectiveIndex,
            bounds: carvedGlobal,
            scale: Float(pixelScale),
            panes: panes,
            railActions: railActions
        )
        emitTelemetry()
    }

    private func sendLayoutMeta(
        windowID: CGWindowID,
        activeIndex: Int,
        bounds: CGRect,
        scale: Float,
        panes: [DecomposedRegion],
        railActions: [DecomposedRailAction]
    ) {
        guard let (id, top, saved, stream, request, popup, geometry) = withLock({
            () -> (UInt64, Float, SavedPaneLayout?, UInt64, UInt64, Bool, FfiWindowGeometry?)? in
            guard self.servingGeneration == self.inputGeneration,
                  self.activeWindowID == windowID && self.activePaneIndex == activeIndex else { return nil }
            let frame = self.activeWindowFrame
            let editable = !self.activeAppBundleID.isEmpty && frame.width >= 120
                && frame.height - self.activeTopBarHeight >= 120 && CGDisplayBounds(self.activeDisplayID).contains(frame)
            guard self.interaction.stream != 0, self.admission.refusal == nil else { return nil }
            // The rect used by the encoder is authoritative, even if a later
            // layout hint nudged an edge without requiring a capture restart.
            guard bounds == self.activeStreamBounds else { return nil }
            var geometry: FfiWindowGeometry?
            if self.interaction.supportsWholeWindow, self.popupCrop == nil,
               CGDisplayBounds(self.activeDisplayID).contains(frame) {
                let top = self.activeTopBarHeight
                let content = CGRect(x: 0, y: top, width: frame.width, height: frame.height - top)
                geometry = FfiWindowGeometry(revision: self.interaction.stream,
                    windowWidth: Float(frame.width), windowHeight: Float(frame.height),
                    content: Self.ffiRect(content),
                    coverage: Self.ffiRect(bounds.offsetBy(dx: -frame.minX, dy: -frame.minY)))
            }
            self.announced = (windowID, self.interaction.request, self.interaction.stream)
            return (editable && self.popupCrop == nil ? self.layoutID : 0,
                    Float(self.activeTopBarHeight / max(1, frame.height)), self.customLayout,
                    self.interaction.stream, self.interaction.request, self.popupCrop != nil, geometry)
        }) else { return }
        let ffiPanes = panes.enumerated().map { idx, reg in
            FfiPaneRegion(
                label: reg.label,
                boundsNorm: FfiRectF(
                    x: Float(reg.normRect.minX),
                    y: Float(reg.normRect.minY),
                    width: Float(reg.normRect.width),
                    height: Float(reg.normRect.height)
                ),
                isPrimary: idx == activeIndex,
                parentIndex: Int32(reg.parentIndex),
                role: reg.role.rawValue
            )
        }
        let ffiRail = railActions.map { r in
            FfiRailActionItem(
                actionId: r.actionID,
                title: r.title,
                iconHint: r.iconHint,
                isSelected: r.isSelected,
                group: r.group
            )
        }
        sendSemantic(.windowLayoutMeta(
            windowId: UInt32(windowID),
            activeMode: UInt8(min(255, activeIndex)),
            frameWidth: UInt32(bounds.width.rounded()),
            frameHeight: UInt32(bounds.height.rounded()),
            scaleFactor: scale,
            panes: ffiPanes,
            railActions: ffiRail,
            layoutId: id, contentTop: top, hasCustomLayout: saved != nil,
            preferredColumn: UInt32(saved?.preferred ?? panes.firstIndex(where: { $0.role == .main }) ?? 0),
            streamId: stream, requestId: request, popupView: popup,
            supportsActionResults: true, unavailableReason: 0, geometry: geometry
        ))
    }

    private func reportUnavailable(_ window: CGWindowID, reason: UInt32 = 2) async {
        // Address the last layout actually announced to the phone. A failed
        // replacement (pane, dialog or follow) may never have sent its own ID.
        let (failedWindow, request, stream, generation) = withLock {
            let previous = self.announced
            let request = self.interaction.request
            self.interaction.changeStream(0)
            self.admission.begin(0)
            self.announced = nil
            return (previous?.window ?? window, request, previous?.stream ?? 0, self.servingGeneration)
        }
        if withLock({ generation == self.inputGeneration }) {
            sendSemantic(.windowLayoutMeta(windowId: failedWindow, activeMode: 254,
                frameWidth: 0, frameHeight: 0, scaleFactor: 1, panes: [], railActions: [],
                layoutId: 0, contentTop: 0, hasCustomLayout: false, preferredColumn: 0,
                streamId: stream, requestId: request, popupView: false,
                supportsActionResults: true, unavailableReason: reason, geometry: nil))
        }
        await pauseVideoStream()
        if withLock({ generation == self.inputGeneration }) { await pushStageSnapshot() }
    }

    private func detachEncoder() -> LowLatencyVideoEncoder? {
        withLock {
            self.framePacer.reset()
            self.videoBudget = HostVideoBudget()
            self.currentBitrateKbps = 0
            defer { self.encoder = nil }
            return self.encoder
        }
    }

    private func drainEncoder() {
        detachEncoder()?.flush()
    }

    private func pauseVideoStream() async {
        invalidateTransientActions()
        withLock {
            self.framePacer.reset()
            self.interaction.changeStream(0)
            self.admission.begin(0)
            self.announced = nil
            self.followUntil = 0
            self.popupCrop = nil
        }
        await capture.stop()
        drainEncoder()
        let wantsAudio = withLock { () -> Bool in
            self.tapCheck?.cancel()
            self.customLayout = nil
            self.scrollCalibration = nil
            self.acceptedScrollCuts = []
            self.layoutID = 0
            self.activeWindowID = nil
            self.activeWindowPID = nil
            self.activeLayoutLabel = "Native Tab"
            return self.audioEnabled
        }
        if wantsAudio {
            await startAudioOnlyPipeline()
        }
        emitTelemetry()
    }

    private func startAudioOnlyPipeline() async {
        let host = withLock { self.ffiHost }
        guard let host else { return }
        host.resetAudioEncoder()
        let displayID = withLock { self.activeDisplayID }
        let (generation, sessionID) = withLock { (self.servingGeneration, self.mediaSessionID) }
        guard withLock({ generation == self.inputGeneration && sessionID != 0 }) else { return }
        try? await capture.startAudioOnly(displayID: displayID) { [weak self] pcmData, tsUs in
            guard let self, self.withLock({ self.inputGeneration == generation && self.interaction.stream == 0
                && self.audioEnabled }) else { return }
            try? host.sendAudioPcmF32(pcmBytes: pcmData, captureTsUs: tsUs, sessionId: sessionID)
        }
    }

    private func startCapturePipeline(
        target: CaptureTarget,
        sourceRect: CGRect?,
        width: Int,
        height: Int,
        streamKind: UInt8,
        calibration: ScrollCalibration?
    ) async {
        await capture.stop()
        // Retire the old input and drain every output before assigning the
        // new stream's capture timestamp floor, including same-size switches.
        let previousEncoder = detachEncoder()
        previousEncoder?.flush(retiring: true)
        let (generation, sessionID) = withLock { (self.servingGeneration, self.mediaSessionID) }
        guard withLock({ generation == self.inputGeneration }) else { return }
        let stream = UInt64(Date().timeIntervalSince1970 * 1_000_000)

        let fps = Int(withLock({ self.targetFPS }))
        let host = withLock { self.ffiHost }
        guard let host else { return }

        let pathInfo = host.connectionPathInfo()
        let budget = HostVideoBudget(pathKind: pathInfo.pathKind, rttMs: pathInfo.rttMs)
        let initialBitrate = budget.startupKbps

        guard let newEncoder = try? LowLatencyVideoEncoder(
            width: Int32(width),
            height: Int32(height),
            fps: Int32(fps),
            codec: .hevc,
            initialBitrateKbps: initialBitrate,
            maxBitrateKbps: UInt32(Float(initialBitrate) * 1.30),
            reusing: previousEncoder,
            onEncodedFrame: { [weak self] encoded in
                guard let self, self.withLock({ () -> Bool in
                    guard !self.videoPaused, self.inputGeneration == generation, self.interaction.stream == stream,
                          self.admission.allows(stream) else { return false }
                    self.encodedFrames &+= 1
                    self.latestEncodedCaptureUs = max(self.latestEncodedCaptureUs, encoded.captureTimestampUs)
                    return true
                }) else { return }
                let frame = FfiVideoFrame(
                    frameId: encoded.frameId,
                    gopId: encoded.gopId,
                    isKeyframe: encoded.isKeyframe,
                    codec: encoded.codec.rawValue,
                    colorSpace: 1,
                    streamKind: streamKind,
                    captureTsUs: encoded.captureTimestampUs,
                    payload: encoded.annexBData
                )
                try? host.sendVideoFrame(frame: frame, sessionId: sessionID)
            }
        ) else {
            return
        }

        let wantsAudio = withLock { self.audioEnabled }
        if wantsAudio {
            host.resetAudioEncoder()
        }
        var audioCallback: (@Sendable (Data, UInt64) -> Void)? = nil
        if wantsAudio {
            audioCallback = { [weak self] (pcmData: Data, tsUs: UInt64) in
                guard let self, self.withLock({ self.inputGeneration == generation && self.interaction.stream == stream
                    && self.admission.allows(stream) }) else { return }
                try? host.sendAudioPcmF32(pcmBytes: pcmData, captureTsUs: tsUs, sessionId: sessionID)
            }
        }
        let frameCallback: @Sendable (CVPixelBuffer, UInt64) -> Void = { [weak self] pixelBuffer, tsUs in
            guard let self, tsUs >= stream else { return }
            let accepted = self.withLock { () -> Bool in
                let first = !self.admission.ready
                guard !self.videoPaused, self.inputGeneration == generation, self.interaction.stream == stream,
                      self.encoder === newEncoder, self.admission.receivedFrame(stream) else { return false }
                self.capturedFrames &+= 1
                if first {
                    self.recentVisits.firstFrame(stream: stream, selection: self.latestSelection,
                                                 now: ProcessInfo.processInfo.systemUptime)
                }
                let now = DispatchTime.now().uptimeNanoseconds / 1_000
                let interval = self.videoBudget.intervalUs(sourceFPS: UInt32(fps), clientLimit: self.clientFPSLimit, now: now)
                switch self.framePacer.offer((pixelBuffer, tsUs), now: now, interval: interval) {
                case .submit:
                    newEncoder.encode(pixelBuffer: pixelBuffer, captureTimestampUs: tsUs)
                case .schedule(let ticket, let delay):
                    self.pacingQueue.asyncAfter(deadline: .now() + .microseconds(Int(delay))) { [weak self] in
                        guard let self else { return }
                        self.withLock {
                            guard !self.videoPaused, self.inputGeneration == generation, self.interaction.stream == stream,
                                  self.admission.allows(stream), let encoder = self.encoder,
                                  let (buffer, timestamp) = self.framePacer.fire(ticket, now: DispatchTime.now().uptimeNanoseconds / 1_000)
                            else { return }
                            encoder.encode(pixelBuffer: buffer, captureTimestampUs: timestamp)
                        }
                    }
                case .replaced: break
                }
                return true
            }
            if accepted { calibration?.offer(pixelBuffer) }
        }
        guard withLock({ () -> Bool in
            guard generation == self.inputGeneration else { return false }
            self.encoder = newEncoder
            self.framePacer.reset()
            self.videoBudget = budget
            self.currentBitrateKbps = initialBitrate
            self.interaction.changeStream(stream)
            self.capturedFrames = 0
            self.encodedFrames = 0
            self.latestEncodedCaptureUs = 0
            self.admission.begin(stream)
            return true
        }) else { return }
        do {
            try await capture.start(
                target: target, sourceRect: sourceRect, width: width, height: height,
                fps: withLock { self.captureFPS }, capturesAudio: wantsAudio,
                onFrame: frameCallback, onAudioPCM: audioCallback,
                onUnavailable: { [weak self] in
                    guard let self else { return }
                    let reason: WindowRefusal = self.withLock { self.admission.ready ? .unavailable : .firstFrame }
                    self.revokeCapture(stream, reason: reason)
                }
            )
        } catch CaptureEngineError.unavailableContent {
            let target = withLock { self.canvasTarget }
            revokeCapture(stream, reason: target?.currentRefusal() ?? .missingSource)
        } catch {
            withLock {
                if self.interaction.stream == stream { self.interaction.changeStream(0) }
            }
        }
    }

    // MARK: - Stage Snapshot & Real-Time Background Watchers (Auto-Follow, Option-A Popups, Focus, Clipboard)

    public func pushStageSnapshot() async {
        await publishStage(semantic.listWindows())
    }

    private func publishStage(_ windows: [SemanticWindowInfo]) async {
        let apps = await semantic.listRunningAndInstalledApps(limit: 20)
        let activeID = withLock({ self.activeWindowID }) ?? 0

        let summaries = windows.map {
            FfiWindowSummary(
                windowId: UInt32($0.windowID),
                pid: $0.pid,
                appName: $0.appName,
                bundleId: $0.bundleID,
                title: $0.title,
                width: UInt32($0.frame.width),
                height: UInt32($0.frame.height),
                minWidth: UInt32($0.minSize.width),
                minHeight: UInt32($0.minSize.height),
                isFocused: $0.isFocused,
                thumbnailWebp: semantic.appIconPNG(bundleID: $0.bundleID, pixelSize: 96)
            )
        }
        let dockApps = apps.map {
            FfiDockApp(
                appName: $0.appName,
                bundleId: $0.bundleID,
                isRunning: $0.isRunning,
                iconPng: semantic.appIconPNG(bundleID: $0.bundleID, pixelSize: 88)
            )
        }
        sendSemantic(.stageSnapshot(
            windows: summaries,
            dockApps: dockApps,
            activeWindowId: UInt32(activeID)
        ))
    }

    private func startBackgroundWatchers() {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            var tickCount = 0
            var siblingDelay = SiblingWindowDelay()
            while !Task.isCancelled {
                guard let self else { return }
                tickCount &+= 1

                let (target, stream, generation, mayFollow) = self.withLock {
                    (self.videoPaused || self.isActivatingWindow || !self.admission.allows(self.interaction.stream)
                        ? nil : self.canvasTarget, self.interaction.stream, self.servingGeneration,
                     ProcessInfo.processInfo.systemUptime <= self.followUntil)
                }

                if let target {
                    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    if front != target.pid {
                        siblingDelay.reset()
                        // Never open an unrelated foreground application just
                        // because someone changed desktops on the Mac.
                        if mayFollow, let front, front != ProcessInfo.processInfo.processIdentifier,
                           let next = await self.semantic.listWindows().first(where: { $0.isFocused && $0.pid == front }) {
                            self.inputEvents.continuation.yield((generation, .automaticWindow(target.window, stream, next)))
                        } else {
                            self.revokeCapture(stream, reason: target.currentRefusal() ?? .moved)
                        }
                    } else if let reason = target.currentRefusal() {
                        siblingDelay.reset()
                        self.revokeCapture(stream, reason: reason)
                    } else {
                        await self.updatePopup(window: target.window, pid: target.pid)
                        if self.withLock({ self.interaction.stream == stream && self.popupCrop == nil
                            && !self.changingPopupCrop && self.lastPopupSignature == nil }) {
                            if !SemanticInspector.frontWindowMatches(pid: target.pid, id: target.window) {
                                self.withLock { if self.interaction.stream == stream { self.verifiedGesture = nil } }
                                if siblingDelay.isPersistent(stream: stream, now: ProcessInfo.processInfo.systemUptime) {
                                    if mayFollow, let next = await self.semantic.listWindows().first(where: {
                                        $0.isFocused && $0.pid == target.pid && $0.windowID != target.window
                                    }) {
                                        self.inputEvents.continuation.yield((generation, .automaticWindow(target.window, stream, next)))
                                    } else {
                                        self.revokeCapture(stream, reason: .moved)
                                    }
                                }
                            } else {
                                siblingDelay.reset()
                                if tickCount % 6 == 0 {
                                    await self.recheckActiveWindowLayout(requireConfirmation: true)
                                }
                            }
                        } else {
                            siblingDelay.reset()
                        }
                    }
                } else {
                    siblingDelay.reset()
                }

                // 5. Sync Mac -> Phone clipboard (Text + compressed Image <= 3.5 MB) when changed externally.
                if let permit = self.withLock({ self.clipboard.permit }) {
                    let clipUpdate: (String, Data, UInt64)? = await MainActor.run {
                        guard self.withLock({ self.clipboard.permit == permit }) else { return nil }
                        let pb = NSPasteboard.general
                        let count = pb.changeCount
                        guard self.withLock({ self.clipboard.shouldRead(count, under: permit) }) else { return nil }
                        // Skip pairing codes and other concealed items before reading any payload.
                        guard pb.types?.contains(Self.concealedPasteboardType) == false else { return nil }
                        if let text = pb.string(forType: .string), pb.changeCount == count, !text.isEmpty,
                           let data = text.data(using: .utf8), data.count <= 2_000_000 {
                            let hash = Self.fnv1a64(data)
                            if hash == self.withLock({ self.lastInjectedClipboardHash }) { return nil }
                            return ("text/plain", data, hash)
                        }
                        if let (mime, imgData) = Self.extractCompressedPasteboardImage(from: pb), pb.changeCount == count {
                            let hash = Self.fnv1a64(imgData)
                            if hash == self.withLock({ self.lastInjectedClipboardHash }) { return nil }
                            return (mime, imgData, hash)
                        }
                        return nil
                    }
                    if let (mime, data, hash) = clipUpdate,
                       let host = self.withLock({ self.clipboard.permit == permit ? self.ffiHost : nil }) {
                        try? host.sendClipboardUpdate(sessionId: permit.session, mimeType: mime, data: data, contentHash: hash)
                    }
                }

                // Faster, small progress beacons only during active video.
                let streaming = self.withLock { !self.videoPaused && self.admission.ready }
                if tickCount % (streaming ? 3 : 10) == 0 { await self.sendSessionStatus() }
                if tickCount % 10 == 0 { self.emitTelemetry() }

                try? await Task.sleep(nanoseconds: 180_000_000)
            }
        }
    }

    private func cleanupActiveSession() async {
        invalidateTransientActions()
        withLock { self.popupCrop = nil }
        monitorTask?.cancel()
        monitorTask = nil
        withLock {
            self.layoutRecheckTask?.cancel()
            self.layoutRecheckTask = nil
        }
        await capture.stop()
        drainEncoder()
        withLock {
            self.ptyService?.stop()
            self.tapCheck?.cancel()
            self.customLayout = nil
            self.scrollCalibration = nil
            self.acceptedScrollCuts = []
            self.layoutID = 0
            self.activeWindowID = nil
            self.activeWindowPID = nil
            self.activePanes = []
            self.activeWindowFrame = .zero
            self.lastPopupSignature = nil
            self.audioEnabled = false
            self.activeLayoutLabel = "Idle"
        }
        await semantic.restoreAdjustedWindows()
    }

    private func sendSessionStatus(curtainRevision: UInt64? = nil, warning: String = "") async {
        let (generation, audio, host, stream, latest, captured, encoded, held) = withLock {
            let active = !self.videoPaused && self.admission.allows(self.interaction.stream)
            return (self.inputGeneration, self.audioEnabled, self.ffiHost,
                    active ? self.interaction.stream : 0, active ? self.latestEncodedCaptureUs : 0,
                    active ? self.capturedFrames : 0, active ? self.encodedFrames : 0, active && self.sourceHeld)
        }
        let pathInfo = host?.connectionPathInfo()
        withLock {
            guard stream != 0, stream == self.interaction.stream, let pathInfo else { return }
            self.videoBudget.pathKind = pathInfo.pathKind
            self.videoBudget.rttMs = pathInfo.rttMs
        }
        guard let enabled = withLock({ () -> Bool? in
            guard !self.pathUpdates.stopped, self.inputGeneration == generation,
                  self.connectedPeerID != nil,
                  curtainRevision == nil || curtainRevision == self.curtain.revision else { return nil }
            return self.curtain.enabled
        }) else { return }
        sendControl(.sessionStatus(
            path: pathInfo?.pathKind ?? 0,
            rttMs: pathInfo?.rttMs ?? 0,
            screenLocked: false,
            curtainEnabled: enabled,
            audioEnabled: audio,
            warning: warning.isEmpty && held ? "capture_stalled" : warning,
            videoStreamId: stream, latestCaptureUs: latest, capturedFrames: captured,
            encodedFrames: encoded, writtenFrames: 0, skippedFrames: 0
        ))
    }

    private func sendControl(_ event: FfiControlEvent) {
        guard let host = withLock({ self.ffiHost }) else { return }
        try? host.sendControlEvent(event: event)
    }

    private func sendSemantic(_ event: FfiSemanticEvent) {
        guard let host = withLock({ self.ffiHost }) else { return }
        try? host.sendSemanticEvent(event: event)
    }

    /// Refresh relay readiness while the Network settings tab is visible.
    /// Active sessions already publish a periodic snapshot.
    public func refreshIdleNetwork() {
        if withLock({ self.ffiHost != nil && self.connectedPeerID == nil }) { emitTelemetry() }
    }

    private func emitTelemetry() {
        let (host, generation) = withLock { (self.ffiHost, self.inputGeneration) }
        let pathInfo = host?.connectionPathInfo()
        let snap = withLock { () -> HostTelemetrySnapshot? in
            guard self.inputGeneration == generation, self.ffiHost === host else { return nil }
            return HostTelemetrySnapshot(
                connectedDevice: self.connectedDevice,
                connectedPeerID: self.connectedPeerID,
                sessionID: self.mediaSessionID,
                curtainFailed: self.curtain.failed,
                activeWindowTitle: self.activeWindowTitle.isEmpty ? nil : self.activeWindowTitle,
                activeLayoutMode: self.activeLayoutLabel,
                network: HostNetwork(system: self.systemNetwork,
                                     pathKind: self.connectedPeerID == nil ? 0 : (pathInfo?.pathKind ?? 0),
                                     rttMs: pathInfo?.rttMs ?? 0, relayOnline: pathInfo?.relayOnline ?? false,
                                     routeRevision: pathInfo?.routeRevision ?? 0,
                                     sentPackets: pathInfo?.sentPackets ?? 0, receivedPackets: pathInfo?.receivedPackets ?? 0),
                targetBitrateKbps: self.currentBitrateKbps,
                curtainEnabled: self.curtain.enabled,
                audioEnabled: self.audioEnabled,
                isStreaming: self.encoder != nil
            )
        }
        if let snap { onTelemetryChange(snap) }
    }

    /// Converts AppKit `NSScreen.visibleFrame` (bottom-left origin) into Quartz/AX global screen coordinates (top-left origin).
    private static func quartzVisibleFrame(for displayID: CGDirectDisplayID) async -> CGRect? {
        await MainActor.run {
            let primaryH = CGDisplayBounds(CGMainDisplayID()).height
            if let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
            }) {
                let vf = screen.visibleFrame
                return CGRect(
                    x: vf.minX,
                    y: primaryH - vf.maxY,
                    width: vf.width,
                    height: vf.height
                )
            }
            return nil // A display change must not trigger a guessed resize.
        }
    }

    private static func displayContaining(rect: CGRect) -> CGDirectDisplayID {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        guard displayCount > 0 else { return CGMainDisplayID() }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &displays, &displayCount)

        var bestID = CGMainDisplayID()
        var bestArea: CGFloat = -1
        for d in displays {
            let inter = CGDisplayBounds(d).intersection(rect)
            if !inter.isNull && !inter.isEmpty {
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    bestID = d
                }
            }
        }
        return bestID
    }

    private static func convertMenuNode(_ n: SemanticMenuNode) -> FfiMenuItemNode {
        FfiMenuItemNode(
            nodeId: n.nodeID,
            title: n.title,
            shortcut: n.shortcut,
            enabled: n.enabled,
            isSeparator: n.isSeparator,
            children: n.children.map(convertMenuNode), checked: n.checked
        )
    }

    @MainActor
    private static func extractCompressedPasteboardImage(from pb: NSPasteboard) -> (String, Data)? {
        guard let image = NSImage(pasteboard: pb) else { return nil }
        var proposed = CGRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else { return nil }

        // Cap longest edge at 1920px so Retina desktop screenshots transfer swiftly over 5G
        let maxDim: CGFloat = 1920
        let w = CGFloat(cg.width)
        let h = CGFloat(cg.height)
        let scale = min(1.0, maxDim / max(1, max(w, h)))
        let targetW = max(1, Int((w * scale).rounded()))
        let targetH = max(1, Int((h * scale).rounded()))

        let rep: NSBitmapImageRep
        if scale < 0.99,
           let ctx = CGContext(
               data: nil,
               width: targetW,
               height: targetH,
               bitsPerComponent: 8,
               bytesPerRow: 0,
               space: CGColorSpaceCreateDeviceRGB(),
               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
           ) {
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            guard let scaled = ctx.makeImage() else { return nil }
            rep = NSBitmapImageRep(cgImage: scaled)
        } else {
            rep = NSBitmapImageRep(cgImage: cg)
        }

        // Prefer lossless PNG for crisp UI screenshots under 900 KB, else compact high-quality JPEG <= 3.5 MB
        if let png = rep.representation(using: .png, properties: [:]), png.count <= 900_000 {
            return ("image/png", png)
        }
        if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]),
           jpeg.count <= 3_500_000 {
            return ("image/jpeg", jpeg)
        }
        if let smaller = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.62]),
           smaller.count <= 3_500_000 {
            return ("image/jpeg", smaller)
        }
        return nil
    }

    private static func fnv1a64(_ data: Data) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for b in data {
            hash ^= UInt64(b)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
