import AppKit
import ApplicationServices
import Foundation

public struct SemanticPopupAction: Sendable {
    public let nodeID: UInt64
    public let title: String
    public let shortcut: String
    public let enabled: Bool
    public let isDefault: Bool
    public let isDestructive: Bool
    public let checked: Bool
    public let children: [SemanticMenuNode]
}

public struct SemanticPopupSnapshot: Sendable {
    public let signature: String
    public let kind: String
    public let title: String
    public let message: String
    public let actions: [SemanticPopupAction]
    /// Quartz global coordinates in points, which may be outside the current crop.
    public let frame: CGRect?
    public let requiresFullView: Bool
}

/// Popup reads and validation are separate from the video, input and menu-bar queues.
public final class PopupInspector: @unchecked Sendable {
    private let queue = DispatchQueue(label: "mote.semantic.popup", qos: .userInitiated)
    private let registry = MenuRegistry(.popup)

    public init() {}

    public static func isPopupAction(_ nodeID: UInt64) -> Bool { MenuNamespace.popup.contains(nodeID) }

    public func invalidate() { registry.invalidate() }

    public func inspectActivePopup(pid: pid_t) -> SemanticPopupSnapshot? {
        queue.sync { inspect(pid: pid, windowID: 0, version: registry.version) }
    }

