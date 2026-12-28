/// UIKit may report both unmarkText and editingChanged for one candidate.
/// Wait one run-loop turn for the final text and consume the field only once.
struct DirectTextEdit {
    static let sentinel = "\u{200B}"
    private(set) var composing = false
    private(set) var settling = false
    private(set) var generation: UInt64 = 0
    var busy: Bool { composing || settling }

    enum Action: Equatable {
        case preview(String), settle, reset, commit(String)
    }

    // UIKit can call editingChanged during setMarkedText, before the
    // marked range is visible to the delegate. Protect that interval too.
    mutating func beginMark() { composing = true }

    mutating func beginSettlement() -> UInt64? {
        guard !settling else { return nil }
        settling = true
        return generation
    }

    mutating func reset() {
        composing = false
        settling = false
        generation &+= 1
    }

    mutating func change(raw: String, marked: String?, secure: Bool, settled: Bool = false) -> Action {
        if settled { settling = false }
        if let marked {
            composing = true
            return .preview(secure ? "" : Self.payload(marked))
        }
        if busy && !settled { return .settle }
        reset()
        let payload = Self.payload(raw)
        // A cancelled composition can empty the field. Only an explicit
        // deleteBackward outside a composition may delete text on the Mac.
        return payload.isEmpty ? .reset : .commit(payload)
    }

    private static func payload(_ text: String) -> String {
        text.hasPrefix(sentinel) ? String(text.dropFirst()) : text
    }
}
