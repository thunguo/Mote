import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// One bounded AX read. A reference can only be pressed while its entire snapshot is live.
struct MenuEntry: Equatable {
    let element: AXUIElement
    let title: String
    var shortcut = ""
    var enabled = true
    var separator = false
    var checked = false
    var isDefault = false
    var submenu = false
    var children: [MenuEntry] = []

    private static let special = [36: "↩", 48: "⇥", 49: "␣", 51: "⌫", 53: "⎋", 76: "⌤", 115: "↖",
                                  116: "⇞", 117: "⌦", 119: "↘", 121: "⇟", 123: "←", 124: "→", 125: "↓", 126: "↑"]
    private static let functionKeys = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]

    // AX may provide only a menu glyph for non-printing keys.
    static func glyphName(_ glyph: Int) -> String? {
        switch glyph {
        case kMenuReturnGlyph: "↩"
        case kMenuTabRightGlyph: "⇥"
        case kMenuTabLeftGlyph: "⇤"
        case kMenuEnterGlyph: "⌤"
        case kMenuEscapeGlyph: "⎋"
        case kMenuDeleteRightGlyph: "⌦"
        case kMenuDeleteLeftGlyph: "⌫"
        case kMenuSpaceGlyph: "␣"
        case kMenuUpArrowGlyph: "↑"
        case kMenuDownArrowGlyph: "↓"
        case kMenuLeftArrowGlyph: "←"
        case kMenuRightArrowGlyph: "→"
        case kMenuPageUpGlyph: "⇞"
        case kMenuPageDownGlyph: "⇟"
        case kMenuF1Glyph...kMenuF12Glyph: "F\(glyph - kMenuF1Glyph + 1)"
        case kMenuF13Glyph...kMenuF15Glyph: "F\(glyph - kMenuF13Glyph + 13)"
        case kMenuF16Glyph...kMenuF19Glyph: "F\(glyph - kMenuF16Glyph + 16)"
        default: nil
        }
    }

    static func shortcut(character: String?, virtualKey: Int?, modifiers: Int) -> String {
        let name: String
        if let virtualKey, let symbol = special[virtualKey] {
            name = symbol
        } else if let virtualKey, let i = functionKeys.firstIndex(of: virtualKey) {
            name = "F\(i + 1)"
        } else if let character, !character.isEmpty,
                  character.rangeOfCharacter(from: .controlCharacters) == nil {
            name = character == " " ? "␣" : character.uppercased()
        } else {
            return ""
        }
        let flags = AXMenuItemModifiers(rawValue: UInt32(truncatingIfNeeded: modifiers))
        var keys = ""
        if flags.contains(.control) { keys += "⌃" }
        if flags.contains(.option) { keys += "⌥" }
        if flags.contains(.shift) { keys += "⇧" }
        if !flags.contains(.noCommand) { keys += "⌘" }
        return keys + name
    }

    static func destructive(_ title: String) -> Bool {
        let lower = title.lowercased()
        return ["delete", "discard", "remove", "move to trash", "don't save", "don’t save",
                "删除", "放弃", "移除", "移到废纸篓", "不保存"].contains { lower.hasPrefix($0) }
    }
}

struct MenuSnapshot: Equatable {
    let pid: pid_t
    let windowID: CGWindowID
    let focus: AXUIElement
    let root: AXUIElement
    let kind: String
    var title = ""
    var message = ""
    var frame: CGRect?
    var requiresFullView = false
    var entries: [MenuEntry] = []
}

/// Distinct from legacy rail actions. Integer ranges must not overlap as polls accumulate.
enum MenuNamespace: UInt64 {
    case bar = 0x1000_0000_0000_0000
    case popup = 0x2000_0000_0000_0000
    static let mask: UInt64 = 0x0fff_ffff_ffff_ffff
    func contains(_ id: UInt64) -> Bool { id & ~Self.mask == rawValue }
}

struct MenuRevision {
    let snapshot: MenuSnapshot
    let signature: String
    let nodes: [SemanticMenuNode]
    let targets: [UInt64: [MenuEntry]]

