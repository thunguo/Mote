import SwiftUI

#if os(iOS)
private extension PaneLayoutDraft {
    init(_ initial: FfiWindowLayoutMetaState, selection: Int?) {
        let panes = initial.panes
        let indices = panes.indices.filter {
            panes[$0].parentIndex == -1 && panes[$0].role != "rail_drawer"
        }.sorted { panes[$0].boundsNorm.x < panes[$1].boundsNorm.x }
        let columns = indices.map { i -> Column in
            let bounds = panes[i].boundsNorm
            let bottom = panes.first { $0.parentIndex == i && $0.role == "sub_bottom" }
            let split = Self.rowFraction(bottomY: bottom?.boundsNorm.y ?? 0, contentTop: initial.contentTop)
            return Column(end: bounds.x + bounds.width, split: split)
        }
        var active = selection ?? Int(initial.activeMode)
        if panes.indices.contains(active), panes[active].parentIndex >= 0 {
            active = Int(panes[active].parentIndex)
        }
        self.init(columns: columns, preferred: indices.firstIndex(of: Int(initial.preferredColumn)) ?? 0,
                  selected: indices.firstIndex(of: active))
    }
}

struct PaneLayoutEditor: View {
    @ObservedObject private var session: MoteClientSession
    private let initial: FfiWindowLayoutMetaState
    private let onCancel: () -> Void
    private let onSave: ([Float], [Float], Int) -> Void
    private let onReset: () -> Void
    @State private var draft: PaneLayoutDraft
    @State private var confirmReset = false
    @GestureState private var dragStart: Float?

    init(session: MoteClientSession, initial: FfiWindowLayoutMetaState,
         onCancel: @escaping () -> Void, onSave: @escaping ([Float], [Float], Int) -> Void,
         onReset: @escaping () -> Void) {
        self.session = session
        self.initial = initial
        self.onCancel = onCancel
        self.onSave = onSave
        self.onReset = onReset
        _draft = State(initialValue: PaneLayoutDraft(initial, selection: session.editingOrigin))
    }

    private var ready: Bool {
        guard case .connected = session.connectionState,
              let layout = session.layoutMeta, layout.activeMode == 255,
              layout.windowID == initial.windowID, layout.layoutID == initial.layoutID,
              session.activeCarvedWindowID == initial.windowID, !session.isAwaitingFirstFrame,
              session.renderer != nil, layout.frameWidth > 0, layout.frameHeight > 0 else { return false }
        // The old cropped frame can still be in the decoder when the new metadata arrives.
        let pixels = session.videoPixelSize
        let aspect = CGFloat(layout.frameWidth) / CGFloat(layout.frameHeight)
        return pixels.height > 0 && abs(pixels.width / pixels.height / aspect - 1) < 0.02
    }

