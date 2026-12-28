import Foundation

/// Confined to the coordinator lock. Zero IDs are accepted only from legacy peers.
struct InteractionContext {
    var stream: UInt64 = 0
    var request: UInt64 = 0
    var tap: UInt64 = 0
    var menu: UInt64 = 0
    var popup: UInt64 = 0
    private(set) var supportsWholeWindow = false
    var legacy = true
    private var lastAction: UInt64 = 0

    mutating func selectWindow(requestID: UInt64, supportsWholeWindow: Bool = false) {
        self.supportsWholeWindow = supportsWholeWindow && requestID != 0
        request = requestID
        if requestID != 0 { legacy = false }
        changeStream(0)
    }

    mutating func changeStream(_ id: UInt64) {
        stream = id
        lastAction = 0
        tap = 0
        menu = 0
        popup = 0
    }

    func accepts(_ incoming: UInt64, window: UInt32, active: UInt32?) -> Bool {
        guard let active, stream != 0 else { return false }
        if legacy && incoming == 0 { return window == 0 || window == active }
        return incoming == stream && window == active
    }

    // Ordered reliable channel. Do not execute a repeated or reordered command.
    mutating func claim(_ id: UInt64, stream incoming: UInt64) -> Bool {
        if id == 0 { return true }
        guard incoming == stream, stream != 0, id > lastAction else { return false }
        lastAction = id
        return true
    }

    func acceptsTap(_ incoming: UInt64) -> Bool {
        incoming == 0 || incoming == tap
    }

    func acceptsMenu(_ id: UInt64, popupAction: Bool) -> Bool {
        if legacy && id == 0 { return true }
        return id != 0 && (popupAction ? id == popup : popup == 0 && id == menu)
    }
}

/// The layout pass sees the same whole window independently of the video
/// pipeline. A still frame is normal. Require a change between two probes
/// and a further grace interval without any encoder output before acting.
struct SourceProgress {
    enum Decision { case wait, restart, stop }
    private var previous: (stream: UInt64, count: UInt64, token: Int)?
    private var changedSince: TimeInterval?
    private var lastRestart: TimeInterval?
    private var hold: (stream: UInt64, encoded: UInt64)?

    /// A visual change without encoder progress is evidence to pause input.
    /// Static documents and a new encoder/stream must never inherit the hold.
    func blocks(stream: UInt64, encoded: UInt64) -> Bool {
        guard let hold else { return false }
        return hold.stream == stream && hold.encoded == encoded
    }


    mutating func observe(stream: UInt64, encoded: UInt64, token: Int, now: TimeInterval) -> Decision {
        let old = previous
        previous = (stream, encoded, token)
        guard let old, old.stream == stream, old.count == encoded, stream != 0 else {
            changedSince = nil
            hold = nil
            return .wait
        }
        if old.token != token && changedSince == nil {
            hold = (stream, encoded)
            changedSince = now
        }
        guard let changedSince, now - changedSince >= 0.8 else { return .wait }
        self.changedSince = nil
        if let lastRestart, now - lastRestart < 20 { return .stop }
        return .restart
    }

    mutating func restarting(at now: TimeInterval) {
        previous = nil
        changedSince = nil
        lastRestart = now
    }
}
