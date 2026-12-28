import ApplicationServices
import Foundation

@main
struct MacMenuTests {
    static func main() {
        precondition(CommandDispatch.classify(.cannotComplete) == .uncertain)
        precondition(CommandDispatch.classify(.invalidUIElement) == .stale)
        precondition(CommandDispatch.classify(.actionUnsupported) == .failed)
        precondition(CommandDispatch.classify(.success) == .dispatched)
        let stream = CGRect(x: -1200, y: 200, width: 800, height: 600)
        let caret = SemanticInspector.normalizedCaret
        precondition(caret(CGRect(x: -800, y: 500, width: 0, height: 18), stream)
                     == CGRect(x: 0.5, y: 0.5, width: 1.0 / 800, height: 0.03))
        precondition(caret(CGRect(x: 0, y: 0, width: 1, height: 18), stream) == nil)
        precondition(caret(CGRect(x: -800, y: 500, width: 1, height: 610), stream) == nil)
        // AX references below are identity tokens only. No inspection or clicks.
        let app = AXUIElementCreateApplication(getpid())
        let other = AXUIElementCreateSystemWide()
        // The same window may host two text fields. Later chunks must keep
        // the initial identity, including explicit keyboards on opaque canvases.
        typealias Progress = SemanticInspector.TextTarget.Progress
        precondition(Progress.selection(10, 3).advanced(by: 20) == .selection(30, 0))
        precondition(Progress.selection(10, 0).advanced(by: 2) == .selection(12, 0))
        precondition(Progress.count(13).advanced(by: 19) == .count(32))
        precondition(Progress.unavailable.advanced(by: 4) == nil)
        precondition(Progress.selection(Int.max, 0).advanced(by: 4) == nil)
        let binding = SemanticInspector.TextTarget()
        precondition(binding.accepts(elements: [app], absent: false, clicks: 4, secure: false))
        precondition(binding.accepts(elements: [app], absent: false, clicks: 4, secure: false))
        precondition(!binding.accepts(elements: [other], absent: false, clicks: 4, secure: false))
        precondition(!binding.accepts(elements: [app, other], absent: false, clicks: 4, secure: false))
        precondition(!binding.accepts(elements: [app], absent: false, clicks: 5, secure: false))
        precondition(!binding.accepts(elements: [app], absent: false, clicks: 4, secure: true))
        precondition(!binding.accepts(elements: [], absent: true, clicks: 4, secure: false))
        let canvas = SemanticInspector.TextTarget()
        precondition(!canvas.accepts(elements: [], absent: false, clicks: 4, secure: false)) // uncertain AX reply
        precondition(canvas.accepts(elements: [], absent: true, clicks: 4, secure: false))
        precondition(canvas.accepts(elements: [], absent: true, clicks: 4, secure: false))
        precondition(!canvas.accepts(elements: [], absent: false, clicks: 4, secure: false))
        precondition(!canvas.accepts(elements: [app], absent: false, clicks: 4, secure: false))
        precondition(!canvas.accepts(elements: [], absent: true, clicks: 5, secure: false))
        precondition(!canvas.accepts(elements: [], absent: true, clicks: 4, secure: true))

        let shortcut = MenuEntry.shortcut
        precondition(shortcut("a", nil, 0) == "⌘A")
        precondition(shortcut("a", nil, 7) == "⌃⌥⇧⌘A")
        precondition(shortcut("s", nil, 10) == "⌥S")
        precondition(shortcut(nil, 53, 8) == "⎋")
        precondition(shortcut(nil, 123, 2) == "⌥⌘←")
        precondition(shortcut(nil, 122, 8) == "F1")
        precondition(shortcut(nil, nil, 7).isEmpty)
        precondition(MenuReader.shortcut([kAXMenuItemCmdGlyphAttribute: 0x65, kAXMenuItemCmdModifiersAttribute: 8]) == "→")
        precondition(MenuReader.shortcut([kAXMenuItemCmdGlyphAttribute: 0x6f]) == "⌘F1")
        precondition(MenuReader.checked([kAXMenuItemMarkCharAttribute: "✓"]))
        precondition(!MenuReader.checked([kAXMenuItemMarkCharAttribute: " "]))
        precondition(!MenuReader.checked([:]))
        precondition(MenuEntry.destructive("不保存") && MenuEntry.destructive("Move to Trash"))
        precondition(!MenuEntry.destructive("Save"))
        precondition(!PopupInspector.supportsNativeDialog(role: kAXTextFieldRole))
        precondition(!PopupInspector.supportsNativeDialog(role: kAXTableRole))
        precondition(PopupInspector.supportsNativeDialog(role: kAXButtonRole))

        let modal = CGRect(x: -850, y: 90, width: 500, height: 310)
        let doc = CGRect(x: -1100, y: 52, width: 1050, height: 820)
        precondition(PopupInspector.matchesOwner(windowID: 42, modalFrame: nil, windows: [(42, doc)]))
        precondition(PopupInspector.matchesOwner(windowID: 42, modalFrame: modal, windows: [(98, modal), (42, doc)]))
        precondition(!PopupInspector.matchesOwner(windowID: 42, modalFrame: modal, windows: [(98, modal), (44, doc)]))
        precondition(!PopupInspector.matchesOwner(windowID: 42, modalFrame: nil, windows: [(98, modal), (42, doc)]))
        precondition(!PopupInspector.matchesOwner(windowID: 42, modalFrame: modal, windows: [(44, doc), (42, doc)]))
        func record(_ id: CGWindowID, _ frame: CGRect, sharing: Int, layer: Int = 0) -> [String: Any] {
            [kCGWindowOwnerPID as String: getpid(), kCGWindowNumber as String: id,
             kCGWindowLayer as String: layer, kCGWindowSharingState as String: sharing,
             kCGWindowBounds as String: frame.dictionaryRepresentation]
        }
        let document = record(42, doc, sharing: 1)
        for layer in [0, 3] {
            for sharing in [0, 1, 2] {
                let popup = record(98, modal, sharing: sharing, layer: layer)
                precondition(PopupInspector.matchesOwner(pid: getpid(), windowID: 42, modalFrame: modal,
                                                       entries: [popup, document]) == (sharing != 0))
            }
        }
        precondition(!PopupInspector.matchesOwner(pid: getpid(), windowID: 42, modalFrame: nil,
                                                entries: [record(92, doc, sharing: 1), document]))

        let leaf = MenuEntry(element: app, title: "示例", shortcut: "⌘A", checked: true)
        let category = MenuEntry(element: app, title: "打开最近使用", submenu: true, children: [leaf, leaf])
        let file = MenuEntry(element: app, title: "文件", submenu: true, children: [category])
        let disabled = MenuEntry(element: app, title: "编辑", enabled: false, submenu: true, children: [leaf])
        let empty = MenuEntry(element: app, title: "未展开", submenu: true)
        var delayed = [disabled, leaf, empty, empty]
        var budget = 1
        MenuReader.fillDeferred(&delayed, budget: &budget) { entry, level in
            precondition(entry == empty && level == 1)
            return [leaf]
        }
        precondition(budget == 0 && delayed[2].children == [leaf] && delayed[3].children.isEmpty)
        precondition(delayed[0] == disabled && delayed[1] == leaf)
        var snapshot = MenuSnapshot(pid: getpid(), windowID: 42, focus: app, root: app, kind: "menu",
                                    entries: [file, disabled, empty, MenuEntry(element: app, title: "", separator: true)])
        let menu = MenuRegistry(.bar)
        let revision = menu.publish(snapshot, version: menu.version)!
        let nodes = revision.nodes
        let choices = nodes[0].children[0].children
        precondition(choices.count == 2 && choices[0].nodeID != choices[1].nodeID)
        precondition(choices[0].checked && choices[0].shortcut == "⌘A")
        precondition(!nodes[1].enabled && !nodes[1].children[0].enabled && !nodes[2].enabled)
        precondition(revision.targets.count == 2)
        precondition(revision.targets[choices[0].nodeID]?.map(\.title) == ["文件", "打开最近使用", "示例"])
        precondition(menu.lookup(windowID: 42, nodeID: nodes[0].nodeID) == nil)
        precondition(menu.lookup(windowID: 42, nodeID: nodes[1].children[0].nodeID) == nil)
        precondition(menu.lookup(windowID: 43, nodeID: choices[0].nodeID) == nil)
        precondition(SemanticInspector.isMenuAction(choices[0].nodeID))
        precondition(!PopupInspector.isPopupAction(choices[0].nodeID))
        precondition(!SemanticInspector.isMenuAction(200_001) && !PopupInspector.isPopupAction(200_001))
        precondition(menu.consume(revision) && !menu.consume(revision))

        let popup = MenuRegistry(.popup)
        let version = popup.version
        let original = popup.publish(snapshot, version: version)!
        let popupID = original.popup.actions[0].children[0].children[0].nodeID
        precondition(PopupInspector.isPopupAction(popupID) && !SemanticInspector.isMenuAction(popupID))
        precondition(original.popup.actions.count == 3)
        // Hundreds of polls cannot evict a still-live command.
        for _ in 0..<500 {
            snapshot.entries[0].children[0].children[0] = MenuEntry(element: AXUIElementCreateApplication(getpid()), title: "示例", shortcut: "⌘A", checked: true)
            let refresh = popup.publish(snapshot, version: version)!
            precondition(refresh.signature == original.signature)
            precondition(refresh.popup.actions[0].children[0].children[0].nodeID == popupID)
        }
        precondition(popup.lookup(windowID: 42, nodeID: popupID) != nil)
        snapshot.entries[0].children[0].children[0].enabled = false
        let changed = popup.publish(snapshot, version: version)!
        precondition(changed.signature != original.signature)
        precondition(popup.lookup(windowID: 42, nodeID: popupID) == nil)
        precondition(!popup.consume(original))
        snapshot.entries[0].children[0].children[0].checked = false
        let unchecked = popup.publish(snapshot, version: version)!
        precondition(unchecked.signature != changed.signature)
        snapshot.message = "内容变化"
        let refreshed = popup.publish(snapshot, version: version)!
        precondition(refreshed.signature != unchecked.signature)
        snapshot.entries[0].children[0].children[0] = MenuEntry(element: other, title: "示例", shortcut: "⌘A", enabled: false)
        let replaced = popup.publish(snapshot, version: version)!
        precondition(replaced.signature != refreshed.signature)
        precondition(popup.publish(nil, version: version) == nil)
        precondition(popup.publish(snapshot, version: version)?.signature != replaced.signature)
        popup.invalidate()
        precondition(popup.publish(snapshot, version: version) == nil)
        precondition(popup.lookup(windowID: 42) == nil)

        snapshot.requiresFullView = true
        snapshot.frame = CGRect(x: -1250, y: 72, width: 630, height: 410)
        let complex = popup.publish(snapshot, version: popup.version)!
        precondition(complex.popup.frame == snapshot.frame && complex.popup.requiresFullView)
        precondition(complex.popup.actions.isEmpty && complex.targets.isEmpty)
        print("Mac nested menus, modifiers, popup identity and stale command tests passed")
    }
}
