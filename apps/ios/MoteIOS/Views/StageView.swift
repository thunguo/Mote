import SwiftUI

#if os(iOS)
extension FfiWindowSummary {
    var moteTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L10n.t("窗口", "Window") + " #\(windowId)" : trimmed
    }
}

/// Mac sends an app icon in this legacy field. Never capture the window for this tile.
struct MoteWindowIcon: View {
    let window: FfiWindowSummary
    let size: CGFloat

    var body: some View {
        MoteAppIconBadge(appName: window.appName, bundleID: window.bundleId,
                         iconData: window.thumbnailWebp, size: size)
            .accessibilityHidden(true)
    }
}

struct MoteRouteLabel: View {
    @ObservedObject var session: MoteClientSession

    private var ready: Bool {
        guard case .connected = session.connectionState else { return false }
        return !session.verifyingRoute
    }

    var label: String {
        if case .reconnecting = session.connectionState { return L10n.reconnecting }
        if session.verifyingRoute { return L10n.t("正在确认连接", "Checking connection") }
        guard ready else { return L10n.quicConnecting }
        // Authenticated sessions can precede the first transport sample.
        return session.connectionPathKind == 0 ? L10n.t("已连接", "Connected") : session.shortPathLabel
    }

    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(ready ? Color(red: 0.02, green: 0.61, blue: 0.44) : MoteUI.secondary)
                .frame(width: 7, height: 7)
            Text(label).font(.subheadline.weight(.medium)).lineLimit(1)
        }
        .foregroundStyle(MoteUI.secondary)
    }
}

public struct StageView: View {
    @ObservedObject var session: MoteClientSession
    @Binding private var searching: Bool
    @State private var isSearching = false
    @State private var searchText = ""
    @State private var isSettingsPresented = false
    @State private var launchName: (bundle: String, name: String)?
    @State private var searched = false
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(session: MoteClientSession, searching: Binding<Bool> = .constant(false)) {
        self.session = session
        _searching = searching
    }

    private var mainWindow: FfiWindowSummary? {
        session.recentWindows.first
    }

    private var canOpen: Bool {
        session.canSwitchDocument && session.pendingLaunch == nil && session.activeCarvedWindowID == nil
    }

