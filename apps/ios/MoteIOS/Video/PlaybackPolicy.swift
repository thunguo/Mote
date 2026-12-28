import Foundation

/// Reserve space before dispatch, so the work queue itself cannot grow without bound.
/// All state is protected by the decoder's admission lock.
struct DecodeAdmission {
    struct Ticket: Sendable {
        fileprivate let generation: UInt64
        fileprivate let isKeyframe: Bool
    }

    enum Decision {
        case admit(Ticket)
        case ignore
        case drop(requestKeyframe: Bool)
    }

    private(set) var isPaused = false
    private var generation: UInt64 = 0
    private var outstanding = 0
    private var outstandingKeyframes = 0
    private var lastAdmitted: UInt32?
    private var lastRequest: TimeInterval?

    mutating func reset(paused: Bool) {
        generation &+= 1
        isPaused = paused
        lastAdmitted = nil
        lastRequest = nil
        outstandingKeyframes = 0
        // Old tickets still occupy memory until the serial worker releases them.
    }

    mutating func admit(id: UInt32, isKeyframe: Bool, now: TimeInterval) -> Decision {
        guard !isPaused else { return .ignore }
        // One frame being decoded + two waiting. Reserve one extra slot for recovery.
        let continuous = lastAdmitted.map { $0 &+ 1 == id } ?? false
        guard outstanding < (isKeyframe ? 4 : 3), isKeyframe || continuous else {
            lastAdmitted = nil
            return .drop(requestKeyframe: requestIfDue(now))
        }
        outstanding += 1
        if isKeyframe {
            outstandingKeyframes += 1
            // The previous request has been answered. If this IDR is corrupt,
            // ask again even if there is no follow-up packet on a static screen.
            lastRequest = nil
        }
        lastAdmitted = id
        return .admit(Ticket(generation: generation, isKeyframe: isKeyframe))
    }

    func isCurrent(_ ticket: Ticket) -> Bool {
        ticket.generation == generation && !isPaused
    }

    /// Returns whether the caller needs to request another IDR.
    mutating func finish(_ ticket: Ticket, succeeded: Bool, now: TimeInterval) -> Bool {
        outstanding -= 1
        guard isCurrent(ticket) else { return false }
        if ticket.isKeyframe { outstandingKeyframes -= 1 }
        // A queued IDR can independently recover from an earlier decode failure.
        guard !succeeded, outstandingKeyframes == 0 else { return false }
        lastAdmitted = nil
        return requestIfDue(now)
    }

    private mutating func requestIfDue(_ now: TimeInterval) -> Bool {
        if let lastRequest, now - lastRequest < 0.18 { return false }
        lastRequest = now
        return true
    }
}

/// A frame may be redrawn for zoom, rotation, or a second canvas. Count it only
/// once, and only when the main drawable actually reached the screen.
struct VideoPresentation {
    private(set) var version: UInt64 = 0
    private var lastPresented: UInt64 = 0
    private var retries = 0
    private var retryView: UInt64 = 0
    // A nil floor holds the last drawable while the requested crop is unknown.
    var minimumCapture: UInt64? = 0

    func canDraw(_ capture: UInt64) -> Bool {
        minimumCapture.map { capture >= $0 } ?? false
    }

    mutating func submit() {
        version &+= 1
        retries = 0
    }

    /// A static window can deliver just one buffer. A zero Metal presentation
    /// time never unlocks input. Redraw the live buffer with bounded backoff.
    mutating func retryDelay(_ submitted: UInt64, capture: UInt64, view: UInt64 = 0) -> Int? {
        let delays = [32, 80, 160, 320]
        guard submitted == version, canDraw(capture), retries != .max, view >= retryView else { return nil }
        if view != retryView {
            retries = 0
            retryView = view
        }
        guard retries < delays.count else { return nil }
        defer { retries += 1 }
        return delays[retries]
    }

    mutating func reset() {
        retries = .max
        lastPresented = version
        minimumCapture = 0
    }

    mutating func didPresent(_ submitted: UInt64, time: TimeInterval) -> Bool {
        guard time > 0, submitted > lastPresented, submitted <= version else { return false }
        lastPresented = submitted
        return true
    }
}
