import CoreGraphics
import Foundation

/// Both values are produced by the Mac. Never compare either to the phone's clock.
/// A frame may reach Metal before the ordered layout message is delivered.
struct CanvasContinuity {
    private(set) var request: UInt64 = 0
    private(set) var stream: UInt64 = 0
    private(set) var presented: UInt64 = 0
    private var minimumFrame: UInt64 = 1
    private(set) var pendingPane: Int?
    private var waitingForLayout = true

    private var pendingView: UInt64?
    var ready: Bool { !waitingForLayout && pendingView == nil && presented >= minimumFrame }

    /// Changing the local crop needs a new drawable, not a new capture.
    /// Repeated A → B → A on a static buffer must acknowledge the last A.
    mutating func beginView(_ revision: UInt64) {
        pendingView = revision
    }

    mutating func beginWindow(_ id: UInt64) {
        request = id
        pendingPane = nil
        waitingForLayout = true
        awaitFreshFrame()
    }

    mutating func beginPane(_ index: Int) {
        pendingPane = index
        waitingForLayout = true
        awaitFreshFrame()
    }

    mutating func awaitFreshFrame() {
        minimumFrame = max(minimumFrame, presented &+ 1)
    }

    mutating func didPresent(_ capture: UInt64, view: UInt64? = nil) {
        if view == pendingView, capture >= minimumFrame { pendingView = nil }
        presented = max(presented, capture)
    }

    /// LaunchApp used to have no request ID. Only fall back to bundle
    /// matching when an older host actually sends zero.
    func matchesLaunch(request echoed: UInt64, matchesBundle: Bool) -> Bool {
        matchesBundle && (request == echoed || echoed == 0)
    }

    func acceptsRefusal(window: UInt32, active: UInt32?, stream incoming: UInt64,
                        request echoed: UInt64, opening: Bool, launching: Bool,
                        matchesBundle: Bool) -> Bool {
        if launching {
            if window == 0 { return echoed != 0 && echoed == request && incoming == 0 }
            return matchesLaunch(request: echoed, matchesBundle: matchesBundle) && incoming == 0
        }
        guard active == window, request == echoed else { return false }
        return opening ? incoming == 0 : incoming == stream
    }

    mutating func accept(stream incoming: UInt64, request echoed: UInt64, pane: Int,
                         popup: Bool, launching: Bool = false, allowReplacement: Bool = false) -> Bool {
        let legacy = incoming == 0 && echoed == 0 && stream == 0
        guard legacy || (incoming != 0 && incoming >= stream && (launching || echoed == request)) else { return false }
        if let target = pendingPane, !popup, !launching {
            guard target == pane || (allowReplacement && !legacy),
                  legacy || incoming > stream else { return false }
        }
        if launching { request = echoed }
        stream = incoming
        minimumFrame = max(minimumFrame, incoming)
        pendingPane = nil
        waitingForLayout = false
        return true
    }
}

/// A second tap while typing may precede its AX answer. Hold only a short burst,
/// in RAM, with the new tap's identity. Never replay it into the prior focus.
struct PendingKeystrokes {
    enum Edit: Equatable {
        case text(String)
        case key(UInt32, UInt32)
    }
    private var edits: [Edit] = []
    var isEmpty: Bool { edits.isEmpty }
    private var size = 0

    mutating func append(_ edit: Edit) -> Bool {
        let count: Int
        switch edit {
        case let .text(text): count = text.utf8.count
        case .key: count = 8
        }
        guard edits.count < 64, count <= 8192 - size else { return false }
        size += count
        edits.append(edit)
        return true
    }

    mutating func take() -> [Edit] {
        defer { self = Self() }
        return edits
    }
}

/// No text is stored here. Late callbacks from a detached field cannot
/// release a composition owned by a more recent keyboard target.
struct CompositionGuard {
    private var composing: UInt64?
    mutating func set(_ value: Bool, revision: UInt64, current: UInt64) {
        guard revision == current else { return }
        composing = value ? revision : nil
    }
    func blocks(_ revision: UInt64) -> Bool { composing == revision }
}

enum CaretFraming {
    // Keep the user's view steady through ordinary typing. Move only the
    // affected axis when the caret reaches the edge of the visible region.
    static func center(for caret: CGRect, visible: CGRect) -> CGPoint? {
        guard !visible.isEmpty, caret.height > 0,
              (0...1).contains(caret.midX), (0...1).contains(caret.midY) else { return nil }
        let safe = visible.insetBy(dx: visible.width * 0.10, dy: visible.height * 0.15)
        // Leave a little space for the next words/line instead of jumping
        // to the middle of the editor each time the caret crosses a margin.
        func move(_ low: CGFloat, _ high: CGFloat, _ start: CGFloat, _ end: CGFloat,
                  center: CGFloat, span: CGFloat) -> CGFloat {
            guard span < 1 else { return center }
            let lead = min(span * 0.12, max(0, (end - start - (high - low)) / 2))
            let shift = low < start ? low - start - lead : high > end ? high - end + lead : 0
            return min(1 - span / 2, max(span / 2, center + shift))
        }
        let x = move(caret.minX, caret.maxX, safe.minX, safe.maxX, center: visible.midX, span: visible.width)
        let y = move(caret.minY, caret.maxY, safe.minY, safe.maxY, center: visible.midY, span: visible.height)
        guard x != visible.midX || y != visible.midY else { return nil }
        return CGPoint(x: x, y: y)
    }
}
