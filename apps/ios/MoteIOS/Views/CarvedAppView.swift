import SwiftUI

#if os(iOS)
private struct CarvedTouchRipple: Identifiable {
    let id = UUID()
    let point: CGPoint
    let isRightClick: Bool
}

/// One live canvas for the window, its regions and the precision loupe.
public struct CarvedAppView: View {
    @ObservedObject var session: MoteClientSession

    @State private var showControls = false
    @State private var diagnosticsAfterControls = false
    @State private var cameraOwner: WindowMemory.Viewport?
    @State private var cameraCenter: CGPoint = CGPoint(x: 0.5, y: 0.5)
    @State private var showPaneMap = false
    @State private var offerDetail = false
    @State private var touchingCanvas = false
    @State private var showDiagnostics = false
    @State private var showWaitIndicator = false
    @State private var waitingForVideo = false
    @State private var reportedEarlyTouch = false
    @State private var cameraZoom: CGFloat = 1.0
    @State private var zoomBeforeOverview: WindowMemory.Camera?
    @State private var cameraBeforeInput: (center: CGPoint, zoom: CGFloat)?
    @State private var inputCanvas: CGSize?
    @State private var expandedCanvas: CGSize?
    @State private var manualCameraDuringInput = false
    @State private var precisionPointerNorm: CGPoint? = nil
    @State private var ripples: [CarvedTouchRipple] = []

    @Environment(\.accessibilityReduceMotion) private var reduceGestureMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    @State private var gestureGeneration = 0
    @State private var edgeBackOffset: CGFloat = 0
    @State private var backTask: Task<Void, Never>?
    @State private var inertiaTask: Task<Void, Never>?
    @State private var scroll: CanvasScroll?
    @State private var isNativeRailPresented: Bool = false
    @State private var isWindowSwitcherPresented = false

    public init(session: MoteClientSession) {
        self.session = session
    }

    private var activeSummary: FfiWindowSummary? {
        session.activeWindowSummary
    }

    private var appTitle: String {
        activeSummary?.appName ?? session.connectedHostName
    }

    private var isReconnecting: Bool {
        if case .reconnecting = session.connectionState { return true }
        return false
    }

    private var inputPaused: Bool {
        isReconnecting || session.videoStalled || session.verifyingRoute
    }

    private var coverage: CGRect {
        if let rect = session.layoutMeta?.geometry?.coverage {
            let video = CGRect(x: CGFloat(rect.x), y: CGFloat(rect.y), width: CGFloat(rect.width), height: CGFloat(rect.height))
            return session.videoRegion.coverage(in: video)
        }
        if let meta = session.layoutMeta, meta.frameWidth > 0, meta.frameHeight > 0 {
            return CGRect(x: 0, y: 0, width: CGFloat(meta.frameWidth), height: CGFloat(meta.frameHeight))
        }
        return CGRect(origin: .zero, size: session.videoPixelSize)
    }

    private var detailCandidate: UInt64? {
        guard !touchingCanvas, scroll == nil, inertiaTask == nil, backTask == nil,
              !showPaneMap, session.canSendCanvasInput, !session.isInputBarPresented, inputCanvas == nil,
              scenePhase == .active, let meta = session.layoutMeta, !meta.popupView, session.actionMenu == nil,
              meta.activeMode == WindowMemory.entireWindow, meta.panes.indices.contains(session.activePaneIndex)
        else { return nil }
        let region = session.videoRegion.rect
        let pixels = CGSize(width: region.width * session.videoPixelSize.width,
                            height: region.height * session.videoPixelSize.height)
        return ReadingDetail.useful(points: coverage.size, sampledPixels: pixels, zoom: cameraZoom)
            ? session.viewRevision : nil
    }

    private var sourceAspect: CGFloat { coverage.width / max(1, coverage.height) }

    private func projection(_ frame: CGRect) -> WindowViewport {
        // onChange runs after the first body for a restored window. Do not
        // submit the outgoing camera with the new pane's revision.
        let camera = cameraOwner == session.activeViewport
            ? WindowMemory.Camera(center: cameraCenter, zoom: cameraZoom)
            : session.restoredCamera()
        return WindowViewport(coverage: coverage, canvas: frame, center: camera.center, zoom: camera.zoom)
    }

    private func visibleRect(for size: CGSize) -> CGRect {
        projection(CGRect(origin: .zero, size: size)).visible
    }

    private func viewPointToMacNorm(_ point: CGPoint, frameRect: CGRect) -> CGPoint? {
        projection(frameRect).streamPoint(point)
    }

    private func macNormToViewPoint(_ point: CGPoint, frameRect: CGRect) -> CGPoint {
        projection(frameRect).canvasPoint(point)
    }