    private var resetTitle: String { L10n.t("恢复自动分栏", "Use Automatic Layout") }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if ready {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            Text(session.activeWindowSummary?.appName ?? L10n.adjustLayout)
                                .font(.title2.bold()).foregroundStyle(MoteUI.ink)
                                .padding(.horizontal, 20)
                            Text(L10n.t("拖动分界线，轻点选择默认区域", "Drag dividers. Tap to choose the default area."))
                                .font(.subheadline).foregroundStyle(MoteUI.secondary).padding(.horizontal, 20)
                            preview.padding(.vertical, 24)
                            commands
                            if initial.hasCustomLayout {
                                Button(resetTitle, role: .destructive) { confirmReset = true }
                                    .font(.callout.weight(.semibold))
                                    .frame(maxWidth: .infinity, minHeight: 48).padding(.top, 28)
                            }
                        }
                        .padding(.vertical, 28)
                    }
                } else {
                    // This editor replaces the workspace. It must submit a drawable
                    // before the first-frame guard can enable the dividers.
                    MetalVideoCanvas(renderer: session.renderer, visibleRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                         region: .full, revision: session.viewRevision)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay {
                            Rectangle().fill(.ultraThinMaterial)
                            ProgressView(L10n.connectingApp)
                        }
                        .allowsHitTesting(false)
                }
            }
            .background(MoteUI.background.ignoresSafeArea())
            .tint(MoteUI.blue)
            .toolbarBackground(MoteUI.background, for: .navigationBar)
            .navigationTitle(L10n.adjustLayout)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: onCancel) { Image(systemName: "chevron.left") }
                        .accessibilityLabel(L10n.cancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.done) {
                        onSave(draft.columns.map(\.end), draft.columns.map(\.split), draft.preferred)
                    }
                    .disabled(!ready)
                }
            }
            .confirmationDialog(resetTitle, isPresented: $confirmReset, titleVisibility: .visible) {
                Button(resetTitle, role: .destructive, action: onReset)
                Button(L10n.cancel, role: .cancel) {}
            } message: {
                Text(L10n.t("将删除这个应用在当前窗口尺寸下保存的分栏。", "This removes the saved layout for this app and window size."))
            }
        }
        .sensoryFeedback(.selection, trigger: draft.selected)
    }

    private var preview: some View {
        MetalVideoCanvas(renderer: session.renderer, visibleRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                         region: .full, revision: session.viewRevision)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .overlay {
                GeometryReader { geo in
                    let size = geo.size
                    ZStack(alignment: .topLeading) {
                        ForEach(draft.columns.indices, id: \.self) { i in
                            column(i, size: size)
                        }
                        ForEach(draft.columns.indices.dropLast(), id: \.self) { i in
                            divider(i, row: false, size: size)
                        }
                        ForEach(draft.columns.indices, id: \.self) { i in
                            if draft.columns[i].split > 0 {
                                divider(i, row: true, size: size)
                            }
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .coordinateSpace(name: "panePreview")
                }
            }
            .aspectRatio(session.videoPixelSize, contentMode: .fit)
            .frame(maxWidth: .infinity)
    }

    private func column(_ i: Int, size: CGSize) -> some View {
        let selected = draft.selected == i
        let isDefault = draft.preferred == i
        let width = CGFloat(draft.width(i)) * size.width
        return Button {
            draft.select(i)
            draft.makeDefault()
        } label: {
            Rectangle()
                .fill(selected ? Color.clear : MoteUI.navy.opacity(0.24))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(width: width, height: size.height)
        .position(x: CGFloat(draft.start(i)) * size.width + width * 0.5, y: size.height * 0.5)
        .accessibilityLabel(L10n.t("第 \(i + 1) 栏", "Column \(i + 1)"))
        .accessibilityValue(isDefault ? L10n.t("默认栏", "Default") : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func divider(_ i: Int, row: Bool, size: CGSize) -> some View {
        let fraction = row ? draft.columns[i].split : draft.columns[i].end
        let width = CGFloat(draft.width(i)) * size.width
        let x = row ? CGFloat(draft.start(i)) * size.width + width / 2 : CGFloat(fraction) * size.width
        let y = row ? CGFloat(fraction) * size.height : size.height / 2
        let title = row ? L10n.t("第 \(i + 1) 栏上下分隔", "Row divider in column \(i + 1)")
                        : L10n.t("第 \(i + 1) 栏右边界", "Right edge of column \(i + 1)")
        func move(_ next: Float) {
            if row { draft.moveRow(i, to: next) } else { draft.moveEdge(i, to: next) }
        }
        return Rectangle()
            .fill(MoteUI.blue)
            .frame(width: row ? width : 2, height: row ? 2 : size.height)
            .overlay {
                Capsule().fill(MoteUI.blue)
                    .frame(width: row ? 44 : 20, height: row ? 20 : 44)
                    .overlay {
                        Capsule().fill(.white).frame(width: row ? 14 : 4, height: row ? 4 : 14)
                    }
            }
            .shadow(color: .black.opacity(0.13), radius: 3)
            .frame(width: row ? width : 44, height: row ? 44 : size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("panePreview"))
                .updating($dragStart) { _, start, _ in
                    if start == nil { start = fraction }
                }
                .onChanged { value in
                    // Keep the original grab offset within the enlarged touch area.
                    let delta = row ? value.translation.height / max(1, size.height)
                                    : value.translation.width / max(1, size.width)
                    move((dragStart ?? fraction) + Float(delta))
                })
            .onTapGesture(coordinateSpace: .named("panePreview")) { point in
                let fraction = Float(point.x / max(1, size.width))
                draft.select(draft.columns.firstIndex { $0.end >= fraction } ?? draft.columns.count - 1)
                draft.makeDefault()
            }
            .position(x: x, y: y)
            .accessibilityElement()
            .accessibilityLabel(title)
            .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
            .accessibilityAdjustableAction { direction in
                move(fraction + (direction == .increment ? 0.01 : -0.01))
            }
    }

    private var commands: some View {
        let split = draft.columns[draft.selected].split > 0
        return VStack(alignment: .leading, spacing: 14) {
            Text(L10n.t("默认区域", "Default Area"))
                .font(.subheadline.weight(.semibold)).foregroundStyle(MoteUI.secondary)
            Menu {
                ForEach(draft.columns.indices, id: \.self) { index in
                    Button(L10n.t("第 \(index + 1) 栏", "Column \(index + 1)")) {
                        draft.select(index)
                        draft.makeDefault()
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "rectangle.split.3x1").foregroundStyle(MoteUI.blue)
                    Text(L10n.t("第 \(draft.preferred + 1) 栏", "Column \(draft.preferred + 1)"))
                        .foregroundStyle(MoteUI.ink).font(.callout.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.down").font(.caption).foregroundStyle(MoteUI.secondary)
                }
                .padding(.horizontal, 16).frame(minHeight: 53)
                .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 16))
            }
            HStack(spacing: 10) {
                Button { draft.splitColumn() } label: { command(L10n.t("左右分栏", "Split")) }
                    .disabled(!draft.canSplit)
                Button { draft.toggleRows() } label: {
                    command(split ? L10n.t("合并上下", "Join Rows") : L10n.t("上下分栏", "Split Rows"))
                }
                Menu {
                    if draft.selected > 0 {
                        Button(L10n.t("合并左栏", "Merge Left")) { draft.merge(left: true) }
                    }
                    if draft.selected < draft.columns.count - 1 {
                        Button(L10n.t("合并右栏", "Merge Right")) { draft.merge(left: false) }
                    }
                } label: { command(L10n.t("合并", "Merge")) }
                .disabled(draft.columns.count == 1)
            }
        }
        .padding(.horizontal, 20)
    }

    private func command(_ title: String) -> some View {
        Text(title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
    }
}
#endif
