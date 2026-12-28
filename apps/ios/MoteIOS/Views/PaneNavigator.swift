#if os(iOS)
import SwiftUI

extension FfiWindowLayoutMetaState {
    /// Horizontal ordinals exclude both the drawer and the children.
    /// The editor, ribbon and map must agree even when wire order differs.
    var columnIndices: [Int] {
        panes.indices.filter { panes[$0].parentIndex == -1 && panes[$0].role != "rail_drawer" }
            .sorted {
                let a = panes[$0].boundsNorm.x, b = panes[$1].boundsNorm.x
                return a == b ? $0 < $1 : a < b
            }
    }

    func parentColumn(_ index: Int) -> Int {
        guard panes.indices.contains(index) else { return index }
        let parent = Int(panes[index].parentIndex)
        return panes.indices.contains(parent) ? parent : index
    }

    func children(of index: Int) -> [Int] {
        panes.indices.filter { Int(panes[$0].parentIndex) == index }
            .sorted { panes[$0].boundsNorm.y < panes[$1].boundsNorm.y }
    }

    func paneName(_ index: Int, includingParent: Bool = false) -> String {
        guard panes.indices.contains(index) else {
            return index == WindowMemory.entireWindow ? L10n.fullPane : L10n.t("内容区", "Content")
        }
        let parent = parentColumn(index)
        let label = L10n.localizePaneLabel(panes[index].label)
        guard parent != index else { return label }
        let position = panes[index].role == "sub_bottom" ? L10n.t("下半", "Bottom") : L10n.t("上半", "Top")
        let child = label.isEmpty || label == position ? position : position + " · " + label
        return includingParent ? L10n.localizePaneLabel(panes[parent].label) + " · " + child : child
    }
}

/// A local schematic. No thumbnail or second stream. Child panels are
/// drawn last and the full-size rows keep narrow targets reachable.
struct PaneNavigator: View {
    let layout: FfiWindowLayoutMetaState
    let selected: Int
    let choose: (Int) -> Void

    private var ordered: [Int] {
        let drawers = layout.panes.indices.filter { layout.panes[$0].role == "rail_drawer" }
        return drawers + layout.columnIndices.flatMap { [$0] + layout.children(of: $0) }
    }

    private func number(_ index: Int) -> Int? {
        layout.columnIndices.firstIndex(of: layout.parentColumn(index)).map { $0 + 1 }
    }

    private func spokenName(_ index: Int) -> String {
        let label = layout.paneName(index, includingParent: true)
        guard let ordinal = number(index) else { return label }
        let position = L10n.t("第 \(ordinal) 栏", "Column \(ordinal)")
        return label.hasPrefix(position) ? label : position + " · " + label
    }

    var body: some View {
        VStack(spacing: 0) {
            MoteSheetHeader(title: L10n.t("分栏地图", "Window Map"))
            ScrollView {
                VStack(spacing: 15) {
                    diagram.padding(4).accessibilityHidden(true)
                        .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 16))
                    VStack(spacing: 0) {
                        row(layout.overviewIndex)
                        ForEach(ordered, id: \.self) { index in
                            MoteUI.line.frame(height: 1).padding(.leading, 16)
                            row(index)
                        }
                    }
                    .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 18))
                }
                .padding(.horizontal, 20).padding(.bottom, 16)
            }
        }
        .background(MoteUI.background.ignoresSafeArea())
        .presentationDetents([.fraction(0.55), .large])
        .presentationDragIndicator(.visible)
    }

    private func row(_ index: Int) -> some View {
        Button {
            choose(index)
        } label: {
            HStack(spacing: 12) {
                if let number = number(index) {
                    Text(String(number)).font(.callout.monospacedDigit().weight(.medium))
                        .frame(width: 26)
                        .padding(.leading, layout.panes[index].parentIndex >= 0 ? 22 : 0)
                }
                Text(layout.paneName(index)).font(.subheadline.weight(.semibold))
                Spacer()
                if selected == index { Image(systemName: "checkmark") }
            }
            .foregroundStyle(selected == index ? MoteUI.blue : MoteUI.ink)
            .padding(.horizontal, 16).frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(spokenName(index))
        .accessibilityAddTraits(selected == index ? .isSelected : [])
    }

    private var diagram: some View {
        let width = CGFloat(layout.geometry?.windowWidth ?? Float(layout.frameWidth))
        let height = CGFloat(layout.geometry?.windowHeight ?? Float(layout.frameHeight))
        let indices = ordered
        return GeometryReader { proxy in
            let fit = min(proxy.size.width / max(width, 1), proxy.size.height / max(height, 1))
            let size = CGSize(width: width * fit, height: height * fit)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10).fill(MoteUI.surface)
                ForEach(indices, id: \.self) { index in
                    let pane = layout.panes[index]
                    let b = pane.boundsNorm
                    let rect = CGRect(x: CGFloat(b.x) * size.width, y: CGFloat(b.y) * size.height,
                                      width: CGFloat(b.width) * size.width, height: CGFloat(b.height) * size.height)
                    let selectedHere = selected == index
                    let parent = indices.contains { Int(layout.panes[$0].parentIndex) == index }
                    Button { choose(index) } label: {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(selectedHere ? MoteUI.blueSoft : MoteUI.background)
                            .overlay {
                                if min(rect.width, rect.height) > 22, !parent, let number = number(index) {
                                    Text(String(number))
                                        .font(.headline.monospacedDigit().bold())
                                        .foregroundStyle(selectedHere ? MoteUI.blue : MoteUI.secondary)
                                }
                            }
                            .padding(parent ? 1 : (pane.parentIndex >= 0 ? 4 : 2))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(width: max(0, rect.width), height: max(0, rect.height))
                    .position(x: rect.midX, y: rect.midY)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected == layout.overviewIndex ? MoteUI.blue : Color.clear,
                                  lineWidth: selected == layout.overviewIndex ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: 129)
    }
}
#endif
