import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// CGWindowIDs may be recycled. Keep window state in memory, scoped to an endpoint and process.
struct WindowMemory {
    static let entireWindow = 249
    static let contentOnly = 255

    struct Window: Hashable {
        let host: String
        let id: UInt32
        let pid: Int32
        let bundle: String
    }

    struct Pane: Equatable {
        let role: String
        let parent: String?
        let bounds: CGRect
        let custom: Bool

        // Keep the legacy content crop distinct from the true window so a
        // zoom or delayed layout edit cannot be replayed in a different space.
        static let entire = Self(role: "window", parent: nil, bounds: .zero, custom: false)
        static let whole = Self(role: "full", parent: nil, bounds: .zero, custom: false)

        // Pane indices and layout IDs can change on each decomposition. Match the actual region,
        // allowing small detection jitter while rejecting a different panel of the same kind.
        func matches(_ other: Self) -> Bool {
            guard role == other.role, parent == other.parent, custom == other.custom else { return false }
            let tolerance: CGFloat = custom ? 0.001 : 0.04
            return abs(bounds.minX - other.bounds.minX) < tolerance
                && abs(bounds.minY - other.bounds.minY) < tolerance
                && abs(bounds.maxX - other.bounds.maxX) < tolerance
                && abs(bounds.maxY - other.bounds.maxY) < tolerance
        }

        fileprivate func uniqueIndex(in panes: [Self]) -> Int? {
            let matches = panes.indices.filter { self.matches(panes[$0]) }
            return matches.count == 1 ? matches.first : nil
        }

        fileprivate func uniqueParent(in panes: [Self]) -> Int? {
            guard let parent else { return nil }
            let candidates = panes.indices.filter { i in
                let p = panes[i]
                return p.parent == nil && p.role == parent
                    && p.bounds.insetBy(dx: -0.001, dy: -0.001).contains(bounds)
            }
            return candidates.count == 1 ? candidates.first : nil
        }

        // A side inspector can change one horizontal edge. Require the other three
        // edges to stay put so a newly inserted column or stacked pane cannot steal focus.
        fileprivate func matchesResized(_ other: Self) -> Bool {
            guard !custom, !other.custom, role == other.role, parent == other.parent,
                  !bounds.isEmpty, !other.bounds.isEmpty,
                  abs(bounds.minY - other.bounds.minY) < 0.04,
                  abs(bounds.maxY - other.bounds.maxY) < 0.04,
                  abs(bounds.minX - other.bounds.minX) < 0.04 ||
                  abs(bounds.maxX - other.bounds.maxX) < 0.04 else { return false }
            let overlap = bounds.intersection(other.bounds).width
            return overlap / max(bounds.width, other.bounds.width) >= 0.70
        }

        // Only a live layout update can resize a pane under the current
        // camera. Keep the left edge and three edges overall. The lower
        // half of a split is anchored to the bottom instead of the top.
        fileprivate func liveIndex(in panes: [Self]) -> Int? {
            let candidates = panes.indices.filter { i in
                let other = panes[i]
                if matches(other) { return true }
                guard !custom, !other.custom, role == other.role, parent == other.parent,
                      ["main", "sidebar"].contains(parent ?? role),
                      parent == nil || role == "sub_top" || role == "sub_bottom",
                      !bounds.isEmpty, !other.bounds.isEmpty,
                      abs(bounds.minX - other.bounds.minX) < 0.04 else { return false }
                let top = abs(bounds.minY - other.bounds.minY) < 0.04
                let bottom = abs(bounds.maxY - other.bounds.maxY) < 0.04
                guard role == "sub_bottom" ? bottom : top else { return false }
                let overlap = bounds.intersection(other.bounds)
                return (top && bottom || abs(bounds.maxX - other.bounds.maxX) < 0.04)
                    && overlap.width >= 0.70 * max(bounds.width, other.bounds.width)
                    && overlap.height >= 0.70 * max(bounds.height, other.bounds.height)
            }
            return candidates.count == 1 ? candidates.first : nil
        }
    }

    struct Viewport: Equatable {
        let window: Window
        let pane: Pane
    }

    struct Camera: Equatable {
        var center = CGPoint(x: 0.5, y: 0.5)
        var zoom: CGFloat = 1
    }

    enum Opening { case automatic, explicit, resume, reconnect }

