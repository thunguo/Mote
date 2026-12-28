import CoreGraphics
import Foundation

@main
enum PaneFlowTests {
    static func main() {
        let roles = ["sidebar", "main"]
        var tap = PaneFollow(window: 18, event: 122, pane: 0, originalRoles: roles)
        precondition(tap.accepts(windowID: 18, tapID: 122, legacy: false))
        precondition(!tap.accepts(windowID: 18, tapID: 121, legacy: false))
        precondition(!tap.accepts(windowID: 19, tapID: 122, legacy: false))
        precondition(!tap.accepts(windowID: 0, tapID: 0, legacy: false))
        precondition(tap.accepts(windowID: 0, tapID: 0, legacy: true))
        let detail = roles + ["inspector"]
        precondition(tap.destination(in: detail, enabled: true, current: 0, age: 0.2) == nil)
        tap.navigationHit = false
        precondition(tap.destination(in: roles, enabled: true, current: 0, age: 0.2) == nil)
        precondition(tap.destination(in: detail, enabled: true, current: 0, age: 0.3) == nil)
        tap.navigationHit = true
        precondition(tap.destination(in: detail, enabled: true, current: 0, age: 0.3) == 2)
        precondition(tap.destination(in: roles, enabled: true, current: 0, age: 0.3) == 1)
        precondition(tap.destination(in: roles, enabled: false, current: 0, age: 0.3) == nil)
        precondition(tap.destination(in: roles, enabled: true, current: 1, age: 0.3) == nil)
        precondition(tap.destination(in: roles, enabled: true, current: 0, age: 1.5) == nil)
        // Unattributed late layout updates cannot redirect the current pane.
        tap.pane = 1
        tap.navigationHit = false
        precondition(tap.destination(in: detail, enabled: true, current: 1, age: 0.75) == nil)
        precondition(tap.destination(in: detail, enabled: true, current: 0, age: 0.75) == nil)
        let full = PaneFollow(window: 18, event: 123, pane: 255, originalRoles: roles, navigationHit: true)
        precondition(full.destination(in: detail, enabled: true, current: 255, age: 0.1) == nil)

        // Stacked sidebar navigation goes to a unique main pane. A later detail must
        // still remember which half of that sidebar was tapped, even after reindexing.
        let window = WindowMemory.Window(host: "A", id: 18, pid: 22, bundle: "app")
        let lower = WindowMemory.Pane(role: "sub_bottom", parent: "sidebar",
                                     bounds: CGRect(x: 0, y: 0.52, width: 0.3, height: 0.48), custom: false)
        let origin = WindowMemory.Viewport(window: window, pane: lower)
        let stacked = ["sidebar", "main", "sub_top", "sub_bottom"]
        var row = PaneFollow(window: 18, event: 124, pane: 3, originalRoles: stacked, origin: origin)
        row.navigationHit = false
        precondition(row.destination(in: stacked, enabled: true, current: 3, age: 0.1) == nil)
        precondition(row.destination(in: stacked + ["inspector"], enabled: true, current: 3, age: 0.1) == nil)
        row.navigationHit = true
        precondition(row.destination(in: stacked, enabled: true, current: 3, age: 0.1) == 1)
        precondition(row.destination(in: stacked + ["main"], enabled: true, current: 3, age: 0.1) == nil)
        precondition(row.destination(in: stacked + ["inspector", "inspector"], enabled: true,
                                     current: 3, age: 0.1) == nil)
        row.pane = 1
        row.navigationHit = false
        precondition(row.destination(in: detail, enabled: true, current: 1, age: 0.7) == 2)
        precondition(row.origin == origin)
        precondition(row.destination(in: roles + ["sub_bottom"], enabled: true, current: 1, age: 0.7) == nil)
        precondition(row.destination(in: detail, enabled: true, current: 1, age: 2) == nil)
        let otherWindow = PaneFollow(window: 19, event: 125, pane: 0, originalRoles: roles,
                                     navigationHit: true, origin: origin)
        precondition(otherWindow.destination(in: detail, enabled: true, current: 0, age: 0.2) == nil)
        let existing = PaneFollow(window: 18, event: 126, pane: 1, originalRoles: detail, navigationHit: false)
        precondition(existing.destination(in: detail, enabled: true, current: 1, age: 0.2) == nil)
        let custom = WindowMemory.Pane(role: "sidebar", parent: nil, bounds: lower.bounds, custom: true)
        for pane in [custom, .whole, .entire] {
            let excluded = PaneFollow(window: 18, event: 127, pane: 0, originalRoles: roles,
                                      navigationHit: true, origin: .init(window: window, pane: pane))
            precondition(excluded.destination(in: detail, enabled: true, current: 0, age: 0.1) == nil)
            precondition(excluded.destination(in: roles, enabled: true, current: 0, age: 0.1) == nil)
        }

        let field = InputFraming(rect: CGRect(x: 0.15, y: 0.8, width: 0.5, height: 0.1),
                                 tap: .zero, aspect: 0.5, canvas: CGSize(width: 390, height: 390), previous: 1)
        precondition(abs(field.center.y - 0.85) < 0.0001 && field.zoom == 2)
        let point = CGPoint(x: 0.15, y: 0.7)
        let editor = InputFraming(rect: CGRect(x: 0, y: 0, width: 1, height: 1),
                                  tap: point, aspect: 2, canvas: CGSize(width: 390, height: 250), previous: 3)
        precondition(editor.center == point && editor.zoom == 3)
        print("Pane navigation, focus correlation and keyboard framing passed")
    }
}
