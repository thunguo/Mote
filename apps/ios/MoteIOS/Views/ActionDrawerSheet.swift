import SwiftUI

#if os(iOS)
/// The application menu and the Mac's current context menu share a single sheet.
/// A new Mac alert waits until that sheet is gone before presenting.
struct ActionMenuPresenter: ViewModifier {
    @ObservedObject var session: MoteClientSession
    let blocked: Bool
    @State private var showingSheet = false
    @State private var dialog: ActionMenu?

    func body(content: Content) -> some View {
        let menu = !blocked && session.canSendCanvasInput && session.collapsedPopup == nil ? session.actionMenu : nil
        let sheetID = menu?.id.kind == .dialog ? nil : menu?.id
        let pending = menu?.id.kind == .dialog && !showingSheet ? menu : nil
        let dialogID = dialog?.id
        content
            .sheet(isPresented: Binding(
                get: { sheetID != nil },
                set: { visible in
                    if !visible, let sheetID { session.dismissMenu(sheetID) }
                }
            ), onDismiss: { showingSheet = false }) {
                ActionDrawerSheet(session: session)
                    .onAppear { showingSheet = true }
            }
            .task(id: pending?.id) {
                // SwiftUI snapshots the alert's contents. Replace changed button IDs
                // even when the title and button labels are identical.
                dialog = nil
                guard let pending else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                dialog = pending
            }
            .alert(dialog?.title ?? L10n.macAlert, isPresented: Binding(
                get: { dialog != nil },
                set: { if !$0 && dialog?.id == dialogID { dialog = nil } }
            ), presenting: dialog) { current in
                ForEach(current.items) { item in
                    let role: ButtonRole? = item.destructive ? .destructive : nil
                    Button(item.title, role: role) {
                        session.chooseCommand(item.id, in: current.id)
                    }
                    .disabled(!item.enabled)
                    .keyboardShortcut(item.isDefault && role == nil ? .defaultAction : nil)
                }
                // System dismissal and hardware Escape may activate .cancel.
                // Only an explicit Mac command should touch the remote dialog.
                Button(L10n.t("暂时收起", "Minimize"), role: .cancel) { session.dismissMenu(current.id) }
            } message: { current in
                if !current.message.isEmpty { Text(current.message) }
            }
    }
}

public struct ActionDrawerSheet: View {
    @ObservedObject var session: MoteClientSession

    public init(session: MoteClientSession) {
        self.session = session
    }

    public var body: some View {
        Group {
            if let menu = session.actionMenu, menu.id.kind != .dialog {
                NavigationStack {
                    ActionMenuPage(session: session, menu: menu, parent: nil)
                        .navigationDestination(for: UInt64.self) { id in
                            if let parent = menu.branches[id] {
                                ActionMenuPage(session: session, menu: menu, parent: parent)
                            }
                        }
                }
                .id(menu.id)
            }
        }
        .presentationDetents([.fraction(0.60), .large])
        .presentationDragIndicator(.visible)
    }
}

private struct ActionMenuPage: View {
    let session: MoteClientSession
    let menu: ActionMenu
    let parent: ActionMenu.Item?
    @State private var query = ""

    private var title: String {
        guard menu.id.kind == .application, let name = session.activeWindowSummary?.appName else { return menu.title }
        return name + L10n.t("菜单", " Menu")
    }

    var body: some View {
        VStack(spacing: 0) {
            if parent == nil { MoteSheetHeader(title: title) }
            if menu.id.kind == .context && parent == nil {
                Button(L10n.t("关闭 Mac 菜单", "Close Mac Menu")) { session.chooseCommand(0, in: menu.id) }
                    .frame(minHeight: 44)
            }
            if menu.phase == .loading {
                ProgressView(L10n.t("正在读取菜单…", "Loading menu…"))
            } else if menu.items.isEmpty {
                ContentUnavailableView {
                    Label(menu.phase == .timedOut ? L10n.t("Mac 暂未响应", "Mac didn’t respond") : L10n.noMenuItems,
                          systemImage: menu.phase == .timedOut ? "clock" : "list.bullet.rectangle")
                } description: {
                    Text(menu.phase == .timedOut ? L10n.t("请检查连接后再试。", "Check the connection and try again.") : L10n.noMenuItemsDesc)
                } actions: {
                    Button(L10n.t("重新读取", "Try Again")) { session.openActionDrawer() }
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                    TextField(L10n.t("搜索菜单命令", "Search commands"), text: $query)
                        .font(.subheadline).autocorrectionDisabled().foregroundStyle(MoteUI.ink)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                        }
                    }
                }
                .foregroundStyle(MoteUI.secondary)
                .padding(.horizontal, 14).frame(minHeight: 46)
                .background(MoteUI.field, in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 20)
                commands
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .contentMargins(.top, 18, for: .scrollContent)
                    .environment(\.defaultMinListRowHeight, 52)
                    .font(.subheadline.weight(.semibold))
                    .refreshable { if menu.id.kind == .application { session.openActionDrawer() } }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(MoteUI.background.ignoresSafeArea())
        .navigationTitle(parent?.title ?? title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(parent == nil ? .hidden : .visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(L10n.done) { session.dismissMenu(menu.id) }
            }
        }
    }

    @ViewBuilder private var commands: some View {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let groups = ActionMenu.Item.sections(parent?.children ?? menu.items)
            List {
                ForEach(groups.indices, id: \.self) { index in
                    Section {
                        ForEach(groups[index]) { item in
                            if item.children.isEmpty {
                                commandButton(item)
                            } else {
                                NavigationLink(value: item.id) {
                                    label(item)
                                }
                                .disabled(!item.enabled)
                            }
                        }
                    }
                }
            }
        } else {
            let matches = menu.search(query)
            if matches.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                List(matches) { result in
                    commandButton(result.item, path: result.path)
                }
            }
        }
    }

    private func commandButton(_ item: ActionMenu.Item, path: String = "") -> some View {
        Button(role: item.destructive ? .destructive : nil) {
            session.chooseCommand(item.id, in: menu.id)
        } label: {
            label(item, path: path)
        }
        .buttonStyle(.plain)
        .disabled(!item.enabled)
    }

    private func label(_ item: ActionMenu.Item, path: String = "") -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).foregroundStyle(item.destructive ? Color.red : MoteUI.ink)
                if !path.isEmpty {
                    Text(path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if item.checked {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
            }
            if !item.shortcut.isEmpty {
                Text(item.shortcut)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
        .contentShape(Rectangle())
        .opacity(item.enabled ? 1 : 0.45)
        .accessibilityAddTraits(item.checked ? .isSelected : [])
    }
}
#endif
