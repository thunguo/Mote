import CoreGraphics
import Foundation
import SemanticEngine

@main
enum SavedPaneLayoutTests {
    static func main() {
        let layout = SavedPaneLayout(rightEdges: [0.25, 0.75, 1], splits: [0, 0.75, 0], preferred: 2)
        let window = CGRect(x: -1500, y: 70, width: 1200, height: 850)
        let panes = layout.panes(window: window, top: 50)
        precondition(panes.count == 5 && panes[1].role == .main)
        precondition(panes[0].rect == CGRect(x: -1500, y: 120, width: 300, height: 800))
        precondition(panes[3].rect == CGRect(x: -1200, y: 120, width: 600, height: 600))
        precondition(panes[4].parentIndex == 1 && panes[4].role == .subBottom)
        precondition(panes[4].rect.maxY == window.maxY && panes[4].normRect.maxY == 1)
        for bad in [[Float.nan, 1], [0.94, 1], [0.6, 0.5], [0.05, 1], [0.4, 0.99]] {
            precondition(!SavedPaneLayout(rightEdges: bad, splits: [0,0], preferred: 0).isValid)
        }
        precondition(!SavedPaneLayout(rightEdges: [1], splits: [], preferred: 0).isValid)
        precondition(!SavedPaneLayout(rightEdges: [1], splits: [0.3], preferred: 1).isValid)
        precondition(!SavedPaneLayout(rightEdges: [1], splits: [.infinity], preferred: 0).isValid)
        let suite = "app.mote.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PaneLayoutStore(defaults: defaults)
        let portrait = CGSize(width: 480, height: 860)
        let near = CGSize(width: 1215, height: 830)
        store.set(layout, bundle: "test.app", size: window.size, top: 50)
        precondition(PaneLayoutStore(defaults: defaults).lookup("test.app", size: near) == layout)
        precondition(store.lookup("test.app", size: portrait) == nil)
        precondition(store.lookup("other.app", size: near) == nil)
        let profile = store.profile("test.app", size: near)!
        precondition(profile.schemaVersion == 1 && profile.bundleID == "test.app")
        precondition(profile.geometry.windowSizePoints == window.size)
        precondition(profile.geometry.contentInWindowPoints == CGRect(x: 0, y: 50, width: 1200, height: 800))
        let confirmed = profile.confirmed!.confirmedRegions
        precondition(confirmed.allSatisfy { $0.role == "unknown" })
        precondition(confirmed[4].parent == 1 && confirmed[3].parent == 1 && confirmed[2].parent == nil)
        for (i, region) in confirmed.enumerated() {
            let geometry = profile.geometry
            let normalized = geometry.windowUnitRect(fromContent: region.contentUnitRect)
            precondition(normalized == panes[i].normRect)
            let roundtrip = geometry.contentUnitRect(fromWindow: normalized)
            let expected = region.contentUnitRect
            precondition(abs(roundtrip.minX - expected.minX) < 1e-8 && abs(roundtrip.minY - expected.minY) < 1e-8)
            precondition(abs(roundtrip.width - expected.width) < 1e-8 && abs(roundtrip.height - expected.height) < 1e-8)
        }
        precondition(!PaneGeometry(window: portrait, top: 900).isValid)
        store.set(layout, bundle: "test.app", size: portrait, top: 40)
        store.set(nil, bundle: "test.app", size: near, top: 48)
        precondition(store.lookup("test.app", size: window.size) == nil)
        precondition(store.lookup("test.app", size: portrait) == layout)
        // Two adjacent profiles can be within 5% of the same third size.
        let a = CGSize(width: 1000, height: 800), b = CGSize(width: 1080, height: 800)
        let overlap = CGSize(width: 1035, height: 800)
        store.set(layout, bundle: "overlap", size: a, top: 50)
        store.set(layout, bundle: "overlap", size: b, top: 50)
        store.set(nil, bundle: "overlap", size: overlap, top: 50)
        precondition(store.lookup("overlap", size: overlap) == nil)
        precondition(store.lookup("overlap", size: b) == layout)
        print("Mac layout validation, geometry, persistence and selective reset passed")
    }
}