    private var query: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var body: some View {
        Group {
            if isSearching {
                search
            } else {
                workspace
            }
        }
        .foregroundStyle(MoteUI.ink)
        .background(MoteUI.background.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let bundle = session.pendingLaunch {
                pendingLaunch(bundle)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: session.pendingLaunch)
        .fullScreenCover(isPresented: $isSettingsPresented) {
            ConnectionSettingsSheet(session: session)
        }
        .onChange(of: session.selectedTab) { _, tab in
            if tab != .apps { stopSearching() }
        }
        .onChange(of: session.pendingLaunch) { _, bundle in
            if bundle == nil { launchName = nil }
        }
    }

    private var workspace: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                VStack(spacing: 15) {
                    HStack(spacing: 10) {
                        Image("MoteLogo").resizable().frame(width: 33, height: 33)
                            .accessibilityHidden(true)
                        Text(session.connectedHostName)
                            .font(.title3.bold())
                            .lineLimit(1)
                            .minimumScaleFactor(0.78)
                        Spacer(minLength: 0)
                        Button {
                            MoteHaptics.soft()
                            isSettingsPresented = true
                        } label: {
                            HStack(spacing: 10) {
                                MoteRouteLabel(session: session)
                                chevron
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 35)
                            .background(MoteUI.surface, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .layoutPriority(1)
                        .buttonStyle(MoteTactileButtonStyle())
                        .accessibilityLabel(L10n.t("连接设置", "Connection settings"))
                        .accessibilityValue(MoteRouteLabel(session: session).label)
                    }
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                            isSearching = true
                            searching = true
                        }
                        session.refreshStageSnapshot()
                    } label: {
                        HStack(spacing: 10) {
                            magnifier
                            Text(searchPrompt).font(.subheadline).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(MoteUI.secondary)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 46)
                        .background(MoteUI.field, in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(MoteTactileButtonStyle())
                    .disabled(!canOpen)
                }

                let recent = mainWindow
                let others = session.orderedWindows.filter { $0.windowId != recent?.windowId }
                if let recent {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionTitle(L10n.t("继续工作", "Continue working"))
                        continueCard(recent)
                    }
                }
                if !others.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionTitle(recent == nil ? L10n.t("打开的窗口", "Open Windows")
                                                   : L10n.t("其他窗口", "Other windows"))
                        windowRows(others)
                    }
                } else if recent == nil {
                    ContentUnavailableView(L10n.noOpenWindows, systemImage: "macwindow",
                                           description: Text(L10n.noOpenWindowsDesc))
                }
                if !session.dockApps.isEmpty {
                    dock
                }
                FavoriteAppsRow(session: session).disabled(!canOpen)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .refreshable {
            MoteHaptics.soft()
            session.refreshStageSnapshot()
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.headline.bold()).accessibilityAddTraits(.isHeader)
    }

    private var chevron: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(MoteUI.secondary.opacity(0.8))
            .accessibilityHidden(true)
    }

    private func windowTitle(_ window: FfiWindowSummary, featured: Bool) -> some View {
        VStack(alignment: .leading, spacing: featured ? 6 : 3) {
            Text(window.moteTitle)
                .font(featured ? .title3.bold() : .callout.weight(.semibold))
                .lineLimit(2)
                .truncationMode(.middle)
            Text(window.appName)
                .font(featured ? .subheadline : .footnote)
                .foregroundStyle(MoteUI.secondary)
                .lineLimit(1)
        }
        .multilineTextAlignment(.leading)
    }

    private func continueCard(_ window: FfiWindowSummary) -> some View {
        Button { open(window, resume: true) } label: {
            HStack(spacing: 14) {
                MoteWindowIcon(window: window, size: 56)
                windowTitle(window, featured: true)
                Spacer(minLength: 0)
                Image(systemName: "arrow.forward")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 43, height: 43)
                    .background(MoteUI.navy, in: Circle())
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 97)
            .background(LinearGradient(colors: [MoteUI.blueSoft, MoteUI.mint],
                                       startPoint: .leading, endPoint: .trailing),
                        in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(MoteUI.blue.opacity(0.07)))
        }
        .buttonStyle(MoteTactileButtonStyle())
        .disabled(!canOpen)
        .contextMenu { windowContextMenu(window) }
    }

    private func windowRows(_ windows: [FfiWindowSummary]) -> some View {
        VStack(spacing: 0) {
            ForEach(windows, id: \.windowId) { window in
                if window.windowId != windows.first?.windowId { divider }
                Button { open(window) } label: {
                    HStack(spacing: 12) {
                        MoteWindowIcon(window: window, size: 39)
                        windowTitle(window, featured: false)
                        Spacer(minLength: 4)
                        chevron
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 70)
                    .contentShape(Rectangle())
                }
                .buttonStyle(MoteTactileButtonStyle(pressedScale: 0.985))
                .disabled(!canOpen)
                .contextMenu { windowContextMenu(window) }
            }
        }
        .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 20))
    }

    private var divider: some View {
        MoteUI.line.frame(height: 0.5).padding(.leading, 65)
    }

    private var dock: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle(L10n.t("Mac 程序坞", "Mac Dock"))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(session.dockApps, id: \.bundleId) { app in
                        Button { launch(app.bundleId, name: app.appName) } label: {
                            VStack(spacing: 7) {
                                MoteAppIconBadge(appName: app.appName, bundleID: app.bundleId,
                                                 iconData: app.iconPng, isActive: app.isRunning, size: 46)
                                    .accessibilityHidden(true)
                                Text(app.appName)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            .padding(.vertical, 2)
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                        }
                        .containerRelativeFrame(.horizontal, count: typeSize.isAccessibilitySize ? 3 : 5,
                                                spacing: 12)
                        .buttonStyle(MoteTactileButtonStyle(pressedScale: 0.92))
                        .accessibilityValue(app.isRunning ? L10n.runningStatus : "")
                        .contextMenu { FavoriteButton(session: session, bundle: app.bundleId) }
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .disabled(!canOpen)
        }
    }

    private func pendingLaunch(_ bundle: String) -> some View {
        let name = session.dockApps.first { $0.bundleId == bundle }?.appName
            ?? (launchName?.bundle == bundle ? launchName?.name : nil)
            ?? session.windows.first { $0.bundleId == bundle }?.appName
            ?? L10n.t("应用", "app")
        return HStack(spacing: 12) {
            Image(systemName: "clock").foregroundStyle(MoteUI.blue)
            Text(L10n.t("正在 Mac 上打开\(name)…", "Opening \(name) on Mac…"))
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
                .accessibilityAddTraits(.updatesFrequently)
            Spacer(minLength: 4)
            Button(L10n.cancel) { session.leaveCarvedWindow() }
                .font(.subheadline.bold()).foregroundStyle(MoteUI.blue)
                .frame(minWidth: 44, minHeight: 44)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 55)
        .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.08), radius: 9, y: 3)
    }

    // A delayed menu action must never target a recycled window number.
    private func current(_ window: FfiWindowSummary) -> Bool {
        canOpen && session.windows.contains {
            $0.windowId == window.windowId && $0.pid == window.pid && $0.bundleId == window.bundleId
        }
    }

    private func open(_ window: FfiWindowSummary, mode: UInt8? = nil, resume: Bool = false) {
        guard current(window) else {
            session.refreshStageSnapshot()
            return
        }
        stopSearching()
        if resume && session.recentWindows.first?.windowId == window.windowId {
            session.switchDocument(window)
        } else {
            session.openCarvedWindow(window.windowId, mode: mode)
        }
    }

    private func launch(_ bundle: String, name: String) {
        guard canOpen, !bundle.isEmpty else { return }
        stopSearching()
        launchName = (bundle, name)
        session.launchApp(bundleID: bundle)
    }

    @ViewBuilder
    private func windowContextMenu(_ window: FfiWindowSummary) -> some View {
        Button { open(window, mode: 0) } label: {
            Label(L10n.openCarvedColumns, systemImage: "rectangle.split.2x1")
        }
        Button { open(window, mode: 255) } label: {
            Label(L10n.openFullWindow, systemImage: "macwindow")
        }
        FavoriteButton(session: session, bundle: window.bundleId)
        Divider()
        Button(role: .destructive) {
            if current(window) { session.closeWindow(window.windowId) }
        } label: {
            Label(L10n.closeWindow, systemImage: "xmark.circle")
        }
    }

    private var searchPrompt: String {
        L10n.t("搜索 Mac 上的应用和窗口", "Search apps and windows on Mac")
    }

    private var magnifier: some View {
        Image(systemName: "magnifyingglass").font(.body.weight(.medium))
            .foregroundStyle(MoteUI.secondary).accessibilityHidden(true)
    }

    private var search: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                HStack(spacing: 10) {
                    magnifier
                    TextField(searchPrompt, text: $searchText)
                        .focused($searchFocused)
                        .font(.callout.weight(.medium))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                            searchFocused = true
                        } label: {
                            Image(systemName: "xmark")
                                .frame(width: 44, height: 44)
                                .foregroundStyle(MoteUI.secondary)
                        }
                        .accessibilityLabel(L10n.t("清空搜索", "Clear search"))
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, 4)
                .frame(minHeight: 46)
                .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 14))
                Button(L10n.cancel, action: stopSearching)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(MoteUI.blue)
                    .frame(minHeight: 44)
            }
            .padding(.top, 6)
            ScrollView {
                searchResults.padding(.vertical, 26)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .padding(.horizontal, 20)
        .onAppear { searchFocused = true }
        .task(id: query) {
            let requested = query
            session.querySpotlight("")
            searched = false
            guard !requested.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, requested == query else { return }
            session.querySpotlight(requested)
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { searched = true }
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        // Window actions use only the current snapshot with its PID and bundle.
        // Spotlight supplements installed applications that are absent from the Dock.
        let windows = session.orderedWindows.filter {
            query.isEmpty || $0.moteTitle.localizedStandardContains(query) || $0.appName.localizedStandardContains(query)
        }
        let apps = matchingApps
        LazyVStack(alignment: .leading, spacing: 30) {
            if !windows.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    resultTitle(L10n.t("窗口", "Windows"))
                    windowRows(windows)
                }
            }
            if !apps.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    resultTitle(L10n.tabApps)
                    VStack(spacing: 0) {
                        ForEach(apps, id: \.bundleId) { app in
                            if app.bundleId != apps.first?.bundleId { divider }
                            Button { launch(app.bundleId, name: app.appName) } label: {
                                HStack(spacing: 12) {
                                    MoteAppIconBadge(appName: app.appName, bundleID: app.bundleId,
                                                     iconData: app.iconPng, size: 40)
                                    Text(app.appName).lineLimit(2).multilineTextAlignment(.leading)
                                    Spacer(minLength: 4)
                                    Text(L10n.t("打开", "Open")).foregroundStyle(MoteUI.blue)
                                }
                                .font(.callout.weight(.semibold))
                                .padding(.horizontal, 14)
                                .frame(minHeight: 72)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(MoteTactileButtonStyle())
                            .disabled(!canOpen)
                            .contextMenu { FavoriteButton(session: session, bundle: app.bundleId) }
                        }
                    }
                    .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 20))
                }
            } else if windows.isEmpty && !query.isEmpty {
                if searched {
                    ContentUnavailableView.search(text: query)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func resultTitle(_ label: String) -> some View {
        Text(label).font(.subheadline.weight(.semibold))
            .foregroundStyle(MoteUI.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    private var matchingApps: [FfiDockApp] {
        var matches = session.dockApps.filter {
            query.isEmpty || $0.appName.localizedStandardContains(query) || $0.bundleId.localizedStandardContains(query)
        }
        guard !query.isEmpty else { return matches }
        var seen = Set(matches.map(\.bundleId))
        for item in session.spotlightResults where item.kind == "app" && !item.bundleId.isEmpty {
            guard item.title.localizedStandardContains(query) || item.bundleId.localizedStandardContains(query),
                  seen.insert(item.bundleId).inserted else { continue }
            matches.append(FfiDockApp(appName: item.title, bundleId: item.bundleId,
                                      isRunning: item.subtitle == "Running", iconPng: Data()))
        }
        return matches
    }

    private func stopSearching() {
        guard isSearching else { return }
        session.querySpotlight("")
        searchFocused = false
        searching = false
        isSearching = false
        searchText = ""
    }
}
#endif
