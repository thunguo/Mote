#if os(iOS)
import SwiftUI

/// A local schematic. No thumbnail or second stream. Child panels are
/// drawn last and the full-size rows keep narrow targets reachable.
struct PaneNavigator: View {
    let layout: FfiWindowLayoutMetaState
    let selected: Int
    let choose: (Int) -> Void

    private var ordered: [Int] {
        let indices = layout.panes.indices
        func top(_ i: Int) -> Int {
            let p = Int(layout.panes[i].parentIndex)
            return indices.contains(p) ? p : i
        }
        return indices.sorted { a, b in
            let x = top(a), y = top(b)
            if x != y {
                let lhs = layout.panes[x].boundsNorm.x, rhs = layout.panes[y].boundsNorm.x
                return lhs == rhs ? x < y : lhs < rhs
            }
            if x == a || x == b { return a == x && a != b }
            return layout.panes[a].boundsNorm.y < layout.panes[b].boundsNorm.y
        }
    }

    private func name(_ index: Int) -> String {
        if index == layout.overviewIndex {
            return layout.geometry == nil ? L10n.t("内容区", "Content") : L10n.fullPane
        }
        return L10n.localizePaneLabel(layout.panes[index].label)
    }

    var body: some View {
        VStack(spacing: 0) {
            MoteSheetHeader(title: L10n.t("分栏地图", "Window Map"))
            ScrollView {
                VStack(spacing: 15) {
                    diagram.padding(4).accessibilityHidden(true)
                        .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 16))
                    VStack(spacing: 0) {
                        row(layout.overviewIndex, number: nil)
                        ForEach(Array(ordered.enumerated()), id: \.element) { position, index in
                            MoteUI.line.frame(height: 1).padding(.leading, 16)
                            row(index, number: position + 1)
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

    private func row(_ index: Int, number: Int?) -> some View {
        Button {
            choose(index)
        } label: {
            HStack(spacing: 12) {
                if let number {
                    Text(String(number)).font(.callout.monospacedDigit().weight(.medium))
                        .frame(width: 26)
                        .padding(.leading, layout.panes[index].parentIndex >= 0 ? 22 : 0)
                }
                Text(name(index)).font(.subheadline.weight(.semibold))
                Spacer()
                if selected == index { Image(systemName: "checkmark") }
            }
            .foregroundStyle(selected == index ? MoteUI.blue : MoteUI.ink)
            .padding(.horizontal, 16).frame(minHeight: 50)
            .contentShape(Rectangle())
        }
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
                                if min(rect.width, rect.height) > 22, !parent {
                                    Text(String((indices.firstIndex(of: index) ?? 0) + 1))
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
