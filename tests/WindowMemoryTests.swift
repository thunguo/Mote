import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@main
enum WindowMemoryTests {
    static func main() {
        typealias Window = WindowMemory.Window
        typealias Pane = WindowMemory.Pane
        typealias Viewport = WindowMemory.Viewport
        let first = Window(host: "A", id: 42, pid: 7, bundle: "bundle")
        let sibling = Window(host: "A", id: 43, pid: 7, bundle: "bundle")
        let other = Window(host: "A", id: 45, pid: 8, bundle: "another")
        let replacement = Window(host: "A", id: 42, pid: 31, bundle: "bundle")
        let remote = Window(host: "B", id: 42, pid: 7, bundle: "bundle")
        let left = Pane(role: "sidebar", parent: nil, bounds: CGRect(x: 0, y: 0.04, width: 0.20, height: 0.96), custom: false)
        let lower = Pane(role: "sub_bottom", parent: "main", bounds: CGRect(x: 0.2, y: 0.5, width: 0.8, height: 0.5), custom: false)
        let jitter = Pane(role: lower.role, parent: lower.parent, bounds: lower.bounds.offsetBy(dx: 0.002, dy: 0), custom: false)
        let different = Pane(role: lower.role, parent: "inspector", bounds: lower.bounds, custom: false)
        let moved = Pane(role: lower.role, parent: lower.parent, bounds: lower.bounds.offsetBy(dx: -0.2, dy: 0), custom: false)
        let manual = Pane(role: lower.role, parent: lower.parent, bounds: lower.bounds, custom: true)
        let zoom = WindowMemory.Camera(center: CGPoint(x: 0.3, y: 0.67), zoom: 2.4)
        var memory = WindowMemory()
        var quick = WindowMemory()
        let available = [first, sibling, other]
        quick.confirm(Viewport(window: first, pane: .entire))
        precondition(quick.previous(from: first, available: available) == nil)
        quick.confirm(Viewport(window: sibling, pane: .entire))
        precondition(quick.previous(from: sibling, available: available) == first)
        for invalid in [[sibling, other], [sibling, replacement], [sibling, remote], [first, sibling, first]] {
            precondition(quick.previous(from: sibling, available: invalid) == nil)
        }
        quick.confirm(Viewport(window: first, pane: lower))
        precondition(quick.previous(from: first, available: available) == sibling)
        precondition(quick.previous(from: sibling, available: available) == nil)
        quick.confirm(Viewport(window: other, pane: .entire))
        quick.retainOpen([sibling, other], on: "A")
        precondition(quick.previous(from: other, available: [sibling, other]) == nil)

        // Overview → directory → document → terminal. Back retraces only
        // confirmed destinations, even when the Mac reorders the panes.
        let upper = Pane(role: "sub_top", parent: "main",
                         bounds: CGRect(x: 0.2, y: 0.04, width: 0.8, height: 0.46), custom: false)
        let directory = Viewport(window: first, pane: left)
        let document = Viewport(window: first, pane: upper)
        let terminal = Viewport(window: first, pane: lower)
        let regions = [lower, left, upper]
        var trail = WindowMemory()
        trail.confirm(Viewport(window: first, pane: .entire))
        trail.confirm(directory)
        trail.confirm(document)
        trail.saveCamera(zoom, for: document)
        trail.confirm(terminal)
        trail.confirm(Viewport(window: first, pane: jitter))
        precondition(trail.backTarget(from: terminal, in: regions, wholeAvailable: true) == 2)
        precondition(trail.backTarget(from: document, in: regions, wholeAvailable: true) == nil)
        precondition(trail.backTarget(from: terminal, in: [upper, upper], wholeAvailable: true) == 249)
        precondition(trail.backTarget(from: terminal, in: [left, lower], wholeAvailable: false) == 255)
        for unrelated in [remote, replacement, sibling] {
            let wrongWindow = Viewport(window: unrelated, pane: lower)
            precondition(trail.goBack(from: wrongWindow, in: regions, wholeAvailable: true) == nil)
            var switched = trail
            switched.confirm(wrongWindow)
            precondition(switched.backTarget(from: wrongWindow, in: regions, wholeAvailable: true) == 249)
        }
        precondition(trail.goBack(from: terminal, in: regions, wholeAvailable: true) == 2)
        precondition(trail.backTarget(from: terminal, in: regions, wholeAvailable: true) == 2)
        var cancelled = trail
        cancelled.confirm(terminal)
        cancelled.confirm(document)
        precondition(cancelled.backTarget(from: document, in: regions, wholeAvailable: true) == 0)
        var superseded = trail
        superseded.confirm(directory)
        precondition(superseded.backTarget(from: directory, in: regions, wholeAvailable: true) == 0)
        superseded.retainOpen([replacement], on: "A")
        precondition(superseded.backTarget(from: directory, in: regions, wholeAvailable: true) == nil)
        trail.confirm(document)
        precondition(trail.camera(for: document) == zoom)
        precondition(trail.goBack(from: document, in: regions, wholeAvailable: true) == 1)
        trail.confirm(directory)
        precondition(trail.goBack(from: directory, in: regions, wholeAvailable: true) == 249)
        trail.confirm(Viewport(window: first, pane: .entire))
        precondition(trail.backTarget(from: directory, in: regions, wholeAvailable: true) == nil)
        precondition(trail.previousRegion(first, panes: regions) == 1)
        trail.confirm(Viewport(window: first, pane: manual))
        trail.confirm(directory)
        precondition(trail.backTarget(from: directory, in: [lower, left], wholeAvailable: true) == 249)
        precondition(trail.backTarget(from: directory, in: [manual, left], wholeAvailable: true) == 0)
        trail.clearBackPath()
        trail.confirm(directory)
        precondition(trail.backTarget(from: directory, in: regions, wholeAvailable: false) == 255)
        precondition(trail.camera(for: document) == zoom)
        for _ in 0..<12 {
            trail.confirm(document)
            trail.confirm(terminal)
        }
        var shown = terminal
        for _ in 0..<15 {
            let target = shown == terminal ? document : terminal
            precondition(trail.goBack(from: shown, in: regions, wholeAvailable: true) == regions.firstIndex(of: target.pane))
            trail.confirm(target)
            shown = target
        }
        precondition(trail.goBack(from: shown, in: regions, wholeAvailable: true) == 249)

        var temporary = WindowMemory()
        let saved = Viewport(window: first, pane: manual)
        temporary.confirm(saved)
        temporary.saveCamera(zoom, for: saved)
        precondition(temporary.resumeTarget(id: first.id, available: [sibling, first]) == first)
        for changed in [[replacement], [remote], [first, first], [sibling], []] {
            precondition(temporary.resumeTarget(id: first.id, available: changed) == nil)
        }
        temporary.confirm(Viewport(window: sibling, pane: .entire))
        precondition(temporary.resumeTarget(id: first.id, available: [first, sibling]) == nil)
        precondition(temporary.restore(first, panes: [left, manual], opening: .automatic, custom: true) == nil)
        precondition(temporary.restore(first, panes: [left, manual], opening: .resume, custom: true) == 1)
        precondition(temporary.restore(first, panes: [manual, manual], opening: .resume, custom: true) == nil)
        precondition(temporary.restore(replacement, panes: [manual], opening: .resume, custom: true) == nil)
        precondition(temporary.camera(for: saved) == zoom)
        temporary.retainOpen([sibling], on: first.host)
        precondition(temporary.restore(first, panes: [manual], opening: .resume, custom: true) == nil)
        precondition(temporary.camera(for: saved) == .init())

        let firstLower = Viewport(window: first, pane: lower)
        memory.confirm(firstLower)
        memory.saveCamera(zoom, for: firstLower)
        memory.confirm(Viewport(window: first, pane: .entire))
        let overview = Viewport(window: first, pane: .entire)
        memory.saveCamera(zoom, for: overview)
        precondition(memory.camera(for: overview) == zoom)
        memory.fitOverview(first, wholeAvailable: true)
        precondition(memory.camera(for: overview) == .init())
        precondition(memory.previousRegion(first, panes: [left, jitter]) == 1)
        precondition(memory.previousRegion(first, panes: [lower, jitter]) == nil)
        precondition(memory.previousRegion(sibling, panes: [lower]) == nil)
        precondition(memory.restore(first, panes: [lower], opening: .automatic, custom: false) == nil)
        precondition(memory.restore(first, panes: [lower], opening: .automatic, custom: false, wholeAvailable: true) == 249)
        precondition(memory.restore(first, panes: [lower], opening: .automatic, custom: true, wholeAvailable: true) == nil)
        precondition(memory.camera(for: firstLower) == zoom)
        memory.confirm(Viewport(window: first, pane: .whole))
        precondition(memory.restore(first, panes: [lower], opening: .automatic, custom: false, wholeAvailable: true) == nil)
        precondition(memory.restore(first, panes: [lower], opening: .automatic, custom: false) == 255)
        memory.confirm(firstLower)
        precondition(memory.restore(first, panes: [left, jitter], opening: .automatic, custom: false) == 1)
        precondition(memory.restore(first, panes: [lower, left], opening: .reconnect, custom: false) == 0)
        precondition(memory.restore(first, panes: [lower, left], opening: .explicit, custom: false) == nil)
        precondition(memory.restore(first, panes: [lower, jitter], opening: .automatic, custom: false) == nil)
        precondition(memory.restore(first, panes: [different, moved], opening: .automatic, custom: false) == nil)
        precondition(memory.camera(for: Viewport(window: first, pane: jitter)) == zoom)
        precondition(memory.camera(for: Viewport(window: first, pane: left)) == .init())
        for unrelated in [remote, replacement, sibling] {
            precondition(memory.restore(unrelated, panes: [lower], opening: .reconnect, custom: false) == nil)
            precondition(memory.camera(for: Viewport(window: unrelated, pane: lower)) == .init())
        }

        // A detail can reorder stacked regions or resize one edge. The same
        // role under a different parent, and two plausible matches, are unsafe.
        func resized(_ bounds: CGRect, custom: Bool = false) -> Pane {
            Pane(role: lower.role, parent: lower.parent, bounds: bounds, custom: custom)
        }
        let smaller = resized(CGRect(x: 0.2, y: 0.5, width: 0.64, height: 0.5))
        let near = resized(CGRect(x: 0.2, y: 0.5, width: 0.58, height: 0.5))
        let tiny = resized(CGRect(x: 0.2, y: 0.5, width: 0.25, height: 0.5))
        let shifted = resized(CGRect(x: 0.30, y: 0.5, width: 0.60, height: 0.5))
        let short = resized(CGRect(x: 0.2, y: 0.65, width: 0.8, height: 0.35))
        precondition(WindowMemory.returnIndex(for: lower, in: [different, moved, jitter]) == 2)
        precondition(WindowMemory.returnIndex(for: lower, in: [lower, jitter]) == nil)
        precondition(WindowMemory.returnIndex(for: lower, in: [smaller, near]) == nil)
        precondition(WindowMemory.returnIndex(for: lower, in: [shifted, short, tiny, different, manual]) == nil)
        precondition(WindowMemory.returnIndex(for: manual, in: [resized(smaller.bounds, custom: true)]) == nil)
        precondition(WindowMemory.returnIndex(for: .whole, in: [.whole]) == nil)
        precondition(WindowMemory.returnIndex(for: lower, in: []) == nil)
        let target = Viewport(window: first, pane: smaller)
        var inspector = WindowMemory()
        inspector.confirm(directory)
        inspector.confirm(target)
        inspector.confirm(Viewport(window: first, pane: Pane(role: "inspector", parent: nil,
            bounds: CGRect(x: 0.84, y: 0.04, width: 0.16, height: 0.96), custom: false)))
        precondition(inspector.prepareReturn(from: target, in: regions) == 0)
        inspector.confirm(terminal)
        precondition(inspector.backTarget(from: terminal, in: regions, wholeAvailable: true) == 1)
        var detailMemory = memory
        detailMemory.confirm(Viewport(window: first, pane: different))
        precondition(detailMemory.prepareReturn(from: firstLower, in: [different, smaller]) == 1)
        precondition(detailMemory.camera(for: target) == zoom)
        precondition(detailMemory.camera(for: Viewport(window: sibling, pane: smaller)) == .init())
        precondition(detailMemory.restore(first, panes: [different, smaller], opening: .reconnect, custom: false) == 0)
        detailMemory.confirm(target)
        detailMemory.saveCamera(.init(), for: target)
        precondition(detailMemory.prepareReturn(from: target, in: [lower]) == 0)
        precondition(detailMemory.camera(for: firstLower) == .init())
        precondition(memory.restore(first, panes: [smaller], opening: .reconnect, custom: false) == nil)

        // Opening an inspector while reading the main pane changes its right
        // edge, not the visit or the user's chosen relative camera.
        func area(_ role: String, _ x: CGFloat, _ width: CGFloat, _ height: CGFloat = 0.96) -> Pane {
            Pane(role: role, parent: nil, bounds: CGRect(x: x, y: 0.04, width: width, height: height), custom: false)
        }
        let main = area("main", 0.2, 0.8), narrow = area("main", 0.2, 0.64)
        let side = area("inspector", 0.84, 0.16)
        let wideView = Viewport(window: first, pane: main)
        let narrowView = Viewport(window: first, pane: narrow)
        let base = [left, main], expanded = [narrow, side, left]
        var live = WindowMemory()
        live.confirm(directory)
        live.confirm(wideView)
        live.saveCamera(zoom, for: wideView)
        var opening = live
        precondition(opening.reflow(first, active: 1, from: base, to: expanded) == 0)
        precondition(opening.camera(for: narrowView) == zoom)
        precondition(opening.restore(first, panes: expanded, opening: .reconnect, custom: false) == nil)
        opening.confirm(narrowView)
        precondition(opening.backTarget(from: narrowView, in: expanded, wholeAvailable: true) == 2)
        opening.saveCamera(.init(zoom: 1.75), for: narrowView)
        precondition(opening.reflow(first, active: 0, from: expanded, to: base) == 1)
        opening.confirm(wideView)
        precondition(opening.camera(for: wideView).zoom == 1.75)
        precondition(opening.backTarget(from: wideView, in: base, wholeAvailable: true) == 0)

        // A split does not replace its parent with a child. A later terminal
        // adjustment can move the shared edge while keeping a child's parent.
        var split = live
        let stacked = base + [upper, lower]
        precondition(split.reflow(first, active: 1, from: base, to: stacked) == 1)
        split.confirm(wideView)
        split.confirm(document)
        split.saveCamera(zoom, for: document)
        let tall = Pane(role: "sub_top", parent: "main", bounds: CGRect(x: 0.2, y: 0.04, width: 0.8, height: 0.61), custom: false)
        let changed = base + [short, tall]
        precondition(split.reflow(first, active: 2, from: stacked, to: changed) == 3)
        let tallView = Viewport(window: first, pane: tall)
        split.confirm(tallView)
        precondition(split.camera(for: tallView) == zoom)
        precondition(split.backTarget(from: tallView, in: changed, wholeAvailable: true) == 1)
        precondition(split.reflow(first, active: 3, from: changed, to: [left, tall]) == nil)
        precondition(split.reflow(first, active: 3, from: changed, to: base) == nil)

        // Keep the correct history when the main pane changes while the
        // sidebar is selected, and when one tap went through main to detail.
        var history = live
        history.confirm(directory)
        precondition(history.reflow(first, active: 0, from: base, to: expanded) == 2)
        history.confirm(directory)
        precondition(history.goBack(from: directory, in: expanded, wholeAvailable: true) == 0)
        history.confirm(narrowView)
        precondition(history.camera(for: narrowView) == zoom)
        history.confirm(Viewport(window: first, pane: side))
        precondition(history.prepareReturn(from: directory, in: base) == 0)
        history.confirm(directory)
        precondition(history.backTarget(from: directory, in: base, wholeAvailable: true) == 249)

        // Neither direction of an ambiguous mapping may transfer a camera.
        for ambiguous in [[narrow, area("main", 0.2, 0.58)], [main, narrow],
                          [area("main", 0.2, 0.5)], [area("main", 0.2, 0.62, 0.7)],
                          [area("main", 0.29, 0.71)], [area("sidebar", 0.2, 0.64)], [manual]] {
            precondition(live.reflow(first, active: 1, from: base, to: ambiguous) == nil)
        }
        precondition(live.reflow(first, active: 1, from: base + [main], to: expanded) == nil)
        for wrong in [replacement, sibling, remote] {
            precondition(live.reflow(wrong, active: 1, from: base, to: expanded) == nil)
        }
        precondition(live.camera(for: narrowView) == .init())
        precondition(live.camera(for: wideView) == zoom)

        // Manual visit to the right inspector from a zoomed lower pane.
        // Closing it widens the document and renumbers the terminal. The
        // same path must work on the local crop and on a new detail stream.
        let narrowStack = expanded + [smaller]
        let inspectorView = Viewport(window: first, pane: side)
        var visit = WindowMemory()
        visit.confirm(wideView)
        visit.confirm(terminal)
        visit.saveCamera(zoom, for: terminal)
        precondition(visit.reflow(first, active: 3, from: stacked, to: narrowStack) == 3)
        precondition(visit.inspectorVisit(from: target, origin: nil, to: 1, in: narrowStack) == nil)
        visit.confirm(target)
        guard let source = visit.inspectorVisit(from: target, origin: nil, to: 1, in: narrowStack) else {
            fatalError("expected a unique inspector with a confirmed terminal source")
        }
        precondition(source.origin == target)
        precondition(visit.closeInspector(source, in: first, from: narrowStack, to: stacked) == nil) // not presented yet
        for invalid in [narrowStack + [side], narrowStack + [smaller], narrowStack + [narrow],
                        narrowStack + [manual], [left, side, smaller], [narrow, side, left, different]] {
            precondition(visit.inspectorVisit(from: target, origin: nil, to: 1, in: invalid) == nil)
        }
        for i in [-1, 0, 2, 3, 4, 249] {
            precondition(visit.inspectorVisit(from: target, origin: nil, to: i, in: narrowStack) == nil)
        }
        for role in ["unknown", "input_area", "sub_top", "sub_bottom"] {
            let malformed = area(role, 0.2, 0.64)
            let orphan = Viewport(window: first, pane: malformed)
            var unrelated = WindowMemory()
            unrelated.confirm(orphan)
            precondition(unrelated.inspectorVisit(from: orphan, origin: nil, to: 1, in: [malformed, side]) == nil)
        }
        visit.confirm(inspectorView)
        // A pure resolution change confirms the same visit twice.
        var detailStream = visit
        detailStream.confirm(inspectorView)
        precondition(detailStream.closeInspector(source, in: first, from: narrowStack, to: narrowStack) == nil)
        for otherWindow in [remote, replacement, sibling] {
            precondition(detailStream.closeInspector(source, in: otherWindow, from: narrowStack, to: stacked) == nil)
        }
        for invalid in [stacked + [lower], stacked + [smaller], stacked + [main],
                        stacked + [manual], base, [left, main, different], [left, lower]] {
            precondition(detailStream.closeInspector(source, in: first, from: narrowStack, to: invalid) == nil)
        }
        // Two individually different old panes can converge on the same new one.
        let otherLower = resized(CGRect(x: 0.2, y: 0.5, width: 0.4, height: 0.5))
        let between = resized(CGRect(x: 0.2, y: 0.5, width: 0.52, height: 0.5))
        let previousPair = narrowStack + [otherLower]
        let merged = [left, narrow, between]
        precondition(source.isValid(in: previousPair) && source.isValid(in: merged))
        precondition(detailStream.closeInspector(source, in: first, from: previousPair, to: merged) == nil)
        precondition(detailStream.closeInspector(source, in: first, from: narrowStack, to: stacked) == 3)
        precondition(detailStream.camera(for: terminal) == zoom)
        detailStream.confirm(terminal)
        precondition(detailStream.backTarget(from: terminal, in: stacked, wholeAvailable: true) == 1)
        // Local reflow updates the breadcrumb before the return is confirmed.
        precondition(visit.reflow(first, active: 1, from: narrowStack, to: stacked) == nil)
        precondition(visit.closeInspector(source, in: first, from: narrowStack, to: stacked) == 3)
        visit.confirm(terminal)
        precondition(visit.camera(for: terminal) == zoom)
        precondition(visit.backTarget(from: terminal, in: stacked, wholeAvailable: true) == 1)
        precondition(visit.closeInspector(source, in: first, from: narrowStack, to: stacked) == nil)
        // Explicit movement, an unconfirmed Back or a stale owner wins.
        for movedTo in [directory, wideView, Viewport(window: first, pane: .entire), Viewport(window: replacement, pane: side)] {
            var away = detailStream
            away.confirm(inspectorView)
            away.confirm(movedTo)
            precondition(away.closeInspector(source, in: first, from: narrowStack, to: stacked) == nil)
        }
        var followed = WindowMemory()
        followed.confirm(directory)
        followed.confirm(narrowView)
        guard let followedSource = followed.inspectorVisit(from: narrowView, origin: directory,
                                                           to: 1, in: expanded) else { fatalError() }
        followed.confirm(inspectorView)
        var leaving = followed
        precondition(leaving.goBack(from: inspectorView, in: expanded, wholeAvailable: true) == 0)
        precondition(leaving.closeInspector(followedSource, in: first, from: expanded, to: base) == nil)
        precondition(followed.closeInspector(followedSource, in: first, from: expanded, to: base) == 0)
        followed.confirm(directory)
        precondition(followed.backTarget(from: directory, in: base, wholeAvailable: true) == 249)

        // A delayed gesture for the old pane must not overwrite its camera.
        let whole = Viewport(window: first, pane: .whole)
        memory.confirm(whole)
        memory.saveCamera(.init(), for: firstLower)
        precondition(memory.camera(for: firstLower) == zoom)
        precondition(memory.restore(first, panes: [], opening: .automatic, custom: false) == 255)
        precondition(memory.restore(first, panes: [left], opening: .explicit, custom: false) == nil)
        memory.confirm(Viewport(window: first, pane: manual))
        precondition(memory.restore(first, panes: [manual], opening: .automatic, custom: true) == nil)
        precondition(memory.restore(first, panes: [manual], opening: .reconnect, custom: true) == 0)
        precondition(memory.restore(first, panes: [lower], opening: .reconnect, custom: false) == nil)
        memory.confirm(firstLower)
        memory.saveCamera(.init(zoom: .nan), for: firstLower)
        precondition(memory.camera(for: firstLower) == zoom)
        memory.saveCamera(.init(), for: firstLower)
        precondition(memory.camera(for: firstLower) == .init())

        // Walking the ring must keep its order even as macOS changes z-order.
        let open = [first, sibling, other]
        precondition(memory.adjacent(to: first, delta: 1, available: open) == sibling)
        memory.confirm(Viewport(window: sibling, pane: left))
        precondition(memory.adjacent(to: sibling, delta: 1, available: [sibling, first, other]) == other)
        memory.confirm(Viewport(window: other, pane: left))
        precondition(memory.adjacent(to: other, delta: 1, available: open) == first)
        precondition(memory.adjacent(to: first, delta: -1, available: open) == other)
        precondition(memory.recent == [other, sibling, first])
        memory.confirm(Viewport(window: remote, pane: left))
        memory.retainOpen([replacement, sibling], on: "A")
        precondition(memory.recent == [remote, sibling])
        precondition(memory.restore(first, panes: [lower], opening: .automatic, custom: false) == nil)
        precondition(memory.adjacent(to: sibling, delta: 1, available: [sibling]) == nil)
        for id: UInt32 in 100...150 {
            let window = Window(host: "A", id: id, pid: 5, bundle: "app")
            memory.confirm(Viewport(window: window, pane: .whole))
        }
        precondition(memory.recent.count == 32)
        precondition(memory.restore(remote, panes: [left], opening: .reconnect, custom: false) == nil)

        let suite = "mote.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var favorites = FavoriteApps(host: "A", defaults: defaults)
        favorites.toggle("")
        favorites.toggle(first.bundle)
        precondition(FavoriteApps(host: "A", defaults: defaults).bundles == [first.bundle])
        precondition(FavoriteApps(host: "B", defaults: defaults).bundles.isEmpty)
        favorites.toggle(first.bundle)
        precondition(FavoriteApps(host: "A", defaults: defaults).bundles.isEmpty)
        print("WindowMemoryTests passed")
    }
}