    private(set) var recent: [Window] = []
    private var lastPartner: Window?
    private var selected: [Window: Pane] = [:]
    private var lastRegion: [Window: Pane] = [:]
    private var cameras: [Window: [(pane: Pane, camera: Camera)]] = [:]
    private var swipeOrder: [Window] = []
    // Only the active visit has a Back stack. The last entry is the displayed pane.
    private var backPath: [Viewport] = []
    private var pendingBack: (pane: Pane, count: Int)?

    /// An interrupted connection cannot authorize a reused number. Require
    /// the same last displayed window in a fresh snapshot from this host.
    func resumeTarget(id: UInt32, available: [Window]) -> Window? {
        guard let last = recent.first, last.id == id else { return nil }
        let matches = available.filter { $0.id == id }
        return matches == [last] ? last : nil
    }

    // Only the two last confirmed visits can be toggled. A missing or
    // recycled sibling must not make the shortcut open a third document.
    func previous(from current: Window, available: [Window]) -> Window? {
        guard recent.first == current, recent.count >= 2,
              resumeTarget(id: current.id, available: available) == current else { return nil }
        let prior = recent[1]
        guard lastPartner == prior, prior.host == current.host, prior.id != current.id,
              available.filter({ $0.id == prior.id }) == [prior] else { return nil }
        return prior
    }

    mutating func retainOpen(_ windows: [Window], on host: String) {
        let available = Set(windows)
        for window in recent where window.host == host && !available.contains(window) {
            forget(window)
        }
        swipeOrder.removeAll { !available.contains($0) }
    }

    private mutating func forget(_ window: Window) {
        if lastPartner == window || recent.first == window { lastPartner = nil }
        if backPath.last?.window == window { clearBackPath() }
        recent.removeAll { $0 == window }
        selected[window] = nil
        lastRegion[window] = nil
        cameras[window] = nil
    }

    mutating func confirm(_ viewport: Viewport) {
        let window = viewport.window
        if window != recent.first {
            lastPartner = recent.first
            recent.removeAll { $0 == window }
            recent.insert(window, at: 0)
            if recent.count > 32, let oldest = recent.last { forget(oldest) }
        }
        selected[window] = viewport.pane
        guard viewport.pane != .entire, viewport.pane != .whole else {
            clearBackPath()
            return
        }
        lastRegion[window] = viewport.pane
        if backPath.last?.window != window { clearBackPath() }
        defer { pendingBack = nil }
        if backPath.last?.pane.matches(viewport.pane) == true {
            // Repeated metadata may refine the geometry without moving the user.
            backPath[backPath.count - 1] = viewport
            return
        }
        if let pendingBack, pendingBack.pane.matches(viewport.pane), backPath.count >= pendingBack.count {
            backPath.removeLast(pendingBack.count)
        }
        backPath.append(viewport)
        if backPath.count > 16 { backPath.removeFirst() }
    }

    mutating func clearBackPath() {
        backPath.removeAll()
        pendingBack = nil
    }

    /// A missing or ambiguous parent leads to the overview of this window.
    /// Only Back from that overview may leave the workspace.
    func backTarget(from current: Viewport, in panes: [Pane], wholeAvailable: Bool) -> Int? {
        guard let shown = backPath.last, shown.window == current.window,
              shown.pane.matches(current.pane) else { return nil }
        guard let previous = backPath.dropLast().last,
              let index = previous.pane.uniqueIndex(in: panes),
              !current.pane.matches(panes[index]) else {
            return wholeAvailable ? Self.entireWindow : Self.contentOnly
        }
        return index
    }

    /// A superseding selection may win before the requested pane reaches the screen.
    /// Consume the history only in confirm, after verifying the actual destination.
    mutating func goBack(from current: Viewport, in panes: [Pane], wholeAvailable: Bool) -> Int? {
        guard let index = backTarget(from: current, in: panes, wholeAvailable: wholeAvailable) else { return nil }
        pendingBack = panes.indices.contains(index) ? (panes[index], 2) : nil
        return index
    }

    func previousRegion(_ window: Window, panes: [Pane]) -> Int? {
        lastRegion[window]?.uniqueIndex(in: panes)
    }

