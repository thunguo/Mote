import AppKit
import CoreGraphics
import Foundation

/// Only window-server metadata. Never store titles, app contents or pixels.
struct WindowRecord: Equatable, Sendable {
    let id: CGWindowID
    let pid: pid_t
    let frame: CGRect
    let visible: Bool
    let sharing: Int?

    init(id: CGWindowID, pid: pid_t, frame: CGRect, visible: Bool, sharing: Int?) {
        self.id = id
        self.pid = pid
        self.frame = frame
        self.visible = visible
        self.sharing = sharing
    }

    init?(_ item: [String: Any]) {
        guard let id = item[kCGWindowNumber as String] as? CGWindowID,
              let pid = item[kCGWindowOwnerPID as String] as? pid_t,
              let b = item[kCGWindowBounds as String] as? [String: CGFloat],
              let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"] else { return nil }
        self.init(id: id, pid: pid, frame: CGRect(x: x, y: y, width: w, height: h),
                  visible: item[kCGWindowIsOnscreen as String] as? Bool == true,
                  sharing: item[kCGWindowSharingState as String] as? Int)
    }

    var allowsSharing: Bool { sharing == 1 || sharing == 2 }

    static func current(_ id: CGWindowID) -> Self? {
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
        return info?.first.flatMap(Self.init)
    }
}

enum WindowRefusal: UInt32, Sendable {
    case closed = 1, focus = 3, unavailable = 6, moved = 7
    case notShared = 8, noWindow = 9, launchFailed = 10, missingSource = 11, firstFrame = 12
}

/// During a sheet's opening animation the window server can already show
/// a sibling while AX still reports no modal. Delay following that sibling,
/// never the per-input front-window check or a sharing refusal.
struct SiblingWindowDelay {
    private var firstMiss: (stream: UInt64, time: TimeInterval)?

    mutating func reset() { firstMiss = nil }

    mutating func isPersistent(stream: UInt64, now: TimeInterval) -> Bool {
        guard let firstMiss, firstMiss.stream == stream else {
            self.firstMiss = (stream, now)
            return false
        }
        return now - firstMiss.time >= 0.30
    }
}

/// Input uses global screen coordinates even when video is restricted to one window.
struct CanvasTarget: Sendable {
    let window: CGWindowID
    let pid: pid_t
    let frame: CGRect
    let dialog: CGRect?

    func refusal(for record: WindowRecord?) -> WindowRefusal? {
        guard let record, record.id == window, record.pid == pid else { return .closed }
        guard record.visible, record.frame == frame else { return .moved }
        guard record.allowsSharing else { return record.sharing == 0 ? .notShared : .unavailable }
        return nil
    }

    func currentRefusal() -> WindowRefusal? {
        refusal(for: WindowRecord.current(window))
    }

