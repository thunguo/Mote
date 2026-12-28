import CoreGraphics
import Foundation
import SemanticEngine

/// v1 uses top-left origins, rightward x and downward y. All positions are
/// window-local macOS points, except the unit-square inputs and outputs.
struct PaneGeometry: Codable, Equatable {
    let windowSizePoints: CGSize
    let contentInWindowPoints: CGRect

    init(window: CGSize, top: CGFloat) {
        windowSizePoints = window
        contentInWindowPoints = CGRect(x: 0, y: top, width: window.width, height: window.height - top)
    }

    var isValid: Bool {
        let window = CGRect(origin: .zero, size: windowSizePoints)
        return !window.isEmpty && contentInWindowPoints.size.width > 0 && contentInWindowPoints.size.height > 0
            && window.contains(contentInWindowPoints)
    }

    func windowUnitRect(fromContent rect: CGRect) -> CGRect {
        let c = contentInWindowPoints, w = windowSizePoints
        return CGRect(x: (c.minX + rect.minX * c.width) / w.width, y: (c.minY + rect.minY * c.height) / w.height,
                      width: rect.width * c.width / w.width, height: rect.height * c.height / w.height)
    }

    func contentUnitRect(fromWindow rect: CGRect) -> CGRect {
        let c = contentInWindowPoints, w = windowSizePoints
        return CGRect(x: (rect.minX * w.width - c.minX) / c.width, y: (rect.minY * w.height - c.minY) / c.height,
                      width: rect.width * w.width / c.width, height: rect.height * w.height / c.height)
    }
}

/// Only committed boundaries. A split at index i creates two children of column i.
/// The preferred opening column is a navigation choice, never a semantic label.
struct SavedPaneLayout: Codable, Equatable {
    let rightEdges: [Float]
    let splits: [Float]
    let preferred: Int

    var isValid: Bool {
        guard (1...6).contains(rightEdges.count), rightEdges.last == 1,
              splits.count == rightEdges.count, rightEdges.indices.contains(preferred) else { return false }
        var previous: Float = 0
        for (edge, split) in zip(rightEdges, splits) {
            guard edge.isFinite, edge <= 1, edge - previous >= 0.09999,
                  split == 0 || (0.09999...0.90001).contains(split) else { return false }
            previous = edge
        }
        return true
    }

    struct ConfirmedRegion {
        let contentUnitRect: CGRect
        let parent: Int?
        // No semantic labels are collected by the layout editor.
        let role = "unknown"
    }

    var confirmedRegions: [ConfirmedRegion] {
        guard isValid else { return [] }
        var regions = rightEdges.indices.map { i in
            let left = i == 0 ? 0 : CGFloat(rightEdges[i - 1])
            let rect = CGRect(x: left, y: 0, width: CGFloat(rightEdges[i]) - left, height: 1)
            return ConfirmedRegion(contentUnitRect: rect, parent: nil)
        }
        for (i, split) in splits.enumerated() where split > 0 {
            let rect = regions[i].contentUnitRect
            let pair = rect.divided(atDistance: CGFloat(split), from: .minYEdge)
            regions.append(ConfirmedRegion(contentUnitRect: pair.slice, parent: i))
            regions.append(ConfirmedRegion(contentUnitRect: pair.remainder, parent: i))
        }
        return regions
    }

    func panes(window: CGRect, top: CGFloat) -> [DecomposedRegion] {
        let geometry = PaneGeometry(window: window.size, top: top)
        let regions = confirmedRegions
        guard geometry.isValid, !regions.isEmpty else { return [] }
        // Navigation-only heuristics never flow back into the saved geometry.
        let main = rightEdges.indices.max { regions[$0].contentUnitRect.width < regions[$1].contentUnitRect.width } ?? 0
        return regions.enumerated().map { i, region in
            let norm = geometry.windowUnitRect(fromContent: region.contentUnitRect)
            let rect = CGRect(x: window.minX + norm.minX * window.width, y: window.minY + norm.minY * window.height,
                              width: norm.width * window.width, height: norm.height * window.height)
            let role: DecomposedRegionRole
            let label: String
            if region.parent != nil {
                let upper = region.contentUnitRect.minY == 0
                role = upper ? .subTop : .subBottom
                label = upper ? "Top" : "Bottom"
            } else {
                role = i == main ? .main : (i < main ? .sidebar : .inspector)
                label = "Column \(i + 1)"
            }
            return DecomposedRegion(role: role, label: label, rect: rect, normRect: norm,
                                    axRole: "", axSubrole: "", parentIndex: region.parent ?? -1)
        }
    }
}

/// Local layout preferences only. No image, title, AX text, or event history.
struct PaneLayoutStore {
    var defaults: UserDefaults = .standard

    struct Profile: Codable {
        let schemaVersion: Int
        let bundleID: String
        let geometry: PaneGeometry
        let confirmed: SavedPaneLayout? // nil is an explicit reset in overlapping size ranges.

        func distance(to other: CGSize) -> CGFloat {
            let size = geometry.windowSizePoints
            return max(abs(size.width - other.width) / max(1, other.width),
                       abs(size.height - other.height) / max(1, other.height))
        }
    }

    private func key(_ bundle: String) -> String { "mote.host.layout.v1." + bundle }

    private func profiles(_ bundle: String) -> [Profile] {
        guard !bundle.isEmpty, let data = defaults.data(forKey: key(bundle)),
              let saved = try? JSONDecoder().decode([Profile].self, from: data) else { return [] }
        return saved.filter {
            $0.schemaVersion == 1 && $0.bundleID == bundle && $0.geometry.isValid && $0.confirmed?.isValid != false
        }
    }

    private func nearest(_ items: [Profile], _ size: CGSize) -> Int? {
        let index = items.indices.min { items[$0].distance(to: size) < items[$1].distance(to: size) }
        guard let index, items[index].distance(to: size) <= 0.05 else { return nil }
        return index
    }

    func profile(_ bundle: String, size: CGSize) -> Profile? {
        let items = profiles(bundle)
        return nearest(items, size).map { items[$0] }
    }

    func lookup(_ bundle: String, size: CGSize) -> SavedPaneLayout? {
        profile(bundle, size: size)?.confirmed
    }

    func set(_ layout: SavedPaneLayout?, bundle: String, size: CGSize, top: CGFloat) {
        let geometry = PaneGeometry(window: size, top: top)
        guard !bundle.isEmpty, geometry.isValid, layout?.isValid != false else { return }
        var items = profiles(bundle)
        if let index = nearest(items, size) { items.remove(at: index) }
        if layout != nil || nearest(items, size) != nil {
            items.insert(Profile(schemaVersion: 1, bundleID: bundle, geometry: geometry, confirmed: layout), at: 0)
        }
        if !items.contains(where: { $0.confirmed != nil }) {
            defaults.removeObject(forKey: key(bundle))
        } else if let data = try? JSONEncoder().encode(Array(items.prefix(8))) {
            defaults.set(data, forKey: key(bundle))
        }
    }
}