    init(snapshot: MenuSnapshot, namespace: MenuNamespace, counter: inout UInt64) {
        func takeID() -> UInt64 {
            counter = (counter &+ 1) & MenuNamespace.mask
            return namespace.rawValue | counter
        }
        var actions = [UInt64: [MenuEntry]]()
        func makeNode(_ entry: MenuEntry, parents: [MenuEntry]) -> SemanticMenuNode {
            let id = takeID()
            let path = parents + [entry]
            let enabled = path.allSatisfy { $0.enabled && !$0.separator } && (!entry.submenu || !entry.children.isEmpty)
            let children = entry.children.map { makeNode($0, parents: path) }
            if enabled && !entry.submenu && children.isEmpty {
                actions[id] = path
            }
            return SemanticMenuNode(nodeID: id, title: entry.title, shortcut: entry.shortcut,
                                    enabled: enabled, isSeparator: entry.separator, checked: entry.checked,
                                    children: children)
        }
        self.snapshot = snapshot
        signature = String(takeID())
        nodes = snapshot.requiresFullView ? [] : snapshot.entries.map { makeNode($0, parents: []) }
        targets = actions
    }

    var popup: SemanticPopupSnapshot {
        let actions = zip(nodes, snapshot.entries).compactMap { node, item -> SemanticPopupAction? in
            guard !node.isSeparator else { return nil }
            return SemanticPopupAction(nodeID: node.nodeID, title: node.title, shortcut: node.shortcut,
                                       enabled: node.enabled, isDefault: item.isDefault,
                                       isDestructive: MenuEntry.destructive(item.title), checked: node.checked,
                                       children: node.children)
        }
        return SemanticPopupSnapshot(signature: signature, kind: snapshot.kind, title: snapshot.title,
                                     message: snapshot.message, actions: actions,
                                     frame: snapshot.frame, requiresFullView: snapshot.requiresFullView)
    }
}

/// Never hold this lock over AX messaging. Invalidation also cancels outstanding reads.
final class MenuRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private let namespace: MenuNamespace
    private var counter = UInt64.random(in: 1...MenuNamespace.mask)
    private var generation: UInt64 = 0
    private var current: MenuRevision?

    init(_ namespace: MenuNamespace) { self.namespace = namespace }

    var version: UInt64 { lock.withLock { generation } }

    @discardableResult
    func invalidate() -> UInt64 {
        lock.withLock {
            generation &+= 1
            current = nil
            return generation
        }
    }

    func publish(_ snapshot: MenuSnapshot?, version: UInt64) -> MenuRevision? {
        lock.withLock {
            guard version == generation else { return nil }
            guard let snapshot else {
                current = nil
                return nil
            }
            if current?.snapshot != snapshot {
                current = MenuRevision(snapshot: snapshot, namespace: namespace, counter: &counter)
            }
            return current
        }
    }

    func lookup(windowID: CGWindowID, nodeID: UInt64? = nil) -> MenuRevision? {
        lock.withLock {
            guard let current, current.snapshot.windowID == windowID else { return nil }
            if let nodeID, current.targets[nodeID] == nil { return nil }
            return current
        }
    }

    func consume(_ revision: MenuRevision) -> Bool {
        lock.withLock {
            guard current?.signature == revision.signature else { return false }
            generation &+= 1
            current = nil
            return true
        }
    }
}

enum MenuAX {
    static func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.1)
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }

    static func element(_ source: AXUIElement, _ key: String) -> AXUIElement? {
        guard let object = value(source, key), CFGetTypeID(object) == AXUIElementGetTypeID() else { return nil }
        return (object as! AXUIElement)
    }

    static func frame(_ source: AXUIElement) -> CGRect? {
        guard let pos = value(source, kAXPositionAttribute), CFGetTypeID(pos) == AXValueGetTypeID(),
              let size = value(source, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &point), AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
              point.x.isFinite, point.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite,
              dimensions.width > 0, dimensions.height > 0 else { return nil }
        return CGRect(origin: point, size: dimensions)
    }

    static func foreground(_ pid: pid_t, windowID: CGWindowID) -> Bool {
        guard pid > 0, AXIsProcessTrusted() else { return false }
        if windowID == 0 { return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
        return SemanticInspector.frontWindowMatches(pid: pid, id: windowID)
    }

    static func children(_ source: AXUIElement, limit: Int) -> [AXUIElement] {
        AXUIElementSetMessagingTimeout(source, 0.1)
        var values: CFArray?
        guard AXUIElementCopyAttributeValues(source, kAXChildrenAttribute as CFString, 0, limit, &values) == .success,
              let elements = values as? [AXUIElement] else { return [] }
        return elements
    }

    static func role(_ source: AXUIElement) -> String {
        value(source, kAXRoleAttribute) as? String ?? ""
    }

    static func attributes(_ source: AXUIElement, _ keys: [String]) -> [String: Any]? {
        AXUIElementSetMessagingTimeout(source, 0.1)
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(source, keys as CFArray, [], &values) == .success,
              let list = values as? [Any], keys.count == list.count else { return nil }
        return Dictionary(uniqueKeysWithValues: zip(keys, list))
    }
}

