import SwiftUI

#if os(iOS)
struct WindowSwitcher: View {
    @ObservedObject var session: MoteClientSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let previous = session.previousDocument
        let others = session.orderedWindows.filter { $0.windowId != previous?.windowId }
        VStack(spacing: 0) {
            MoteSheetHeader(title: L10n.switchWindow)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let previous {
                        section(L10n.t("回到刚才的窗口", "Back to previous window"), windows: [previous], previous: true)
                    }
                    section(L10n.t("打开的窗口", "Open Windows"), windows: others)
                }
                .padding(.horizontal, 20).padding(.bottom, 24)
            }
            .refreshable { session.refreshStageSnapshot() }
        }
        .background(MoteUI.background.ignoresSafeArea())
        .presentationDetents([.fraction(0.78), .large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder private func section(_ title: String, windows: [FfiWindowSummary], previous: Bool = false) -> some View {
        if !windows.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(MoteUI.secondary)
                VStack(spacing: 0) {
                    ForEach(windows, id: \.windowId) { window in
                        let current = window.windowId == session.activeCarvedWindowID
                        if window.windowId != windows.first?.windowId {
                            MoteUI.line.frame(height: 1).padding(.leading, 66)
                        }
                        Button {
                            dismiss()
                            if previous { session.returnToDocument(window) }
                            else if !current { session.switchDocument(window) }
                        } label: {
                            HStack(spacing: 12) {
                                MoteWindowIcon(window: window, size: 38)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(window.moteTitle)
                                        .font(.callout.weight(.semibold)).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).foregroundStyle(MoteUI.ink)
                                    Text(window.appName).font(.footnote).foregroundStyle(MoteUI.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: current ? "checkmark" : previous ? "arrow.uturn.backward" : "chevron.right")
                                    .font(current ? .body.bold() : .caption)
                                    .foregroundStyle(current ? MoteUI.blue : MoteUI.secondary)
                            }
                            .padding(.vertical, 10).padding(.horizontal, 15).frame(minHeight: 70).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!current && (!session.canSwitchDocument || (previous && (!session.canSendCanvasInput || session.layoutMeta?.popupView == true))))
                        .accessibilityAddTraits(current ? .isSelected : [])
                        .accessibilityIdentifier(previous ? "workspace.previousWindow" : "workspace.openWindow")
                        .contextMenu { FavoriteButton(session: session, bundle: window.bundleId) }
                    }
                }
                .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 18))
            }
        }
    }
}

struct FavoriteButton: View {
    @ObservedObject var session: MoteClientSession
    let bundle: String

    var body: some View {
        if !bundle.isEmpty, let favorites = session.favorites {
            let saved = favorites.bundles.contains(bundle)
            Button {
                MoteHaptics.selection()
                session.toggleFavorite(bundle)
            } label: {
                Label(saved ? L10n.t("取消收藏", "Remove from Favorites") : L10n.t("收藏应用", "Add to Favorites"),
                      systemImage: saved ? "star.fill" : "star")
            }
        }
    }
}

struct FavoriteAppsRow: View {
    @ObservedObject var session: MoteClientSession

    var body: some View {
        if let bundles = session.favorites?.bundles, !bundles.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label(L10n.t("收藏的应用", "Favorites"), systemImage: "star.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(bundles, id: \.self) { bundle in
                            let app = session.dockApps.first { $0.bundleId == bundle }
                            let window = session.windows.first { $0.bundleId == bundle }
                            let name = app?.appName ?? window?.appName ?? bundle
                            Button {
                                session.launchApp(bundleID: bundle)
                            } label: {
                                HStack(spacing: 8) {
                                    MoteAppIconBadge(appName: name, bundleID: bundle,
                                                     iconData: app?.iconPng ?? window?.thumbnailWebp, size: 28)
                                    Text(name).font(.subheadline.weight(.medium)).lineLimit(1)
                                }
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 44)
                                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                            }
                            .buttonStyle(MoteTactileButtonStyle())
                            .contextMenu { FavoriteButton(session: session, bundle: bundle) }
                        }
                    }
                }
            }
        }
    }
}

extension L10n {
    static var switchWindow: String { t("切换窗口", "Switch Window") }
}
#endif
