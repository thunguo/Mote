import Foundation
import SemanticEngine

@main
struct WindowTargetTests {
    static func main() async {
        let rect = CGRect(x: -1400, y: 35, width: 980, height: 768)
        let second = rect.offsetBy(dx: 200, dy: 30)
        let match = SemanticInspector.matchingIndex
        precondition(match(rect, "A", [(second, "A"), (rect, "B")]) == 1)
        precondition(match(rect, "A", [(rect, "B"), (rect, "A")]) == 1)
        precondition(match(rect, "A", [(rect, "A"), (rect, "A")]) == nil)
        precondition(match(rect, "", [(rect, ""), (rect, "")]) == nil)
        precondition(match(rect, "A", [(second, "A")]) == nil)
        precondition(match(rect, "A", [(rect.offsetBy(dx: 1, dy: -1), "A")]) == 0)
        // A stacked document can match x/width and still be a different window.
        precondition(match(rect, "A", [(rect.offsetBy(dx: 0, dy: 35), "A")]) == nil)
        precondition(match(rect, "A", [(rect.insetBy(dx: 0, dy: 2), "A")]) == nil)
        verifySizing()
        verifyReadback()
        let restore = SemanticInspector.restorationIndex
        precondition(restore(0, nil, nil) == nil) // Let macOS handle a reopen.
        precondition(restore(1, nil, nil) == 0) // Also applies when AXMinimized is false.
        precondition(restore(2, nil, nil) == nil)
        precondition(restore(2, 1, 0) == 1)
        precondition(restore(2, nil, 0) == 0)
        precondition(restore(2, nil, 2) == nil)
        // Cancellation must return before any lookup or activation.
        let inspector = SemanticInspector()
        let app = await inspector.requestApplication(bundleID: "invalid.cancelled.fixture", authorized: { false })
        let stale = await inspector.restoreWindow(id: 17, authorized: { false })
        let noWindow = await inspector.restoreWindow(id: 0, authorized: { true })
        precondition(app == nil && stale == nil && noWindow == nil)
        print("AX window matching, one-time sizing, safe restoration and ambiguity tests passed")
    }

    private static func verifyReadback() {
        let original = CGRect(x: 221, y: 73, width: 800, height: 600)
        let resized = original.offsetBy(dx: 0, dy: -40)
        let portrait = CGRect(x: 221, y: 33, width: 491, height: 876)
        var check = WindowPlacement.Readback()
        // An old run of identical samples cannot validate a fresh AX size.
        for _ in 0..<4 {
            precondition(!check.settled(ax: portrait, server: portrait, expected: resized))
        }
        precondition(!check.settled(ax: resized, server: portrait, expected: resized))
        precondition(!check.settled(ax: resized, server: resized, expected: resized))
        precondition(check.settled(ax: resized, server: resized, expected: resized))

        // AXPosition can report the original y before the live frame moves.
        check = WindowPlacement.Readback()
        for _ in 0..<8 {
            precondition(!check.settled(ax: original, server: resized, expected: original))
        }
        precondition(!check.settled(ax: original, server: original, expected: original))
        precondition(check.settled(ax: original, server: original, expected: original))

        // A constrained result needs a longer run. A one-point change on
        // either source starts that run over, even inside the API tolerance.
        check = WindowPlacement.Readback()
        for _ in 0..<5 {
            precondition(!check.settled(ax: resized, server: resized, expected: original))
        }
        let rounded = resized.offsetBy(dx: 1, dy: 0)
        for _ in 0..<5 {
            precondition(!check.settled(ax: resized, server: rounded, expected: original))
        }
        precondition(check.settled(ax: resized, server: rounded, expected: original))
        let thumbnail = CGRect(x: 10, y: 40, width: 41, height: 95)
        precondition(!check.settled(ax: original, server: thumbnail, expected: original, staged: true))
        precondition(check.settled(ax: original, server: thumbnail, expected: original, staged: true))
    }

    private static func verifySizing() {
        let screen = CGRect(x: -1512, y: -100, width: 1512, height: 982)
        let available = CGRect(x: -1512, y: -65, width: 1512, height: 876)
        let initial = available.insetBy(dx: 50, dy: 30) // Already above 88% in both dimensions.
        func target(_ mode: UInt8, current: CGRect = initial, visited: Bool = false,
                    manual: Bool = false, original: CGRect? = nil) -> CGRect? {
            WindowPlacement.target(mode: mode, current: current, display: screen, visible: available,
                                   visited: visited, manualLayout: manual, original: original)
        }
        precondition(target(0) == available)
        precondition(target(0, current: available) == nil)
        precondition(target(0, current: available.insetBy(dx: 1, dy: 1)) == nil)
        precondition(target(0, current: screen) == nil)
        precondition(target(251, current: screen) == nil)
        precondition(target(0, current: initial.offsetBy(dx: 70, dy: 0)) == nil) // spans screens
        precondition(target(0, current: initial.offsetBy(dx: 0, dy: -90)) == nil)
        precondition(target(0, visited: true) == nil) // user or app changed the geometry
        precondition(target(0, manual: true) == nil)
        precondition(target(255) == nil)
        precondition(target(251, visited: true, manual: true) == available)
        let portrait = target(252, current: available, visited: true)!
        precondition(portrait.width == 491 && portrait.height == available.height)
        precondition(abs(portrait.midX - available.midX) <= 0.5 && portrait.minY == available.minY)
        precondition(target(0, current: portrait, visited: true) == nil)
        precondition(target(253, current: portrait, visited: true) == nil)
        precondition(target(253, current: portrait, visited: true, original: initial) == initial)
        precondition(target(253, current: portrait, visited: true,
                            original: initial.offsetBy(dx: 1800, dy: 0)) == nil)
        // Constrained sizes are real results. Undo only while the exact same
        // AX frame is still present, never a later user edit.
        let adopted = available.insetBy(dx: 22, dy: 0)
        let undo = WindowPlacement(original: initial, applied: adopted)
        precondition(undo.restoreTarget(currentAXFrame: adopted) == initial)
        precondition(undo.restoreTarget(currentAXFrame: available) == nil)
        precondition(undo.restoreTarget(currentAXFrame: adopted.offsetBy(dx: 1, dy: 0)) == nil)
        precondition(undo.restoreTarget(currentAXFrame: adopted.insetBy(dx: 0, dy: 1)) == nil)
        precondition(WindowPlacement(original: initial, applied: initial).restoreTarget(currentAXFrame: initial) == nil)
    }
}
