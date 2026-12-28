import Foundation
import CoreGraphics

@main
enum HorizontalPaneTests {
    static let width = 660, height = 780

    /// Synthetic padded dividers, short consoles, inset frames and text-like
    /// rows. No images, AX calls, screen capture or user input are needed.
    static func scan(split: Int = 632, dark: Bool = false, indent: Int = 24,
                     gap: Int = 0, rule: Bool = false, emptyBottom: Bool = false,
                     stripes: Bool = false, preview: Bool = false, card: Bool = false) -> CGFloat? {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                var level = 235
                let below = y >= split
                let margin = below ? indent : 24
                let ink = x >= margin && x < width / 2 && (x - margin) % 11 < 6
                    && y % 24 > 6 && y % 24 < 16
                if stripes {
                    if y / 24 % 2 == 0 { level = 210 }
                } else if preview {
                    if y < split && x >= 17 && x < width - 138 { level = 250 }
                    if (split + 27..<height - 55).contains(y) && x >= 17 && x < width - 17 { level = 250 }
                    if (split + 6..<split + 18).contains(y) && (16..<115).contains(x) && x % 10 < 5 { level = 44 }
                } else if below && x >= gap && x < width - gap {
                    if rule {
                        if y == split { level = 130 }
                    } else if !card || y < split + 86 { level = 216 }
                }
                if (!below || !emptyBottom) && abs(y - split) > 4 && ink { level = 28 }
                let offset = (y * width + x) * 4
                for c in 0...2 { rgba[offset + c] = UInt8(dark ? 255 - level : level) }
            }
        }
        return VisualColumnDetector.analyzeHorizontalSplit(
            rgba: rgba, width: width, height: height, x0Norm: 0, x1Norm: 1,
            yStartNorm: 38 / CGFloat(height), windowHeightPt: CGFloat(height)
        ).map { $0.yNorm * CGFloat(height) }
    }

    static func main() {
        func near(_ actual: CGFloat?, _ expected: CGFloat) -> Bool {
            guard let actual else { return false }
            return abs(actual - expected) <= 3
        }
        precondition(near(scan(), 632))
        precondition(near(scan(dark: true, gap: 18), 632))
        precondition(near(scan(split: 478, indent: 68, rule: true), 478))
        precondition(near(scan(split: 430, emptyBottom: true, preview: true), 430))
        precondition(scan(split: 699) == nil) // Toolbar / low input field
        precondition(scan(emptyBottom: true) == nil)
        precondition(scan(stripes: true) == nil)
        precondition(scan(rule: true) == nil) // Rule between paragraphs
        precondition(scan(split: 532, gap: 22, card: true) == nil)

        // Structural AX hints are in global screen points. Visual geometry
        // and OCR are normalized to the full window including its title bar.
        let window = CGRect(x: -1200, y: 41, width: 1000, height: 800)
        let parent = DecomposedRegion(role: .main, label: "Main",
            rect: CGRect(x: -1000, y: 81, width: 800, height: 760),
            normRect: CGRect(x: 0.2, y: 0.05, width: 0.8, height: 0.95),
            axRole: "AXGroup", axSubrole: "")
        let sidebar = DecomposedRegion(role: .sidebar, label: "Sidebar",
            rect: CGRect(x: -1200, y: 81, width: 200, height: 760),
            normRect: CGRect(x: 0, y: 0.05, width: 0.2, height: 0.95),
            axRole: "AXGroup", axSubrole: "")
        let edge = VisualHorizontalSplit(columnIndex: 0, yNorm: 0.60, score: 1, kind: "tint")
        func panes(_ hints: HorizontalPaneHints, columns: [(CGFloat, CGFloat)] = [],
                   text: [VisualTextBox] = [], upper: CGRect? = nil) -> [DecomposedRegion] {
            WindowDecomposer.attachHorizontalSubPanes(
                to: [sidebar, parent], visualSplits: [edge], visualCols: columns, hints: hints,
                axCuts: hints.boundaries(in: window), windowFrame: window, textBoxes: text, scrollUpperPane: upper)
        }
        var hints = HorizontalPaneHints()
        let upper = CGRect(x: -1000, y: 81, width: 800, height: 580)
        let lines = [0.25, 0.72, 0.81, 0.91].map {
            VisualTextBox(rectNorm: CGRect(x: 0.3, y: $0, width: 0.4, height: 0.022), text: "")
        }
        let motion = panes(hints, text: lines, upper: upper)
        precondition(motion.count == 2 && motion.allSatisfy { $0.axSubrole == "scroll-horizontal" && $0.parentIndex == 1 })
        precondition(motion[0].rect == upper && motion[0].rect.union(motion[1].rect) == parent.rect)
        precondition(panes(hints, text: [], upper: upper).isEmpty)
        precondition(panes(hints, text: Array(lines.prefix(3)), upper: upper).isEmpty)
        precondition(panes(hints, text: lines, upper: upper.offsetBy(dx: 30, dy: 0)).isEmpty)
        let clipped = VisualTextBox(rectNorm: CGRect(x: 0.18, y: 0.76, width: 0.04, height: 0.025), text: "")
        precondition(panes(hints, text: lines + [clipped], upper: upper).isEmpty)
        var composer = HorizontalPaneHints()
        composer.observe(role: "AXTextArea", rect: CGRect(x: -965, y: 681, width: 710, height: 136))
        precondition(panes(composer, text: lines, upper: upper).isEmpty)
        var expanded = HorizontalPaneHints()
        expanded.observe(role: "AXTextArea", rect: CGRect(x: -965, y: 511, width: 710, height: 306))
        precondition(expanded.isComposer(in: parent.rect, cut: 500, motionOnly: true))
        precondition(panes(hints, columns: [(0.2, 1)], text: lines, upper: upper).first?.axSubrole == "tint")
        precondition(panes(hints, columns: [(0.2, 0.6)]).isEmpty) // Only half a parent
        precondition(panes(hints, columns: [(0.2, 1)]).count == 2)
        hints.observe(role: "AXSplitter", rect: CGRect(x: -999, y: 690, width: 798, height: 2))
        precondition(panes(hints, upper: upper).first?.axSubrole == "ax-horizontal")
        let pair = panes(hints, columns: [(0.2, 1)])
        precondition(pair.count == 2 && pair.allSatisfy { $0.parentIndex == 1 })
        precondition(pair[0].role == .subTop && pair[1].role == .subBottom)
        precondition(pair[0].rect.maxY == 691 && pair[1].rect.minY == 691)
        precondition(pair[0].rect.union(pair[1].rect) == parent.rect && pair[1].rect.height == 150)
        precondition(near(pair[1].normRect.minY * 800, 650))
        let crossing = VisualTextBox(rectNorm: CGRect(x: 0.188, y: 0.804, width: 0.021, height: 0.018), text: "")
        precondition(panes(hints, text: [crossing]).isEmpty)
        hints.observe(role: "AXTextArea", rect: CGRect(x: -965, y: 711, width: 710, height: 106))
        precondition(panes(hints).isEmpty)

        var scrolls = HorizontalPaneHints()
        scrolls.observe(role: "AXScrollArea", rect: CGRect(x: -984, y: 86, width: 772, height: 545))
        scrolls.observe(role: "AXList", rect: CGRect(x: -1180, y: 634, width: 126, height: 180))
        precondition(panes(scrolls).isEmpty)
        scrolls.observe(role: "AXScrollArea", rect: CGRect(x: -980, y: 652, width: 764, height: 167))
        precondition(panes(scrolls).first?.rect.maxY == 631)
        print("Horizontal visual, AX, text guard and parent geometry tests passed")
    }
}
