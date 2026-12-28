/// Accessed under the session lock. Revocation invalidates work even if
/// re-enabled by the same peer before image compression finishes.
struct ClipboardSubscription {
    struct Permit: Equatable {
        let session: UInt64
        let revision: UInt64
    }
    private(set) var permit: Permit?
    private var revision: UInt64 = 0
    private var previous: Int?

    mutating func set(_ enabled: Bool, session: UInt64) {
        if enabled, session != 0, permit?.session == session { return }
        revision &+= 1
        previous = nil
        permit = enabled && session != 0 ? Permit(session: session, revision: revision) : nil
    }

    mutating func shouldRead(_ count: Int, under grant: Permit) -> Bool {
        guard permit == grant else { return false }
        defer { previous = count }
        guard let previous else { return false } // Ignore the pre-subscription pasteboard.
        return previous != count
    }

    mutating func injected(_ count: Int) { previous = count }
}