    public var body: some View {
        Group {
            if let layout = session.editorLayout {
                PaneLayoutEditor(session: session, initial: layout,
                                 onCancel: { session.cancelLayoutEdit() },
                                 onSave: { session.saveLayout(edges: $0, splits: $1, preferred: $2) },
                                 onReset: { session.saveLayout(reset: true) })
                    .disabled(session.savingLayout)
                    .overlay { if session.savingLayout { ProgressView().padding().background(.regularMaterial, in: Circle()) } }
            } else {
                workspace
            }
        }
        .alert(L10n.adjustLayout, isPresented: Binding(
            get: { session.layoutWarning != nil },
            set: { if !$0 { session.layoutWarning = nil } }
        )) {
            Button(L10n.dismiss, role: .cancel) { session.layoutWarning = nil }
        } message: {
            Text(session.layoutWarning ?? "")
        }
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            nativeHeaderRow
                .disabled(session.collapsedPopup != nil)

            if let popup = session.collapsedPopup {
                HStack {
                    Button {
                        session.reopenPopup(popup)
                    } label: {
                        Label(popup.kind == .context ? L10n.t("查看 Mac 菜单", "Show Mac Menu")
                              : L10n.t("处理 Mac 对话框", "Show Mac Dialog"), systemImage: "macwindow")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if popup.kind == .context {
                        Button(L10n.t("关闭菜单", "Close Menu")) { session.chooseCommand(0, in: popup) }
                    }
                    Button(L10n.tabApps) { session.leaveCarvedWindow() }
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(.bar)
            }

            // Non-blocking reconnecting ribbon during Wi-Fi <-> 5G transition
            if isReconnecting {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(L10n.reconnecting)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.11))
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            // Keep the drawable stable. The shader fits the image without clipping window controls.
            GeometryReader { geo in
                // Keep the same pixels under the finger while UIKit removes
                // its keyboard. Both Metal and hit testing use this exact size.
                let size = KeyboardCanvas.size(available: geo.size, editing: session.isInputBarPresented,
                                               previous: inputCanvas)
                let frameRect = CGRect(origin: .zero, size: size)
                let vis = visibleRect(for: frameRect.size)
                let awaitingCapture = session.isAwaitingFirstFrame || session.awaitingPaneRestore
                    || (session.layoutMeta == nil && !isReconnecting)

                ZStack {
                    MoteUI.canvas
                    MetalVideoCanvas(renderer: session.renderer, visibleRect: vis,
                                     region: session.videoRegion, revision: session.viewRevision, canvas: size)
                        .frame(width: size.width, height: size.height)

                    CanvasGestures(stopMomentum: stopMomentum, touching: { touchingCanvas = $0 },
                                   target: { bounds in canvasTarget(size, bounds: bounds) },
                                   earlyTouch: { session.explainEarlyTouch() }) { event in
                        handleGesture(event, in: size)
                    }
                    .id(gestureGeneration)
                    .allowsHitTesting(session.canSendCanvasInput && session.actionMenu == nil && backTask == nil)
                    .onChange(of: session.layoutMeta?.streamID) {
                        cancelCanvasGestures()
                        isNativeRailPresented = false
                    }
                    .onChange(of: session.viewRevision) { cancelCanvasGestures() }
                    .onChange(of: size) { cancelCanvasGestures() }
                    .onChange(of: session.isInputBarPresented) { cancelCanvasGestures() }
                    .onChange(of: session.activeWindowID) { cancelCanvasGestures() }
                    .onChange(of: isReconnecting) { cancelCanvasGestures() }
                    .onChange(of: session.videoStalled) { cancelCanvasGestures() }
                    .onChange(of: session.verifyingRoute) { cancelCanvasGestures() }
                    .onChange(of: scenePhase) { cancelCanvasGestures() }
                    .onDisappear { cancelCanvasGestures() }

                    // Only keep a same-window pane visible. Cross-window changes
                    // cover the previous document immediately, even on fast switches.
                    if (session.videoStalled || session.verifyingRoute) && !awaitingCapture {
                        MoteUI.navy.opacity(0.22)
                        Label(session.verifyingRoute ? L10n.t("正在确认网络和画面", "Checking connection and video")
                                                     : L10n.t("画面更新中，已暂停操作", "Video delayed. Input paused."),
                              systemImage: "clock")
                            .font(.callout.weight(.semibold)).foregroundStyle(MoteUI.ink)
                            .padding(18).background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 22))
                    }
                    if awaitingCapture {
                        ZStack {
                            if !session.holdingPane {
                                MoteUI.surface
                                VStack(spacing: 18) {
                                    if let summary = activeSummary { MoteWindowIcon(window: summary, size: 60) }
                                    Text(waitingForVideo
                                         ? L10n.t("正在等待 Mac 响应…", "Waiting for Mac…")
                                         : L10n.t("正在打开\(appTitle)…", "Opening \(appTitle)…"))
                                        .font(.callout.weight(.semibold)).foregroundStyle(MoteUI.secondary)
                                    Button(L10n.cancel) { session.leaveCarvedWindow() }
                                        .frame(minWidth: 66, minHeight: 44).tint(MoteUI.blue)
                                }
                            } else if showWaitIndicator {
                                ProgressView(waitingForVideo ? L10n.t("正在恢复画面…", "Restoring video…")
                                                           : L10n.t("正在切换…", "Switching…"))
                                    .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in
                            // Own the entire contact, including a lift after the
                            // new pane appears. Never forward or replay it.
                            guard !reportedEarlyTouch, session.holdingPane else { return }
                            reportedEarlyTouch = true
                            session.explainEarlyTouch()
                        })
                        .transition(.identity)
                        .task {
                            showWaitIndicator = false
                            waitingForVideo = false
                            try? await Task.sleep(for: .milliseconds(200))
                            guard !Task.isCancelled else { return }
                            showWaitIndicator = true
                            try? await Task.sleep(for: .milliseconds(1300))
                            guard !Task.isCancelled else { return }
                            waitingForVideo = true
                        }
                        .onDisappear { showWaitIndicator = false; waitingForVideo = false; reportedEarlyTouch = false }
                    }

                    // Crisp tactile expanding ripple rings
                    ForEach(ripples) { ripple in
                        Circle()
                            .strokeBorder(ripple.isRightClick ? Color.orange : Color.accentColor, lineWidth: 2)
                            .background(Circle().fill((ripple.isRightClick ? Color.orange : Color.accentColor).opacity(0.14)))
                            .frame(width: 34, height: 34)
                            .position(ripple.point)
                            .allowsHitTesting(false)
                            .transition(.scale(scale: 0.38).combined(with: .opacity))
                    }

                    // Long-press precision hover reticle
                    if let ptr = precisionPointerNorm {
                        let screenPt = macNormToViewPoint(ptr, frameRect: frameRect)
                        let loupe = CanvasLoupe(target: ptr, screen: screenPt, canvas: size,
                                                frame: frameRect.size, visible: vis.size)
                        MetalVideoCanvas(renderer: session.renderer, visibleRect: loupe.viewport,
                                         region: session.videoRegion, revision: session.viewRevision, reportsPresentation: false)
                            .frame(width: loupe.diameter, height: loupe.diameter)
                            .background(Color(.secondarySystemBackground))
                            .clipShape(Circle())
                            .overlay {
                                Circle().strokeBorder(.background, lineWidth: 3)
                                Circle().stroke(.white, lineWidth: 1.5)
                                    .frame(width: 10, height: 10)
                                    .shadow(color: .black, radius: 1)
                            }
                            .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                            .position(loupe.center)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        ZStack {
                            Circle()
                                .strokeBorder(Color.accentColor, lineWidth: 2.5)
                                .background(Circle().fill(Color.accentColor.opacity(0.12)))
                                .frame(width: 28, height: 28)
                            Circle()
                                .fill(Color.white)
                                .shadow(color: .black.opacity(0.3), radius: 2)
                                .frame(width: 6, height: 6)
                        }
                        .position(screenPt)
                        .allowsHitTesting(false)
                    }

                    canvasTools(size: size, visible: vis)
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .onChange(of: session.focusedTapID) { _, id in
                    guard id != 0 else { return }
                    manualCameraDuringInput = false
                    frameInput(in: size)
                }
                .onChange(of: session.focusInput.caretRectNorm) { _, caret in
                    guard let caret, session.isInputBarPresented, session.focusedTapID != 0,
                          !manualCameraDuringInput, !session.focusInput.isSecure else { return }
                    let visible = visibleRect(for: size)
                    if let center = CaretFraming.center(for: caret, visible: visible) {
                        cameraCenter = center
                    }
                }
                .onChange(of: geo.size, initial: true) { _, newSize in
                    if session.isInputBarPresented {
                        inputCanvas = newSize
                        frameInput(in: newSize)
                    } else if let inputCanvas {
                        if newSize.width != inputCanvas.width { finishKeyboardDismissal() }
                    } else {
                        expandedCanvas = newSize
                    }
                }
                // UIKit advertises the final bounds before the keyboard has
                // physically left. Ignore transient geometry, then let Metal
                // prepare the expanded frame while dismissal is still in flight.
                .task(id: !session.isInputBarPresented && inputCanvas.map {
                    KeyboardCanvas.restored(available: geo.size, before: expandedCanvas, typing: $0)
                } == true) {
                    guard !session.isInputBarPresented, let inputCanvas,
                          KeyboardCanvas.restored(available: geo.size, before: expandedCanvas, typing: inputCanvas)
                    else { return }
                    try? await Task.sleep(for: .milliseconds(160))
                    if !Task.isCancelled { finishKeyboardDismissal() }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                    finishKeyboardDismissal()
                }
                .task(id: session.isInputBarPresented) {
                    guard !session.isInputBarPresented else { inputCanvas = geo.size; return }
                    // External keyboards and an interrupted dismissal may not
                    // post a hide notification. Never retain an old size.
                    guard inputCanvas != nil else { return }
                    try? await Task.sleep(for: .milliseconds(420))
                    if !Task.isCancelled { finishKeyboardDismissal() }
                }
            }

            // These controls are siblings of the drawable. They never become Mac coordinates.
            if session.isInputBarPresented {
                NativeInputBar(session: session)
                    // Tear down the responder with the bar. A second spring
                    // delays keyboard dismissal and leaves an intermediate
                    // canvas size while the display catches up.
                    .transition(.identity)
            } else if let meta = session.layoutMeta, !meta.popupView, hasRegions(meta) {
                // Reserve both rows before the first draw, including a saved
                // sub-pane. Revealing the ribbon must not resize the canvas.
                columnSwitcherRows(meta: meta)
                    .opacity(openingWindow ? 0 : 1)
                    .allowsHitTesting(!openingWindow)
                    .accessibilityHidden(openingWindow)
            }
        }
        .background(MoteUI.surface.ignoresSafeArea())
        // True 1:1 finger-tracking interactive left-edge swipe-back!
        .offset(x: edgeBackOffset)
        .shadow(color: edgeBackOffset > 2 ? Color.black.opacity(0.18) : .clear, radius: 18, x: -6)
        .animation(.easeInOut(duration: 0.2), value: isReconnecting)
        .onChange(of: session.activeViewport, initial: true) { _, _ in
            inputCanvas = nil
            cameraBeforeInput = nil
            manualCameraDuringInput = false
            zoomBeforeOverview = nil
            let camera = session.restoredCamera()
            cameraOwner = session.activeViewport
            cameraZoom = camera.zoom
            cameraCenter = camera.center
        }
        .task(id: detailCandidate) {
            offerDetail = false
            guard let revision = detailCandidate else { return }
            try? await Task.sleep(for: .milliseconds(850))
            if !Task.isCancelled, detailCandidate == revision { offerDetail = true }
        }
        .onChange(of: session.layoutMeta) { old, new in
            if old != new { showPaneMap = false }
        }
        .onChange(of: session.canNavigatePanes) { if !session.canNavigatePanes { showPaneMap = false } }
        .sheet(isPresented: $showPaneMap) {
            if let meta = session.layoutMeta {
                PaneNavigator(layout: meta, selected: session.activePaneIndex) { index in
                    showPaneMap = false
                    guard session.layoutMeta == meta, session.canNavigatePanes else { return }
                    if index == meta.overviewIndex { fitOverview(meta) }
                    else { session.selectPane(index) }
                }
            }
        }
        .sheet(isPresented: $isWindowSwitcherPresented) {
            WindowSwitcher(session: session)
        }
        .sheet(isPresented: $showControls, onDismiss: {
            if diagnosticsAfterControls {
                diagnosticsAfterControls = false
                showDiagnostics = true
            }
        }) {
            WindowControlsSheet(session: session, zoom: cameraZoom, fit: fitCurrentView,
                                step: stepZoom, edit: beginEditingLayout,
                                diagnostics: { diagnosticsAfterControls = true })
        }
        .fullScreenCover(isPresented: $showDiagnostics) {
            StreamDiagnosticsView(session: session)
        }
        .sheet(isPresented: $isNativeRailPresented) {
            nativeRailSheet
        }
        .modifier(ActionMenuPresenter(session: session,
                                      blocked: showControls || showPaneMap || isWindowSwitcherPresented || showDiagnostics || isNativeRailPresented
                                          || session.layoutWarning != nil || scenePhase != .active))
        .onChange(of: session.actionMenu?.id) { _, menu in
            if menu != nil { showControls = false; cancelCanvasGestures() }
        }
    }

    private func finishKeyboardDismissal() {
        guard !session.isInputBarPresented, inputCanvas != nil else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            inputCanvas = nil
            if let original = cameraBeforeInput, !manualCameraDuringInput {
                cameraCenter = original.center
                cameraZoom = original.zoom
            } else if manualCameraDuringInput, session.canSendCanvasInput {
                session.rememberCamera(center: cameraCenter, zoom: cameraZoom)
            }
            cameraBeforeInput = nil
            manualCameraDuringInput = false
        }
    }

    private func frameInput(in size: CGSize) {
        guard session.isInputBarPresented, session.focusInput.isEditable,
              !manualCameraDuringInput, size.width > 40, size.height > 40 else { return }
        let caret = session.focusInput.caretRectNorm
        if cameraBeforeInput == nil { cameraBeforeInput = (cameraCenter, cameraZoom) }
        let point = caret.map { CGPoint(x: $0.midX, y: $0.midY) } ?? session.lastTapPoint
        let framing = InputFraming(rect: caret ?? session.focusInput.inputRectNorm, tap: point,
                                   aspect: sourceAspect, canvas: size, previous: cameraBeforeInput?.zoom ?? 1)
        cameraCenter = framing.center
        cameraZoom = framing.zoom
    }

    private var backTitle: String {
        guard !inputPaused, let meta = session.layoutMeta, let index = session.backPane else { return L10n.tabApps }
        if index == meta.overviewIndex {
            return meta.geometry == nil ? L10n.t("内容区", "Content") : L10n.fullPane
        }
        guard meta.panes.indices.contains(index) else { return L10n.tabApps }
        return meta.paneName(index, includingParent: true)
    }

    private var documentTitle: String {
        activeSummary?.moteTitle ?? appTitle
    }

    private var openingWindow: Bool {
        !session.holdingPane && !isReconnecting &&
            (session.layoutMeta == nil || session.isAwaitingFirstFrame || session.awaitingPaneRestore)
    }

    private func headerIcon(_ icon: String) -> some View {
        Image(systemName: icon).font(.system(size: 18, weight: .medium))
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }

    private var nativeHeaderRow: some View {
        HStack(spacing: 3) {
            Button {
                cancelCanvasGestures()
                // Paused video cannot honor a remote pane change. Back still
                // leaves locally, subject to the normal composition guard.
                if inputPaused || !session.goBackInWindow() {
                    MoteHaptics.soft()
                    session.leaveCarvedWindow()
                }
            } label: {
                headerIcon("chevron.left").foregroundStyle(MoteUI.blue)
            }
            .accessibilityLabel(L10n.t("返回", "Back to ") + backTitle)
            .contextMenu {
                Button(L10n.t("返回应用列表", "Back to Apps")) { session.leaveCarvedWindow() }
            }

            Button {
                guard session.allowLeavingInput() else { return }
                cancelCanvasGestures()
                MoteHaptics.selection()
                isWindowSwitcherPresented = true
            } label: {
                HStack(spacing: 9) {
                    Text(documentTitle).font(.callout.weight(.semibold)).lineLimit(1)
                    if !openingWindow {
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(MoteUI.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: openingWindow ? .center : .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(documentTitle + ", " + L10n.switchWindow)
            .accessibilityIdentifier("workspace.switchWindow")
            .disabled(!session.canSwitchDocument || session.windows.isEmpty)

            if openingWindow {
                Color.clear.frame(width: 44, height: 44)
            } else {
                if let meta = session.layoutMeta, !meta.popupView, !hasRegions(meta) {
                    overviewButton(meta, compact: true)
                }
                Button {
                    guard session.allowLeavingInput() else { return }
                    cancelCanvasGestures()
                    showControls = true
                } label: {
                    headerIcon("rectangle.split.3x1")
                        .foregroundStyle(session.layoutMeta?.hasCustomLayout == true ? MoteUI.blue : MoteUI.ink)
                }
                .accessibilityLabel(L10n.layoutControls)
                .disabled(!session.canSendCanvasInput)

                Button {
                    guard session.allowLeavingInput() else { return }
                    MoteHaptics.soft()
                    session.isInputBarPresented.toggle()
                } label: {
                    headerIcon(session.isInputBarPresented ? "keyboard.fill" : "keyboard")
                        .foregroundStyle(session.isInputBarPresented ? MoteUI.blue : MoteUI.ink)
                }
                .disabled(!session.canSendCanvasInput)
                .accessibilityLabel(L10n.t("切换键盘", "Toggle Keyboard"))
                Button {
                    guard session.allowLeavingInput() else { return }
                    session.openActionDrawer()
                } label: { headerIcon("ellipsis") }
                .disabled(!session.canSendCanvasInput || session.layoutMeta?.popupView == true)
                .accessibilityLabel(L10n.macMenus)
            }
        }
        .buttonStyle(MoteTactileButtonStyle())
        .foregroundStyle(MoteUI.ink)
        .disabled(session.choosingCandidate)
        .opacity(session.choosingCandidate ? 0.5 : 1)
        .padding(.horizontal, 5).frame(minHeight: 53)
        .background(MoteUI.surface)
        .overlay(alignment: .bottom) { MoteUI.line.frame(height: 0.5) }
    }

    private func beginEditingLayout() {
        guard session.canSendCanvasInput, session.allowLeavingInput() else { return }
        cameraBeforeInput = nil
        manualCameraDuringInput = false
        cameraZoom = 1
        cameraCenter = CGPoint(x: 0.5, y: 0.5)
        session.beginLayoutEdit()
    }

    private func hasRegions(_ meta: FfiWindowLayoutMetaState) -> Bool {
        meta.panes.count > 1 || meta.railActions.contains { $0.group == "rail" || $0.group == "tab" }
    }

    private func stepZoom(by scale: CGFloat) {
        cancelCanvasGestures()
        if scale < 1 && cameraZoom * scale <= 1 {
            fitCurrentView()
            return
        }
        zoomBeforeOverview = nil
        manualCameraDuringInput = session.isInputBarPresented || inputCanvas != nil
        cameraZoom = min(4.5, max(1, cameraZoom * scale))
        session.rememberCamera(center: cameraCenter, zoom: cameraZoom)
    }

    private func fitCurrentView() {
        cancelCanvasGestures()
        MoteHaptics.soft()
        if !session.isInputBarPresented && cameraZoom > 1 && session.activePaneIndex == session.layoutMeta?.overviewIndex {
            zoomBeforeOverview = .init(center: cameraCenter, zoom: cameraZoom)
        }
        manualCameraDuringInput = session.isInputBarPresented || inputCanvas != nil
        cameraZoom = 1
        cameraCenter = CGPoint(x: 0.5, y: 0.5)
        session.rememberCamera(center: cameraCenter, zoom: cameraZoom)
    }

    private func paneTitle(_ title: String, selected: Bool) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(selected ? MoteUI.blue : MoteUI.ink)
            .background(selected ? MoteUI.blueSoft : Color.clear, in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Explicit full window always fits, whether invoked from the ribbon,
    /// single-pane header or map. Returning to a previous view is separate.
    private func fitOverview(_ meta: FfiWindowLayoutMetaState) {
        guard !inputPaused, session.layoutMeta == meta, session.canNavigatePanes,
              session.allowLeavingInput() else { return }
        if session.activePaneIndex == meta.overviewIndex && !session.awaitingPaneRestore {
            fitCurrentView()
        } else {
            cancelCanvasGestures()
            session.showOverview()
        }
    }

    private func overviewButton(_ meta: FfiWindowLayoutMetaState, compact: Bool) -> some View {
        let selected = session.activePaneIndex == meta.overviewIndex
        let title = meta.geometry != nil ? L10n.fullPane : L10n.t("内容区", "Content")
        let previous = session.previousRegion
        let canReturn = selected && cameraZoom <= 1 && (zoomBeforeOverview != nil || previous != nil)
        let returnTitle = L10n.t("返回视野", "Previous View")
        func restoreView() {
            guard canReturn, session.canNavigatePanes, !inputPaused,
                  session.layoutMeta == meta, session.allowLeavingInput() else { return }
            cancelCanvasGestures()
            if let camera = zoomBeforeOverview {
                zoomBeforeOverview = nil
                manualCameraDuringInput = session.isInputBarPresented || inputCanvas != nil
                cameraCenter = camera.center
                cameraZoom = camera.zoom
                session.rememberCamera(center: cameraCenter, zoom: cameraZoom)
            } else if let previous {
                session.selectPane(previous)
            }
        }
        return Button { fitOverview(meta) } label: {
            if compact {
                headerIcon("macwindow")
                    .foregroundStyle(selected ? MoteUI.blue : MoteUI.ink)
            } else {
                paneTitle(title, selected: selected)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            if canReturn { Button(returnTitle, systemImage: "arrow.uturn.backward", action: restoreView) }
        }
        .accessibilityActions {
            if canReturn { Button(returnTitle, action: restoreView) }
        }
        .disabled(!session.canNavigatePanes || inputPaused)
    }

    private func columnSwitcherRows(meta: FfiWindowLayoutMetaState) -> some View {
        let panes = meta.panes
        let columns = meta.columnIndices
        let drawer = panes.firstIndex { $0.role == "rail_drawer" }
        let rail = meta.railActions.contains { $0.group == "rail" }
        let tabs = meta.railActions.filter { $0.group == "tab" }
        let active = session.activePaneIndex
        let top = meta.parentColumn(active)
        let children = meta.children(of: top)

        return VStack(spacing: 0) {
            GeometryReader { geo in
                // Only the middle track scrolls. Full window and map stay reachable.
                let showsRail = rail || drawer != nil
                let count = columns.count + (showsRail ? 1 : 0) + 1
                let width = max(68, (geo.size.width - 48) / CGFloat(count))
                HStack(spacing: 0) {
                    overviewButton(meta, compact: false).frame(width: width)
                    ScrollViewReader { reader in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 0) {
                                if showsRail {
                                    Button {
                                        if rail {
                                            guard session.allowLeavingInput() else { return }
                                            cancelCanvasGestures()
                                            isNativeRailPresented = true
                                        } else if let drawer {
                                            if active == drawer {
                                                if let main = columns.first(where: { panes[$0].role == "main" }) ?? columns.first {
                                                    session.selectPane(main)
                                                }
                                            } else { session.selectPane(drawer) }
                                        }
                                    } label: { paneTitle(L10n.railButton, selected: drawer == active) }
                                    .frame(width: width)
                                }
                                ForEach(columns, id: \.self) { index in
                                    Button { session.selectPane(index) } label: {
                                        paneTitle(meta.paneName(index), selected: top == index)
                                    }
                                    .frame(width: width).id(index)
                                }
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                        .onChange(of: top, initial: true) { _, index in
                            if columns.contains(index) { reader.scrollTo(index, anchor: .center) }
                        }
                    }
                    Button {
                        guard session.canNavigatePanes, session.allowLeavingInput() else { return }
                        cancelCanvasGestures()
                        showPaneMap = true
                    } label: {
                        headerIcon("square.grid.2x2").frame(width: 48)
                    }
                    .accessibilityLabel(L10n.t("分栏地图", "Window Map"))
                }
            }
            .frame(height: 44)
            if !children.isEmpty || tabs.count >= 2 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if !children.isEmpty {
                            Button { session.selectPane(top) } label: {
                                paneTitle(L10n.wholeColumn, selected: top == active).frame(minWidth: 76)
                            }
                            ForEach(children, id: \.self) { index in
                                Button { session.selectPane(index) } label: {
                                    paneTitle(meta.paneName(index), selected: index == active)
                                        .frame(minWidth: 76)
                                }
                                .accessibilityLabel(meta.paneName(index, includingParent: true))
                            }
                        }
                        if tabs.count >= 2 {
                            ForEach(tabs, id: \.actionId) { tab in
                                Button { session.invokeRailItem(tab.actionId) } label: {
                                    paneTitle(tab.title, selected: tab.isSelected).frame(minWidth: 76)
                                }
                            }
                        }
                    }
                }
            }
        }
        .foregroundStyle(MoteUI.ink).buttonStyle(.plain)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(MoteUI.surface)
        .overlay(alignment: .top) { MoteUI.line.frame(height: 0.5) }
        .disabled(!session.canNavigatePanes || session.videoStalled || session.verifyingRoute || session.collapsedPopup != nil)
    }

    @ViewBuilder private func canvasTools(size: CGSize, visible: CGRect) -> some View {
        let overview = session.activePaneIndex == session.layoutMeta?.overviewIndex
        let zoomed = cameraZoom > 1
        if session.canSendCanvasInput, !session.isInputBarPresented, inputCanvas == nil,
           session.actionMenu == nil, session.layoutMeta?.popupView == false {
            if overview && !zoomed {
                if visible.height > 1, size.height * (1 - 1 / visible.height) > 150 {
                    Text(session.layoutMeta.map(hasRegions) == true
                         ? L10n.t("双指缩放，或从下方选择区域", "Pinch to zoom or choose a region below")
                         : L10n.t("双指缩放", "Pinch to zoom"))
                        .font(.subheadline.weight(.medium)).foregroundStyle(MoteUI.secondary)
                        .padding(.bottom, 44).frame(maxHeight: .infinity, alignment: .bottom)
                        .allowsHitTesting(false)
                }
            } else {
                HStack(spacing: 8) {
                    if offerDetail && detailCandidate != nil {
                        Button {
                            cancelCanvasGestures()
                            session.requestPaneDetail()
                        } label: {
                            Text(L10n.t("高清", "HD")).frame(width: 44, height: 36)
                                .background(MoteUI.surface, in: Capsule()).frame(height: 44)
                        }
                        .accessibilityLabel(L10n.t("优先此栏清晰度", "Prioritize Pane Detail"))
                    }
                    Button {
                        if zoomed { fitCurrentView() } else { stepZoom(by: 1.5) }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: zoomed ? "viewfinder" : "plus")
                            Text(zoomed ? String(format: "%.1f×", cameraZoom) : L10n.t("放大", "Zoom In"))
                        }
                        .foregroundStyle(zoomed ? MoteUI.secondary : MoteUI.blue)
                        .padding(.horizontal, 12).frame(height: 36)
                        .background(MoteUI.surface, in: Capsule())
                        .overlay(Capsule().strokeBorder(MoteUI.line, lineWidth: 0.5))
                        .frame(minHeight: 44).contentShape(Capsule())
                    }
                    .accessibilityLabel(zoomed ? L10n.t("恢复适配", "Fit to View") : L10n.t("放大", "Zoom In"))
                }
                .buttonStyle(.plain).font(.footnote.weight(.semibold)).foregroundStyle(MoteUI.blue)
                .shadow(color: .black.opacity(0.09), radius: 5, y: 2)
                .padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
    }

    private var nativeRailSheet: some View {
        let items = (session.layoutMeta?.railActions ?? []).filter { $0.group == "rail" }
        return NavigationStack {
            List(items, id: \.actionId) { item in
                Button {
                    isNativeRailPresented = false
                    session.invokeRailItem(item.actionId)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: item.iconHint.isEmpty ? "square.grid.2x2" : item.iconHint)
                            .font(.body.weight(.medium))
                            .foregroundStyle(item.isSelected ? Color.accentColor : .primary)
                            .frame(width: 24)
                        Text(item.title)
                            .foregroundStyle(.primary)
                        Spacer()
                        if item.isSelected {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("\(appTitle) · \(L10n.railButton)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L10n.done) { isNativeRailPresented = false }
                        .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Canvas gestures

    private func cancelCanvasGestures() {
        touchingCanvas = false
        gestureGeneration &+= 1
        backTask?.cancel()
        backTask = nil
        edgeBackOffset = 0
        precisionPointerNorm = nil
        stopMomentum()
        ripples.removeAll()
    }

    private func canvasTarget(_ size: CGSize, bounds: CGSize? = nil) -> CanvasTarget? {
        guard session.canSendCanvasInput, session.actionMenu == nil, scenePhase == .active,
              backTask == nil, session.isInputBarPresented || inputCanvas == nil,
              let meta = session.layoutMeta, let pixels = WindowViewport.pixels(size, scale: displayScale),
              WindowViewport.pixels(bounds ?? size, scale: displayScale) == pixels else { return nil }
        let view = projection(CGRect(origin: .zero, size: size))
        guard session.renderer?.shows(view.visible, stream: meta.streamID, region: session.videoRegion,
                                      revision: session.viewRevision, pixels: pixels) == true else { return nil }
        return CanvasTarget(window: meta.windowID, pane: session.activePaneIndex, stream: meta.streamID,
                            revision: session.viewRevision, generation: gestureGeneration,
                            editing: session.isInputBarPresented, pixels: pixels, coverage: view.coverage,
                            visible: view.visible)
    }

    private func handleGesture(_ event: CanvasGestures.Event, in size: CGSize) {
        let frame = CGRect(origin: .zero, size: size)
        switch event {
        case .tap, .hover, .scroll:
            guard canvasTarget(size) != nil else {
                if case .tap = event { session.explainEarlyTouch() }
                precisionPointerNorm = nil
                stopMomentum()
                return
            }
        default: break
        }
        switch event {
        case let .tap(location, right):
            guard let point = viewPointToMacNorm(location, frameRect: frame) else { return }
            spawnRipple(at: location, isRightClick: right)
            session.sendPointer(phase: right ? 6 : 0, xNorm: Float(point.x), yNorm: Float(point.y), magnetic: !right)

        case let .hover(location, commit, began):
            // Once the finger leaves the picture, moving back in must not
            // re-arm the loupe until a new long press.
            guard began || precisionPointerNorm != nil else { return }
            if commit {
                defer { precisionPointerNorm = nil }
                guard let point = precisionPointerNorm, projection(frame).streamPoint(location) != nil else { return }
                spawnRipple(at: macNormToViewPoint(point, frameRect: frame), isRightClick: false)
                session.sendPointer(phase: 0, xNorm: Float(point.x), yNorm: Float(point.y), magnetic: false)
            } else {
                guard let point = projection(frame).precisionPoint(location) else {
                    precisionPointerNorm = nil
                    return
                }
                if precisionPointerNorm == nil { MoteHaptics.soft() }
                precisionPointerNorm = point
                session.sendPointer(phase: 2, xNorm: Float(point.x), yNorm: Float(point.y), magnetic: false)
            }

        case let .pan(delta):
            let start = CGPoint(x: frame.midX, y: frame.midY)
            let end = CGPoint(x: start.x + delta.width, y: start.y + delta.height)
            handleGesture(.transform(scale: 1, from: start, to: end), in: size)

        case let .pinch(scale, location):
            handleGesture(.transform(scale: scale, from: location, to: location), in: size)

        case let .transform(scale, from, to):
            let previous = visibleRect(for: size)
            let zoom = min(4.5, max(1, cameraZoom * scale))
            let next = WindowViewport(coverage: projection(frame).coverage, canvas: frame,
                                      center: cameraCenter, zoom: zoom)
            let center = CanvasDrag.center(from: from, to: to, canvas: frame, before: previous, after: next.visible.size)
            guard center != cameraCenter || zoom != cameraZoom else { return }
            zoomBeforeOverview = nil
            manualCameraDuringInput = session.isInputBarPresented || inputCanvas != nil
            cameraZoom = zoom
            cameraCenter = center
            session.rememberCamera(center: center, zoom: zoom)

        case let .back(offset, commit):
            guard commit else {
                withAnimation(offset == 0 && !reduceGestureMotion ? .easeOut(duration: 0.16) : nil) {
                    edgeBackOffset = reduceGestureMotion ? 0 : offset
                }
                return
            }
            if session.goBackInWindow() {
                edgeBackOffset = 0
                return
            }
            MoteHaptics.soft()
            if reduceGestureMotion {
                session.leaveCarvedWindow()
                return
            }
            let windowID = session.activeCarvedWindowID
            withAnimation(.easeOut(duration: 0.14)) { edgeBackOffset = size.width }
            backTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 140_000_000)
                guard !Task.isCancelled, session.activeCarvedWindowID == windowID else { return }
                backTask = nil
                edgeBackOffset = 0
                session.leaveCarvedWindow()
            }

        case let .scroll(start, delta, speed):
            if scroll == nil {
                let view = projection(frame)
                guard let point = view.streamPoint(start), let meta = session.layoutMeta else { return }
                scroll = CanvasScroll(anchor: point, window: meta.windowID, pane: session.activePaneIndex,
                                      stream: meta.streamID, initial: delta, coverage: view.coverage.size,
                                      visible: view.visible.size, canvas: size)
                sendScroll(phase: 0)
            }
            if delta != .zero { sendScroll(phase: 1, delta: delta) }
            if let speed, let scroll {
                if !reduceGestureMotion, let momentum = CanvasMomentum(velocity: scroll.release(speed)) {
                    launchScrollInertia(momentum, in: size)
                } else {
                    stopMomentum()
                }
            }

        case .cancel:
            precisionPointerNorm = nil
            edgeBackOffset = 0
            stopMomentum()
        }
    }

    private func sendScroll(phase: UInt8, delta: CGPoint = .zero) {
        guard let scroll, scroll.window == session.activeWindowID,
              scroll.pane == session.activePaneIndex, scroll.stream == session.layoutMeta?.streamID else { return }
        let pixels = delta == .zero ? CGPoint.zero : scroll.pixels(for: delta)
        guard pixels != .zero || phase == 0 || phase == 3 else { return }
        session.sendScroll(phase: phase, xNorm: Float(scroll.anchor.x), yNorm: Float(scroll.anchor.y),
                           dx: Float(pixels.x), dy: Float(pixels.y))
    }

    /// Touching a moving list brakes it without clicking the item underneath.
    @discardableResult
    private func stopMomentum() -> Bool {
        let moving = inertiaTask != nil
        inertiaTask?.cancel()
        inertiaTask = nil
        sendScroll(phase: 3)
        scroll = nil
        return moving
    }

    private func launchScrollInertia(_ momentum: CanvasMomentum, in size: CGSize) {
        guard let target = scroll, let owner = canvasTarget(size) else {
            stopMomentum()
            return
        }
        let start = ProcessInfo.processInfo.systemUptime
        inertiaTask = Task { @MainActor in
            var motion = momentum
            while true {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled, scroll === target else { return }
                guard canvasTarget(size) == owner,
                      let delta = motion.step(elapsed: ProcessInfo.processInfo.systemUptime - start) else { break }
                sendScroll(phase: 2, delta: delta)
            }
            stopMomentum()
        }
    }

    private func spawnRipple(at point: CGPoint, isRightClick: Bool) {
        guard !reduceGestureMotion else { return }
        let r = CarvedTouchRipple(point: point, isRightClick: isRightClick)
        withAnimation(.easeOut(duration: 0.14)) {
            ripples.append(r)
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 240_000_000)
            withAnimation(.easeOut(duration: 0.18)) {
                ripples.removeAll { $0.id == r.id }
            }
        }
    }
}

#endif