    public func inspectActivePopup(pid: pid_t, windowID: CGWindowID) async -> SemanticPopupSnapshot? {
        let version = registry.version
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.inspect(pid: pid, windowID: windowID, version: version))
            }
        }
    }

    private func inspect(pid: pid_t, windowID: CGWindowID, version: UInt64) -> SemanticPopupSnapshot? {
        guard registry.version == version else { return nil }
        let snapshot = Self.read(pid: pid, windowID: windowID)
        return registry.publish(snapshot, version: version)?.popup
    }

    /// Re-read before Escape, so a late dismissal cannot close the next dialog.
    public func validatePopup(pid: pid_t, windowID: CGWindowID, signature: String) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let revision = self.registry.lookup(windowID: windowID),
                      revision.snapshot.pid == pid, revision.signature == signature,
                      Self.read(pid: pid, windowID: windowID) == revision.snapshot,
                      self.registry.lookup(windowID: windowID)?.signature == signature else {
                    continuation.resume(returning: false)
                    return
                }
                continuation.resume(returning: true)
            }
        }
    }

    public func invokeAction(nodeID: UInt64) -> Bool {
        queue.sync { press(nodeID: nodeID, windowID: 0) == .dispatched }
    }

    public func invokeAction(nodeID: UInt64, windowID: CGWindowID,
                             authorized: @escaping @Sendable () -> Bool = { true }) async -> CommandDispatch {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.press(nodeID: nodeID, windowID: windowID, authorized: authorized))
            }
        }
    }

    private func press(nodeID: UInt64, windowID: CGWindowID,
                       authorized: @Sendable () -> Bool = { true }) -> CommandDispatch {
        guard let revision = registry.lookup(windowID: windowID, nodeID: nodeID),
              let item = revision.targets[nodeID]?.last,
              Self.read(pid: revision.snapshot.pid, windowID: windowID) == revision.snapshot,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == revision.snapshot.pid,
              authorized(), registry.consume(revision) else { return .stale }
        // Reading labels uses a short AX timeout. An explicit, single-use
        // press may wait for the sheet dismissal animation to complete.
        AXUIElementSetMessagingTimeout(item.element, 0.75)
        return CommandDispatch.press(item.element)
    }

    /// A modal can be an extra layer-zero window in front of its document.
    /// Avoid pairing it with a different document in the same process.
    static func matchesOwner(windowID: CGWindowID, modalFrame: CGRect?,
                             windows: [(id: CGWindowID, frame: CGRect)]) -> Bool {
        if windowID == 0 { return true }
        guard let front = windows.first else { return false }
        if front.id == windowID { return true }
        guard let frame = modalFrame, windows.dropFirst().first?.id == windowID else { return false }
        return abs(frame.minX - front.frame.minX) <= 2 && abs(frame.minY - front.frame.minY) <= 2
            && abs(frame.width - front.frame.width) <= 2 && abs(frame.height - front.frame.height) <= 2
    }

    public static func matchesOwner(pid: pid_t, windowID: CGWindowID, modalFrame: CGRect?) -> Bool {
        if windowID == 0 { return true }
        let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return matchesOwner(pid: pid, windowID: windowID, modalFrame: modalFrame, entries: entries)
    }

    static func matchesOwner(pid: pid_t, windowID: CGWindowID, modalFrame: CGRect?,
                             entries: [[String: Any]]) -> Bool {
        var windows = [(CGWindowID, CGRect)]()
        for entry in entries where entry[kCGWindowOwnerPID as String] as? pid_t == pid {
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  let rect = entry[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = rect["X"], let y = rect["Y"], let width = rect["Width"], let height = rect["Height"] else { continue }
            let frame = CGRect(x: x, y: y, width: width, height: height)
            // A separate dialog can be small or above layer zero. Check it
            // before AX reads its text, even for a native (non-video) popup.
            let modal = modalFrame.map {
                abs($0.minX - x) <= 2 && abs($0.minY - y) <= 2
                    && abs($0.width - width) <= 2 && abs($0.height - height) <= 2
            } ?? false
            guard modal || (entry[kCGWindowLayer as String] as? Int == 0 && width >= 120 && height >= 120)
            else { continue }
            guard let sharing = entry[kCGWindowSharingState as String] as? Int,
                  sharing == 1 || sharing == 2 else { return false }
            windows.append((id, frame))
            if id == windowID || windows.count == 2 { break }
        }
        return matchesOwner(windowID: windowID, modalFrame: modalFrame, windows: windows)
    }

    private static func read(pid: pid_t, windowID: CGWindowID) -> MenuSnapshot? {
        guard AXIsProcessTrusted(), pid > 0, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard let focus = MenuAX.element(app, kAXFocusedWindowAttribute) ?? MenuAX.element(app, kAXMainWindowAttribute)
        else { return nil }
        let subrole = MenuAX.value(focus, kAXSubroleAttribute) as? String
        let dialog = subrole == kAXDialogSubrole || subrole == kAXSystemDialogSubrole
        // Only poll the window and application. Editable control focus remains tap-triggered.
        let shown = MenuAX.element(focus, kAXShownMenuUIElementAttribute)
            ?? MenuAX.element(app, kAXShownMenuUIElementAttribute)
        let appChildren = MenuAX.children(app, limit: 16)
        let winChildren = MenuAX.children(focus, limit: 20)
        var sheet: AXUIElement?
        let deadline = ProcessInfo.processInfo.systemUptime + 0.18
        for child in (shown.map { [$0] } ?? []) + appChildren + winChildren {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            switch MenuAX.role(child) {
            case kAXMenuRole:
                guard matchesOwner(pid: pid, windowID: windowID, modalFrame: dialog ? MenuAX.frame(focus) : nil)
                else { return nil }
                var reader = MenuReader(popup: true)
                let items = reader.read(child)
                let visible = items.filter { !$0.separator }
                let unsupported = reader.incomplete || visible.isEmpty
                let frame = MenuAX.frame(child)
                if visible.isEmpty && frame == nil { continue }
                return MenuSnapshot(pid: pid, windowID: windowID, focus: focus, root: child, kind: "menu",
                                    title: MenuAX.value(child, kAXTitleAttribute) as? String ?? "",
                                    frame: frame, requiresFullView: unsupported, entries: unsupported ? [] : visible)
            case kAXSheetRole:
                if winChildren.contains(child) { sheet = child }
            default: continue
            }
        }
        let root: AXUIElement
        let kind: String
        if let sheet {
            root = sheet
            kind = "sheet"
        } else if dialog || MenuAX.role(focus) == kAXSheetRole {
            root = focus
            kind = dialog ? "dialog" : "sheet"
        } else {
            return nil
        }
        let frame = MenuAX.frame(root)
        guard matchesOwner(pid: pid, windowID: windowID, modalFrame: frame) else { return nil }
        var snapshot = MenuSnapshot(pid: pid, windowID: windowID, focus: focus, root: root, kind: kind, frame: frame)
        inspectDialog(&snapshot)
        return snapshot
    }

    /// Simple confirmations can use native buttons. Leave form fields, browsing controls
    /// and unknown widgets visible in the original dialog. Never read text-field values.
    static func supportsNativeDialog(role: String) -> Bool {
        [kAXWindowRole, kAXSheetRole, kAXGroupRole, kAXImageRole, kAXStaticTextRole,
         kAXButtonRole, "AXSeparator"].contains(role)
    }

    private static func inspectDialog(_ snapshot: inout MenuSnapshot) {
        let root = snapshot.root
        let defaultButton = MenuAX.element(root, kAXDefaultButtonAttribute)
        let cancelButton = MenuAX.element(root, kAXCancelButtonAttribute)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.16
        var texts = [String]()
        var buttons = [MenuEntry]()
        var queue = [(element: root, depth: 0)]
        var cursor = 0
        snapshot.requiresFullView = true
        while cursor < queue.count {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return }
            let (element, depth) = queue[cursor]
            cursor += 1
            let role = MenuAX.role(element)
            guard supportsNativeDialog(role: role) else { return }
            switch role {
            case kAXButtonRole:
                guard buttons.count < 8, let attrs = MenuAX.attributes(element, [kAXTitleAttribute,
                        kAXDescriptionAttribute, kAXEnabledAttribute]) else { return }
                let title = (attrs[kAXTitleAttribute] as? String) ?? (attrs[kAXDescriptionAttribute] as? String) ?? ""
                guard !title.isEmpty else { return }
                buttons.append(MenuEntry(element: element, title: title, shortcut: element == cancelButton ? "⎋" : "",
                                         enabled: attrs[kAXEnabledAttribute] as? Bool ?? false,
                                         isDefault: element == defaultButton))
            case kAXStaticTextRole:
                let text = (MenuAX.value(element, kAXValueAttribute) as? String)
                    ?? (MenuAX.value(element, kAXTitleAttribute) as? String) ?? ""
                if !text.isEmpty {
                    guard texts.count < 6, text.count <= 2048 else { return }
                    texts.append(text)
                }
            case kAXImageRole, "AXSeparator": continue
            default:
                let children = MenuAX.children(element, limit: 25)
                guard depth < 6, children.count <= 24, queue.count + children.count <= 80 else { return }
                queue.append(contentsOf: children.map { ($0, depth + 1) })
            }
        }
        guard !buttons.isEmpty else { return }
        snapshot.title = texts.first ?? (MenuAX.value(root, kAXTitleAttribute) as? String) ?? ""
        snapshot.message = texts.dropFirst().joined(separator: "\n")
        snapshot.entries = buttons
        snapshot.requiresFullView = false
    }
}
