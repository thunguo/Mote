import Foundation

/// Only identities and deadlines, never text, command names or a replay queue.
struct ActionReceipts {
    enum Kind: Equatable { case input(UInt64), menu, popup, rail }
    enum Status: UInt32 { case dispatched = 1, targetLost, failed, stale, uncertain }

    struct Ticket {
        let window: UInt32
        let stream: UInt64
        let kind: Kind
        let deadline: UInt64
    }

    private var serial: UInt64 = 0
    private var pending: [UInt64: Ticket] = [:]
    var isEmpty: Bool { pending.isEmpty }
    func contains(_ id: UInt64) -> Bool { pending[id] != nil }

    /// Zero is reserved for legacy Mac peers. On overflow decline the new edit.
    mutating func reserve(window: UInt32, stream: UInt64, kind: Kind, supported: Bool, now: UInt64, textUnits: Int = 0) -> UInt64? {
        guard supported, stream != 0 else { return 0 }
        guard pending.count < 128 else { return nil }
        serial &+= 1
        // A long commit waits for successive focus checks on the Mac.
        // Carry the time allowance, never the paste or its contents.
        let extra = UInt64(min(1_200, max(0, textUnits - 1) / 20)) * 45_000
        pending[serial] = Ticket(window: window, stream: stream, kind: kind, deadline: now + 4_000_000 + extra)
        return serial
    }

    mutating func finish(_ id: UInt64, window: UInt32, stream: UInt64) -> Kind? {
        guard let ticket = pending[id], ticket.window == window, ticket.stream == stream else { return nil }
        pending[id] = nil
        return ticket.kind
    }

    mutating func expire(now: UInt64) -> Bool {
        guard !pending.isEmpty else { return false }
        let count = pending.count
        pending = pending.filter { $0.value.deadline > now }
        return count != pending.count
    }

    mutating func clear() { pending.removeAll() }
}
