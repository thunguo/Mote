import CoreGraphics
import Foundation

/// Evidence for one intentional tap. An AX result and a layout update can arrive in either order.
struct PaneFollow {
    let window: UInt32
    let event: UInt64
    var pane: Int
    let originalRoles: [String]
    let started = ProcessInfo.processInfo.systemUptime
    var navigationHit: Bool?
    // Keep the original viewport even if the main pane appears before the detail.
    var origin: WindowMemory.Viewport? = nil

    func accepts(windowID: UInt32, tapID: UInt64, legacy: Bool) -> Bool {
        (window == windowID && event == tapID) || (legacy && windowID == 0 && tapID == 0)
    }

    func destination(in roles: [String], enabled: Bool, current: Int, age: TimeInterval) -> Int? {
        guard enabled, (0...1.4).contains(age), current == pane,
              current != WindowMemory.contentOnly, current != WindowMemory.entireWindow,
              roles.indices.contains(current), let navigationHit else { return nil }
        let source: String
        if let origin {
            guard origin.window.id == window, !origin.pane.custom,
                  origin.pane != .whole, origin.pane != .entire else { return nil }
            source = origin.pane.parent ?? origin.pane.role
        } else {
            guard originalRoles.indices.contains(pane) else { return nil }
            source = originalRoles[pane]
        }
        let fromList = ["sidebar", "rail_drawer", "nav_rail"].contains(source)
        if !originalRoles.contains("inspector"), roles.contains("inspector") {
            // A confirmed list hit may already have moved us to main before
            // the inspector appeared. Layout timing alone proves no intent.
            guard navigationHit || (origin != nil && fromList && roles[current] == "main") else { return nil }
            return uniqueIndex(of: "inspector", in: roles)
        }
        if navigationHit && fromList {
            return uniqueIndex(of: "main", in: roles)
        }
        return nil
    }

    private func uniqueIndex(of role: String, in roles: [String]) -> Int? {
        guard let index = roles.firstIndex(of: role), index == roles.lastIndex(of: role) else { return nil }
        return index
    }
}

/// Keep a focused input within the reduced, keyboard-safe canvas. Large editors
/// use the actual touch as the caret approximation, not the center of the document.
struct InputFraming {
    let center: CGPoint
    let zoom: CGFloat

    init(rect: CGRect, tap: CGPoint, aspect: CGFloat, canvas: CGSize, previous: CGFloat) {
        let viewAspect = max(0.2, canvas.width / max(1, canvas.height))
        let fit = max(1, viewAspect / max(0.1, aspect))
        let target = min(2.4, fit)
        zoom = min(4.5, max(previous, target))
        let x = rect.isEmpty || rect.width > 0.65 ? tap.x : rect.midX
        let y = rect.isEmpty || rect.height > 0.35 ? tap.y : rect.midY
        center = CGPoint(x: min(1, max(0, x)), y: min(1, max(0, y)))
    }
}
