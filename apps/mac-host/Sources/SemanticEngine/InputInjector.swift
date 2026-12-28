import CoreGraphics
import Foundation

/// Universal macOS input synthesizer translating mobile touch, momentum scroll,
/// Unicode text commits (IME-conflict free), and key combos into native CGEvents.
public final class InputInjector: @unchecked Sendable {
    public init() {}

    @discardableResult public func click(at point: CGPoint, rightButton: Bool = false, clickCount: Int64 = 1) -> Bool {
        let downType: CGEventType = rightButton ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = rightButton ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = rightButton ? .right : .left

        guard let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: point, mouseButton: button),
              let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: point, mouseButton: button) else {
            return false
        }
        down.setIntegerValueField(.mouseEventClickState, value: clickCount)
        up.setIntegerValueField(.mouseEventClickState, value: clickCount)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    public func moveCursor(to point: CGPoint) {
        guard let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
            return
        }
        move.post(tap: .cghidEventTap)
    }

    public func mouseDown(at point: CGPoint) {
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) else {
            return
        }
        ev.post(tap: .cghidEventTap)
    }

    public func mouseUp(at point: CGPoint) {
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else {
            return
        }
        ev.post(tap: .cghidEventTap)
    }

    public func scroll(deltaX: Int32, deltaY: Int32) {
        guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: deltaY, wheel2: deltaX, wheel3: 0) else {
            return
        }
        ev.post(tap: .cghidEventTap)
    }

    public enum TextDelivery: Sendable { case sent, rejected, failed, partial }

    private static let chunkLimit = 20
    private static func isControl(_ character: Character) -> Bool {
        character.unicodeScalars.first?.properties.generalCategory == .control || character.isNewline
    }

    public static func needsMultipleEvents(_ text: String) -> Bool {
        if text.utf16.prefix(chunkLimit + 1).count > chunkLimit { return true }
        return text.first.map { isControl($0) && text.index(after: text.startIndex) != text.endIndex } ?? false
    }

    /// Check the live destination immediately before each event. Never build a
    /// second copy of the entire text or continue iterating after a lost target.
    static func dispatchText(_ text: String, authorized: () async -> Bool,
                             acknowledged: (Int) async -> Bool = { _ in true },
                             emit: ([UInt16]) -> Bool) async -> TextDelivery {
        var posted = false
        var buffer: [UInt16] = []
        func flush() async -> TextDelivery? {
            guard !buffer.isEmpty else { return nil }
            guard await authorized(), !Task.isCancelled else { return posted ? .partial : .rejected }
            guard emit(buffer) else { return posted ? .partial : .failed }
            posted = true
            guard await acknowledged(buffer.count) else { return .partial }
            buffer.removeAll(keepingCapacity: true)
            return nil
        }
        // Keep ordinary graphemes in one event. Long sequences may span
        // events, but never split a surrogate pair.
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            text.formIndex(after: &index)
            let units = String(character).utf16
            // AppKit may interpret an event beginning with a control as just
            // that control. Keep a preceding glyph with the control if it fits,
            // otherwise isolate it (CRLF is a single Swift Character).
            let control = isControl(character)
            let following = !control && index < text.endIndex && isControl(text[index])
                ? String(text[index]).utf16.count : 0
            if buffer.count + units.count + following > chunkLimit, let failure = await flush() { return failure }
            if units.count <= chunkLimit {
                let isolated = control && buffer.isEmpty
                buffer.append(contentsOf: units)
                if isolated, let failure = await flush() { return failure }
            } else {
                for scalar in character.unicodeScalars {
                    if buffer.count + scalar.utf16.count > chunkLimit, let failure = await flush() { return failure }
                    buffer.append(contentsOf: scalar.utf16)
                }
            }
        }
        if let failure = await flush() { return failure }
        return posted ? .sent : .failed
    }

    /// Keep line breaks as Unicode data. Only an explicit key combo can press
    /// Return, so a multi-line paste cannot synthesize a series of submit keys.
    public func commitText(_ text: String, acknowledged: (Int) async -> Bool,
                           authorized: () async -> Bool) async -> TextDelivery {
        await Self.dispatchText(text, authorized: authorized, acknowledged: acknowledged) { units in
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return false }
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return true
        }
    }

    @discardableResult public func sendKeyCombo(keyCode: CGKeyCode, modifiers: UInt32, isDown: Bool, isTap: Bool) -> Bool {
        var flags = CGEventFlags()
        if (modifiers & 1) != 0 { flags.insert(.maskCommand) }
        if (modifiers & 2) != 0 { flags.insert(.maskShift) }
        if (modifiers & 4) != 0 { flags.insert(.maskAlternate) }
        if (modifiers & 8) != 0 { flags.insert(.maskControl) }
        if (modifiers & 16) != 0 { flags.insert(.maskSecondaryFn) }

        if isTap {
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
                down.flags = flags
                up.flags = flags
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                return true
            }
        } else if let ev = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: isDown) {
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
            return true
        }
        return false
    }
}
