import SwiftUI

#if os(iOS)
public struct MainTabShellView: View {
    @ObservedObject var session: MoteClientSession
    @State private var searching = false
    @State private var keyboardVisible = false
    @Environment(\.colorScheme) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(session: MoteClientSession) {
        self.session = session
    }

    private var inWindow: Bool { session.activeCarvedWindowID != nil }

    public var body: some View {
        ZStack {
            // Give the switcher its own row. A child TabView can ignore an
            // inherited bottom inset, leaving the terminal field underneath it.
            VStack(spacing: 0) {
                TabView(selection: $session.selectedTab) {
                    StageView(session: session, searching: $searching)
                        .toolbar(.hidden, for: .tabBar).tag(MoteMainTab.apps)
                    NativeTerminalView(session: session)
                        .toolbar(.hidden, for: .tabBar).tag(MoteMainTab.terminal)
                    NativeFilesView(session: session)
                        .toolbar(.hidden, for: .tabBar).tag(MoteMainTab.files)
                }
                if !searching && !keyboardVisible && !inWindow {
                    HStack(spacing: 0) {
                        tab(.apps, L10n.tabApps, "square.grid.2x2")
                        tab(.terminal, L10n.tabTerminal, "terminal")
                        tab(.files, L10n.tabFiles, "folder")
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(5)
                    .background(MoteUI.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(MoteUI.line, lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                    .padding(.horizontal, 15).padding(.top, 6)
                    .environment(\.colorScheme, session.selectedTab == .terminal ? .light : appearance)
                }
            }
            .background((session.selectedTab == .terminal ? MoteUI.terminal : MoteUI.background).ignoresSafeArea(.container))
            .allowsHitTesting(!inWindow)
            .accessibilityHidden(inWindow)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                keyboardVisible = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                keyboardVisible = false
            }
            .onChange(of: session.selectedTab) { _, newTab in
                MoteHaptics.selection()
                if newTab != .apps && (inWindow || session.pendingLaunch != nil) { session.leaveCarvedWindow() }
                session.updateIdleTimer()
            }

            if inWindow {
                CarvedAppView(session: session)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    .zIndex(2)
            }

            if let toast = session.toastMessage {
                VStack {
                    HStack(spacing: 12) {
                        Image(systemName: session.windowUnshared ? "info.circle" : session.toastIcon)
                            .foregroundStyle(session.windowUnshared ? MoteUI.warning : MoteUI.blue)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(toast).font(.subheadline.weight(.semibold))
                            if session.windowUnshared {
                                Text(L10n.t("已停止操作，请选择其他窗口。", "Input stopped. Choose another window."))
                                    .font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .foregroundStyle(session.windowUnshared ? MoteUI.warning : MoteUI.ink)
                        if session.canReloadMenu {
                            Button(L10n.t("重新读取", "Reload")) { session.reloadExpiredMenu() }
                                .font(.caption.bold()).frame(minHeight: 44)
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 13)
                    .background(session.windowUnshared ? MoteUI.warningSurface : MoteUI.surface,
                                in: RoundedRectangle(cornerRadius: 18))
                    .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
                    .padding(.horizontal, 20).padding(.top, 6)
                    Spacer()
                }
                .allowsHitTesting(session.canReloadMenu)
                .transition(.move(edge: .top).combined(with: .opacity)).zIndex(5)
            }
        }
        .preferredColorScheme(session.selectedTab == .terminal ? .dark : nil)
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.88), value: inWindow)
    }

    private func tab(_ item: MoteMainTab, _ title: String, _ symbol: String) -> some View {
        let active = session.selectedTab == item
        return Button { session.selectedTab = item } label: {
            VStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 19, weight: active ? .semibold : .regular))
                Text(title).font(.caption.weight(.semibold)).lineLimit(1)
            }
            .foregroundStyle(active ? MoteUI.teal : MoteUI.secondary)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(active ? MoteUI.mint : Color.clear, in: Capsule()).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
    }
}
#endif