    /// The caller checks for an uninterrupted whole-window stream or
    /// the close of a confirmed inspector. Rebase the existing visit
    /// and its ancestors without pushing a navigation step or confirming
    /// the new view before it is presented.
    mutating func reflow(_ window: Window, active: Int, from old: [Pane], to new: [Pane]) -> Int? {
        guard recent.first == window, old.indices.contains(active),
              selected[window]?.matches(old[active]) == true, pendingBack == nil,
              !old.contains(where: { $0.custom }), !new.contains(where: { $0.custom }) else { return nil }
        var mapped: [Int: Int] = [:]
        for i in old.indices {
            guard let j = old[i].liveIndex(in: new), new[j].liveIndex(in: old) == i else { continue }
            mapped[i] = j
        }
        // A child must still be contained by its own uniquely matched parent.
        for i in old.indices where old[i].parent != nil {
            guard let j = mapped[i], let a = old[i].uniqueParent(in: old),
                  let b = new[j].uniqueParent(in: new), mapped[a] == b else {
                mapped[i] = nil
                continue
            }
        }
        for i in backPath.indices where backPath[i].window == window {
            let prior = backPath[i]
            guard let source = prior.pane.uniqueIndex(in: old), let target = mapped[source],
                  !prior.pane.matches(new[target]) else { continue }
            let next = Viewport(window: window, pane: new[target])
            storeCamera(camera(for: prior), for: next)
            backPath[i] = next
        }
        return mapped[active]
    }

    func restore(_ window: Window, panes: [Pane], opening: Opening, custom: Bool, wholeAvailable: Bool = false) -> Int? {
        guard opening != .explicit, !custom || opening == .reconnect || opening == .resume,
              let saved = selected[window] else { return nil }
        if saved == .entire { return wholeAvailable ? Self.entireWindow : nil }
        if saved == .whole { return wholeAvailable ? nil : Self.contentOnly }
        return saved.uniqueIndex(in: panes)
    }

    /// One temporary excursion, scoped to a confirmed document. A dedicated
    /// detail capture can change the stream ID without changing the visit.
    struct InspectorVisit {
        let origin: Viewport
        let inspector: Pane
        fileprivate let parent: Pane?

        func isValid(in panes: [Pane]) -> Bool {
            guard !panes.contains(where: { $0.custom }),
                  let i = WindowMemory.returnIndex(for: origin.pane, in: panes) else { return false }
            let inspectors = panes.filter { $0.role == "inspector" }
            guard inspectors.isEmpty || (inspectors.count == 1 && inspector.matches(inspectors[0])) else { return false }
            guard let parent else { return panes[i].parent == nil }
            guard let owner = panes[i].uniqueParent(in: panes) else { return false }
            return WindowMemory.returnIndex(for: parent, in: panes) == owner
        }
    }

    func inspectorVisit(from current: Viewport, origin: Viewport?, to index: Int, in panes: [Pane]) -> InspectorVisit? {
        let source = origin ?? current
        guard source.window == current.window, recent.first == current.window,
              pendingBack == nil, backPath.last == current, selected[current.window] == current.pane,
              panes.indices.contains(index), panes[index].role == "inspector", panes[index].parent == nil,
              !source.pane.bounds.isEmpty, !panes[index].bounds.isEmpty,
              ["main", "sidebar", "nav_rail", "rail_drawer"].contains(source.pane.parent ?? source.pane.role),
              source.pane.parent == nil || ["sub_top", "sub_bottom"].contains(source.pane.role),
              let i = Self.returnIndex(for: source.pane, in: panes) else { return nil }
        // An automatic sidebar → document → inspector path keeps the initial
        // sidebar. A manual selection always uses the last confirmed pane.
        let shown = Viewport(window: current.window, pane: panes[i])
        guard backPath.suffix(2).contains(shown) else { return nil }
        let visit = InspectorVisit(origin: shown, inspector: panes[index],
                                   parent: shown.pane.uniqueParent(in: panes).map { panes[$0] })
        return visit.isValid(in: panes) ? visit : nil
    }

    mutating func closeInspector(_ visit: InspectorVisit, in window: Window, from old: [Pane], to next: [Pane]) -> Int? {
        guard visit.origin.window == window, recent.first == window, pendingBack == nil,
              let shown = backPath.last, shown.window == window, selected[window] == shown.pane,
              shown.pane.matches(visit.inspector), let inspector = shown.pane.uniqueIndex(in: old),
              !next.contains(where: { $0.role == "inspector" }),
              visit.isValid(in: old), visit.isValid(in: next),
              let i = Self.returnIndex(for: visit.origin.pane, in: old),
              let j = Self.returnIndex(for: visit.origin.pane, in: next),
              Self.returnIndex(for: next[j], in: old) == i else { return nil }
        if let parent = visit.parent {
            guard let a = Self.returnIndex(for: parent, in: old), let b = Self.returnIndex(for: parent, in: next),
                  Self.returnIndex(for: next[b], in: old) == a else { return nil }
        }
        // HD can replace the inspector stream with the host's fallback column.
        // Rebase ancestors as well as the source before committing Back.
        _ = reflow(window, active: inspector, from: old, to: next)
        return prepareReturn(from: visit.origin, in: next)
    }

