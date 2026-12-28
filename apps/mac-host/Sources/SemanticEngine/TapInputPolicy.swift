import AppKit
import ApplicationServices

/// Facts about one AX element. Never read the field value, selected text or placeholder.
struct TapInputSignals {
    let role: String
    var subrole = ""
    var enabled: Bool?
    var editable: Bool?
    var writableValue = false
    var writableSelectionText = false
    var validRange = false
    var hasCaret = false

    static let controls: Set<String> = [
        "AXButton", "AXCheckBox", "AXDisclosureTriangle", "AXMenuItem", "AXLink", "AXRadioButton",
        "AXSlider", "AXTab", "AXToolbar", "AXMenuBarItem", "AXSwitch", "AXPopUpButton"
    ]
    static let navigation: Set<String> = ["AXRow", "AXLink", "AXListItem", "AXOutlineRow"]

    var secure: Bool { role == "AXSecureTextField" || subrole == "AXSecureTextField" }
    var acceptsInput: Bool {
        guard enabled != false, editable != false, !Self.controls.contains(role),
              !Self.navigation.contains(role),
              !["AXWindow", "AXApplication", "AXScrollArea", "AXSplitGroup"].contains(role) else { return false }
        if secure || ["AXTextField", "AXSearchField", "AXComboBox"].contains(role) || subrole == "AXSearchField" {
            return true
        }
        if role == "AXTextArea" && writableValue { return true }
        if editable == true && ["AXTextArea", "AXGroup", "AXStaticText", "AXWebArea"].contains(role) {
            return true
        }
        // A selectable read-only view can have a writable selected RANGE.
        // Only a writable value or replaceable selected TEXT supplies write evidence.
        guard validRange, !["", "AXStaticText", "AXImage"].contains(role) else { return false }
        return writableValue || (writableSelectionText && (hasCaret || editable == true))
    }

    static func contains(_ point: CGPoint, in frame: CGRect?) -> Bool {
        guard let frame, frame.width > 4, frame.height > 4, !frame.isInfinite else { return false }
        return frame.insetBy(dx: -4, dy: -4).contains(point)
    }
}

/// Only the initiating tap can trigger these checks. Never repeat the click.
enum TapInputTiming {
    static let delaysMs = [80, 110, 160]
    static let deadlineMs = 850
}

/// An app without accessible content cannot identify a field. Bind this
/// narrower fallback to a stationary pointer, the same click and one window.
struct OpaqueInputWitness {
    let point: CGPoint
    let clicks: UInt32
    let windowFrame: CGRect

    func matches(point current: CGPoint, clicks count: UInt32, windowFrame frame: CGRect) -> Bool {
        clicks == count && windowFrame == frame && frame.contains(current)
            && hypot(current.x - point.x, current.y - point.y) <= 3
    }

    static func unavailable(_ status: AXError) -> Bool {
        status == .noValue || status == .notImplemented || status == .attributeUnsupported
    }

    static func clickCount() -> UInt32 {
        CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
            &+ CGEventSource.counterForEventType(.combinedSessionState, eventType: .rightMouseDown)
            &+ CGEventSource.counterForEventType(.combinedSessionState, eventType: .otherMouseDown)
    }

    @MainActor static func hasTextPointer(at point: CGPoint) -> Bool {
        guard let current = CGEvent(source: nil)?.location,
              hypot(point.x - current.x, point.y - current.y) <= 3,
              let cursor = NSCursor.currentSystem else { return false }
        // Compare only AppKit's system pointer glyph, never screen pixels.
        return [NSCursor.iBeam, NSCursor.iBeamCursorForVerticalLayout].contains { reference in
            cursor.hotSpot == reference.hotSpot && cursor.image.size == reference.image.size
                && cursor.image.tiffRepresentation.map { $0 == reference.image.tiffRepresentation } == true
        }
    }
}

struct EditMenuSignals {
    private var shortcuts: Set<String> = []

    mutating func observe(key: String, modifiers: Int, enabled: Bool) {
        guard modifiers == 0 else { return }
        let command = key.lowercased()
        if command == "x" || command == "c" || (command == "v" && enabled) {
            shortcuts.insert(command)
        }
    }

    var supportsEditing: Bool { shortcuts.count == 3 }
}