/// Read one tree on its own queue, bounded in depth, node count and time.
/// Unexpandable parents stay disabled. Only leaves are ever pressable.
struct MenuReader {
    private static let keys = [kAXRoleAttribute, kAXTitleAttribute, kAXEnabledAttribute, kAXMenuItemCmdCharAttribute,
                               kAXMenuItemCmdVirtualKeyAttribute, kAXMenuItemCmdGlyphAttribute, kAXMenuItemCmdModifiersAttribute,
                               kAXMenuItemMarkCharAttribute, kAXChildrenAttribute]
    private var remaining: Int
    private let deadline: TimeInterval
    private(set) var incomplete = false

    init(popup: Bool) {
        remaining = popup ? 192 : 1200
        deadline = ProcessInfo.processInfo.systemUptime + (popup ? 0.2 : 1.2)
    }

    static func checked(_ attrs: [String: Any]) -> Bool {
        !(attrs[kAXMenuItemMarkCharAttribute] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func shortcut(_ attrs: [String: Any]) -> String {
        let glyph = (attrs[kAXMenuItemCmdGlyphAttribute] as? Int).flatMap(MenuEntry.glyphName)
        return MenuEntry.shortcut(character: glyph ?? attrs[kAXMenuItemCmdCharAttribute] as? String,
                           virtualKey: attrs[kAXMenuItemCmdVirtualKeyAttribute] as? Int,
                           modifiers: attrs[kAXMenuItemCmdModifiersAttribute] as? Int ?? 0)
    }

    mutating func read(_ container: AXUIElement, level: Int = 0, skipApple: Bool = false) -> [MenuEntry] {
        guard level < 8 else {
            incomplete = true
            return []
        }
        let list = MenuAX.children(container, limit: remaining + 2)
        var items = [MenuEntry]()
        for el in list.dropFirst(skipApple ? 1 : 0) {
            guard remaining > 0, ProcessInfo.processInfo.systemUptime < deadline else {
                incomplete = true
                break
            }
            remaining -= 1
            guard let attrs = MenuAX.attributes(el, Self.keys),
                  let kind = attrs[kAXRoleAttribute] as? String,
                  kind == kAXMenuItemRole || kind == kAXMenuBarItemRole else {
                incomplete = true
                continue
            }
            let title = attrs[kAXTitleAttribute] as? String ?? ""
            let isBar = kind == kAXMenuBarItemRole
            let children = attrs[kAXChildrenAttribute] as? [AXUIElement] ?? []
            let submenu = children.prefix(4).first(where: { MenuAX.role($0) == kAXMenuRole })
            let enabled = attrs[kAXEnabledAttribute] as? Bool ?? isBar
            let nested = submenu.map { read($0, level: level + 1) } ?? []
            items.append(MenuEntry(element: el, title: title, shortcut: Self.shortcut(attrs),
                                   enabled: enabled && !title.isEmpty,
                                   separator: title.isEmpty, checked: Self.checked(attrs),
                                   submenu: isBar || submenu != nil, children: nested))
        }
        return items
    }

    // Some apps populate submenu children during the first AX traversal.
    // Re-read only those empty branches once, inside the original budget.
    // Never use AXShowMenu or press an entry to discover its descendants.
    static func fillDeferred(_ entries: inout [MenuEntry], at depth: Int = 0, budget: inout Int,
                             children: (MenuEntry, Int) -> [MenuEntry]) {
        guard depth < 7 else { return }
        for i in entries.indices where entries[i].enabled && entries[i].submenu {
            guard budget > 0 else { return }
            if entries[i].children.isEmpty {
                budget -= 1
                entries[i].children = children(entries[i], depth + 1)
            } else {
                fillDeferred(&entries[i].children, at: depth + 1, budget: &budget, children: children)
            }
        }
    }

    mutating func readDeferred(in entries: inout [MenuEntry]) {
        var budget = 6
        Self.fillDeferred(&entries, budget: &budget) { entry, level in
            guard remaining > 0, ProcessInfo.processInfo.systemUptime < deadline,
                  let menu = MenuAX.children(entry.element, limit: 4).first(where: { MenuAX.role($0) == kAXMenuRole }) else { return [] }
            return read(menu, level: level)
        }
    }

    /// Confirm ancestry, labels and enablement just before dispatching a cached bar item.
    static func verify(_ path: [MenuEntry], root: AXUIElement) -> Bool {
        var container = root
        for entry in path {
            guard MenuAX.children(container, limit: 1202).contains(entry.element),
                  let attrs = MenuAX.attributes(entry.element, keys),
                  attrs[kAXTitleAttribute] as? String == entry.title,
                  (attrs[kAXEnabledAttribute] as? Bool ?? (attrs[kAXRoleAttribute] as? String == kAXMenuBarItemRole)),
                  checked(attrs) == entry.checked, shortcut(attrs) == entry.shortcut else { return false }
            let children = attrs[kAXChildrenAttribute] as? [AXUIElement] ?? []
            let menu = children.prefix(4).first(where: { MenuAX.role($0) == kAXMenuRole })
            guard entry.submenu == (menu != nil) else { return false }
            if let menu { container = menu }
        }
        return true
    }
}

final class MenuBarInspector: @unchecked Sendable {
    private let queue = DispatchQueue(label: "mote.semantic.menu", qos: .userInitiated)
    private let registry = MenuRegistry(.bar)

    func invalidate() { registry.invalidate() }

    func read(pid: pid_t, windowID: CGWindowID) async -> [SemanticMenuNode] {
        let version = registry.invalidate()
        return await withCheckedContinuation { continuation in
            queue.async {
                let app = AXUIElementCreateApplication(pid)
                guard self.registry.version == version,
                      MenuAX.foreground(pid, windowID: windowID),
                      let focus = MenuAX.element(app, kAXFocusedWindowAttribute),
                      let root = MenuAX.element(app, kAXMenuBarAttribute) else {
                    continuation.resume(returning: [])
                    return
                }
                var reader = MenuReader(popup: false)
                var entries = reader.read(root, skipApple: true)
                reader.readDeferred(in: &entries)
                guard self.registry.version == version, MenuAX.foreground(pid, windowID: windowID),
                      MenuAX.element(app, kAXFocusedWindowAttribute) == focus else {
                    continuation.resume(returning: [])
                    return
                }
                let snapshot = MenuSnapshot(pid: pid, windowID: windowID, focus: focus, root: root, kind: "bar", entries: entries)
                continuation.resume(returning: self.registry.publish(snapshot, version: version)?.nodes ?? [])
            }
        }
    }

    func invoke(nodeID: UInt64, windowID: CGWindowID,
                authorized: @escaping @Sendable () -> Bool) async -> CommandDispatch {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let revision = self.registry.lookup(windowID: windowID, nodeID: nodeID),
                      let path = revision.targets[nodeID], let item = path.last else {
                    continuation.resume(returning: .stale)
                    return
                }
                let snapshot = revision.snapshot
                let app = AXUIElementCreateApplication(snapshot.pid)
                guard MenuAX.element(app, kAXMenuBarAttribute) == snapshot.root,
                      MenuReader.verify(path, root: snapshot.root),
                      MenuAX.element(app, kAXFocusedWindowAttribute) == snapshot.focus,
                      MenuAX.foreground(snapshot.pid, windowID: windowID),
                      authorized(), self.registry.consume(revision) else {
                    continuation.resume(returning: .stale)
                    return
                }
                continuation.resume(returning: CommandDispatch.press(item.element))
            }
        }
    }
}

/// Wire values match ActionResult.status. AX timeouts can occur after dispatch.
public enum CommandDispatch: UInt32, Sendable {
    case dispatched = 1, targetLost, failed, stale, uncertain

    static func press(_ item: AXUIElement) -> Self {
        classify(AXUIElementPerformAction(item, kAXPressAction as CFString))
    }

    public static func classify(_ result: AXError) -> Self {
        switch result {
        case .success: return .dispatched
        case .invalidUIElement: return .stale
        case .cannotComplete: return .uncertain
        default: return .failed
        }
    }
}