    /// Only a recent inspector return may relax the horizontal match. Normal
    /// window switches and reconnects keep the stricter restore rules above.
    static func returnIndex(for saved: Pane, in panes: [Pane]) -> Int? {
        guard saved != .whole, saved != .entire else { return nil }
        // An exact match alongside another plausible resized match is ambiguous.
        let matches = panes.indices.filter { saved.matches(panes[$0]) || saved.matchesResized(panes[$0]) }
        return matches.count == 1 ? matches.first : nil
    }

    /// The caller checks that this is still the active window. Preserve the
    /// camera relative to the resized pane without confirming a pending switch.
    mutating func prepareReturn(from saved: Viewport, in panes: [Pane]) -> Int? {
        guard let target = Self.returnIndex(for: saved.pane, in: panes) else { return nil }
        // Auto-return when an inspector closes must not put the closed panel
        // on the Back path, even if the document just grew wider.
        if backPath.last?.pane.role == "inspector",
           let origin = backPath.dropLast().lastIndex(where: {
               $0.window == saved.window && ($0.pane.matches(saved.pane) || $0.pane.matches(panes[target]))
           }) {
            // Sidebar → main → inspector can be a single navigation action.
            pendingBack = (panes[target], backPath.count - origin)
        }
        if !saved.pane.matches(panes[target]), recent.contains(saved.window) {
            storeCamera(camera(for: saved), for: Viewport(window: saved.window, pane: panes[target]))
        }
        return target
    }

    mutating func fitOverview(_ window: Window, wholeAvailable: Bool) {
        let target = Viewport(window: window, pane: wholeAvailable ? .entire : .whole)
        storeCamera(Camera(), for: target)
    }

    func camera(for viewport: Viewport) -> Camera {
        cameras[viewport.window]?.first { $0.pane.matches(viewport.pane) }?.camera ?? Camera()
    }

    mutating func saveCamera(_ camera: Camera, for viewport: Viewport) {
        guard selected[viewport.window]?.matches(viewport.pane) == true,
              (1...4.5).contains(camera.zoom), (0...1).contains(camera.center.x),
              (0...1).contains(camera.center.y) else { return }
        storeCamera(camera, for: viewport)
    }

    private mutating func storeCamera(_ camera: Camera, for viewport: Viewport) {
        var entries = cameras[viewport.window] ?? []
        entries.removeAll { $0.pane.matches(viewport.pane) }
        if camera.zoom > 1.03 { entries.insert((viewport.pane, camera), at: 0) }
        cameras[viewport.window] = Array(entries.prefix(16))
    }

    mutating func resetSwipeOrder() { swipeOrder = [] }

    /// Keep the order stable across host focus changes and visits. Recomputing MRU on each swipe
    /// would ping-pong between two windows even when the user keeps swiping in one direction.
    mutating func adjacent(to current: Window, delta: Int, available: [Window]) -> Window? {
        let open = Set(available)
        guard open.count > 1, open.contains(current), delta == 1 || delta == -1 else { return nil }
        if swipeOrder.isEmpty { swipeOrder = recent.filter(open.contains) }
        swipeOrder.removeAll { !open.contains($0) }
        var seen = Set(swipeOrder)
        for window in available where seen.insert(window).inserted { swipeOrder.append(window) }
        guard let index = swipeOrder.firstIndex(of: current) else { return nil }
        return swipeOrder[(index + delta + swipeOrder.count) % swipeOrder.count]
    }
}

/// Only explicit app favorites survive a restart, as bundle identifiers without window data.
struct FavoriteApps {
    private let key: String
    private let defaults: UserDefaults
    private(set) var bundles: [String]

    init(host: String, defaults: UserDefaults = .standard) {
        key = "mote.ios.favorites.v1." + host
        self.defaults = defaults
        bundles = defaults.stringArray(forKey: key) ?? []
    }

    mutating func toggle(_ bundle: String) {
        guard !bundle.isEmpty else { return }
        if let index = bundles.firstIndex(of: bundle) {
            bundles.remove(at: index)
        } else {
            bundles.append(bundle)
        }
        if bundles.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(bundles, forKey: key) }
    }
}