    // A filtered stream cannot show an unrelated overlay. Never click through
    // that overlay, even when the original process is still active.
    func permitsPointer(_ point: CGPoint, curtainIDs: Set<CGWindowID> = []) -> Bool {
        guard (dialog ?? frame).contains(point),
              let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                as? [[String: Any]] else { return false }
        for item in entries {
            guard let layer = item[kCGWindowLayer as String] as? Int, layer >= 0,
                  layer < CGWindowLevelForKey(.cursorWindow),
                  (item[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let record = WindowRecord(item), record.frame.contains(point) else { continue }
            // Only Mote's own mouse-transparent privacy shields pass through.
            if curtainIDs.contains(record.id), record.pid == ProcessInfo.processInfo.processIdentifier { continue }
            // Stage Manager installs a transparent, screen-sized Dock layer
            // above all documents. Keep actual Dock and floating panels blocking.
            if layer == CGWindowLevelForKey(.dockWindow), record.pid != pid,
               NSRunningApplication(processIdentifier: record.pid)?.bundleIdentifier == "com.apple.dock" {
                var display = CGDirectDisplayID()
                var count: UInt32 = 0
                if CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count == 1,
                   record.frame == CGDisplayBounds(display) { continue }
            }
            return permitsHit(record)
        }
        return false
    }

    func permitsHit(_ hit: WindowRecord) -> Bool {
        guard hit.visible, hit.allowsSharing, hit.pid == pid else { return false }
        if hit.id == window { return hit.frame == frame }
        guard let dialog else { return false }
        return abs(hit.frame.minX - dialog.minX) <= 2 && abs(hit.frame.minY - dialog.minY) <= 2
            && abs(hit.frame.width - dialog.width) <= 2 && abs(hit.frame.height - dialog.height) <= 2
    }
}

/// A missing foreground observation breaks the streak, even if the same
/// window reappears at identical coordinates on the following poll.
struct ForegroundSamples {
    enum Step { case reset, first, stable }
    private(set) var previous: WindowRecord?

    mutating func observe(_ foreground: WindowRecord?) -> Step {
        defer { previous = foreground }
        guard let foreground, foreground.visible, foreground.allowsSharing else { return .reset }
        return foreground == previous ? .stable : .first
    }
}

/// Only a scheduling hint. No pixels, AX objects, labels or previous layout
/// are reused. The normal admission and two foreground samples still apply.
struct RecentWindowVisits {
    private var visits: [(target: CanvasTarget, time: TimeInterval, single: Bool)] = []
    private var pending: (stream: UInt64, selection: UInt64, target: CanvasTarget, single: Bool)?

    /// Capture and layout publication can finish in either order. A deferred
    /// or unsuccessful visual pass must not renew the original 30s allowance.
    mutating func announced(_ target: CanvasTarget, stream: UInt64, selection: UInt64,
                            admission: CaptureAdmission, analyzed: Bool, single: Bool, now: TimeInterval) {
        pending = nil
        guard analyzed, admission.allows(stream, selectingPane: true) else { return }
        if admission.ready {
            remember(target, now: now, single: single)
        } else {
            pending = (stream, selection, target, single)
        }
    }

    /// Called only on a newly admitted first frame under the coordinator lock.
    mutating func firstFrame(stream: UInt64, selection: UInt64, now: TimeInterval) {
        guard let pending, pending.stream == stream else { return }
        self.pending = nil
        guard pending.selection == selection else { return }
        remember(pending.target, now: now, single: pending.single)
    }

    mutating func remember(_ target: CanvasTarget, now: TimeInterval, single: Bool = false) {
        visits.removeAll { $0.target.window == target.window || now - $0.time > 30 }
        if visits.count == 4 { visits.removeFirst() }
        visits.append((target, now, single))
    }

    func matches(_ live: WindowRecord?, now: TimeInterval, singleOnly: Bool = false) -> Bool {
        visits.contains { (!singleOnly || $0.single) && now >= $0.time && now - $0.time <= 30
            && $0.target.refusal(for: live) == nil }
    }
}

/// Accessed only under the host lock. An old callback can neither open nor
/// revoke a newer stream. Metadata by itself never authorizes input.
struct CaptureAdmission {
    private(set) var stream: UInt64 = 0
    private(set) var ready = false
    private(set) var refusal: WindowRefusal?

    mutating func begin(_ id: UInt64) {
        stream = id
        ready = false
        refusal = nil
    }

    mutating func receivedFrame(_ id: UInt64) -> Bool {
        guard id != 0, id == stream, refusal == nil else { return false }
        ready = true
        return true
    }

    mutating func reject(_ id: UInt64, _ reason: WindowRefusal) -> Bool {
        guard id != 0, id == stream, refusal == nil else { return false }
        ready = false
        refusal = reason
        return true
    }

    // The phone may restore a remembered pane on receipt of layout metadata,
    // before the first frame. This only changes the crop, never the Mac UI.
    func allows(_ id: UInt64, selectingPane: Bool = false) -> Bool {
        id != 0 && stream == id && refusal == nil && (ready || selectingPane)
    }
}

/// One verified display source per window. Never describe a partial capture as a whole window.
enum WindowView {
    static let entire = 249
    static let content = 255

    static func opening(mode: UInt8, wholeAvailable: Bool, preferred: Int?, automatic: Int) -> Int {
        if mode == 255 { return wholeAvailable ? entire : content }
        if let preferred { return preferred }
        return wholeAvailable ? entire : automatic
    }

    static func point(x: Float, y: Float, in coverage: CGRect) -> CGPoint? {
        guard (0..<1).contains(x), (0..<1).contains(y), !coverage.isEmpty else { return nil }
        return CGPoint(x: coverage.minX + CGFloat(x) * coverage.width,
                       y: coverage.minY + CGFloat(y) * coverage.height)
    }
}

/// A pane can vanish for one AX/vision sample during a drawer animation.
/// Count children separately so an added column cannot mask a lost split.
enum PaneChange {
    static func losesRegion(previous: [String], next: [String]) -> Bool {
        var counts = Dictionary(next.map { ($0, 1) }, uniquingKeysWith: +)
        for role in previous {
            guard let count = counts[role], count > 0 else { return true }
            counts[role] = count - 1
        }
        return false
    }
}
