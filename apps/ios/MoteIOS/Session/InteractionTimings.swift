import Foundation

/// Save the policy and candidate list atomically. A legacy non-empty URL was
/// an exclusive override. Corrupt policies also fail closed at Rust validation.
struct RelaySettings: Equatable {
    enum Mode: UInt8, CaseIterable { case automatic, fallback, privateOnly }
    var mode: Mode
    var urls: String
    static let key = "mote.ios.relay_candidates"
    static let legacyKey = "mote.ios.custom_relay_url"

    init(defaults: UserDefaults = .standard) {
        self.init(saved: defaults.object(forKey: Self.key), legacy: defaults.string(forKey: Self.legacyKey))
    }

    init(saved: Any?, legacy: String?) {
        if let saved {
            let settings = saved as? [String: String]
            urls = settings?["urls"] ?? ""
            mode = settings?["mode"].flatMap(UInt8.init).flatMap(Mode.init(rawValue:)) ?? .privateOnly
        } else {
            urls = legacy?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            mode = urls.isEmpty ? .automatic : .privateOnly
        }
    }

    var candidates: String { mode == .automatic ? "" : urls.trimmingCharacters(in: .whitespacesAndNewlines) }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(["mode": String(mode.rawValue), "urls": candidates], forKey: Self.key)
        defaults.removeObject(forKey: Self.legacyKey)
    }
}

/// Enqueue after invalidating the previous bridge. An old write can already
/// be inside the FFI, past its epoch check. Both send queues must pass their
/// markers before the same client is allowed to bind a new control session.
func pendingClientWrites(control: DispatchQueue, semantic: DispatchQueue) -> DispatchGroup {
    let writes = DispatchGroup()
    control.async(group: writes) {}
    semantic.async(group: writes) {}
    return writes
}

/// A path revision belongs to the existing authenticated QUIC session.
/// Verify a live reselection without discarding the user's gesture or draft.
struct RouteContinuity {
    enum Link { case unavailable, cellular, wifi, wired, other }
    enum Action { case keep, probe, suspend }
    private var deadline: UInt64?
    private var probes = Set<UInt64>()

    static func needsMigration(from old: Link?, to new: Link) -> Bool {
        guard let old else { return false }
        return old != new
    }

    mutating func observe(old: UInt8, new: UInt8, previous: UInt64, revision: UInt64,
                          controlMS: UInt32?, recovering: Bool, at now: UInt64) -> Action {
        guard RouteRecovery.changed(old: old, new: new, previous: previous, revision: revision)
        else { return .keep }
        // Missing selection, an existing outage, or no recent control reply
        // needs the full selected path + pong + fresh presentation gate.
        guard old != 0, new != 0, !recovering, let controlMS else { return .suspend }
        guard deadline == nil else { return .keep }
        deadline = now + min(2_000_000, max(1_000_000, UInt64(controlMS) * 4_000))
        return .probe
    }

    mutating func sent(_ token: UInt64) {
        if deadline != nil { probes.insert(token) }
    }

    // Only called for a current, validated control reply. A pre-change ping
    // cannot clear the deadline, and repeated revisions cannot extend it.
    mutating func acknowledged(_ token: UInt64) {
        if probes.contains(token) { self = .init() }
    }

    func timedOut(at now: UInt64) -> Bool {
        guard let deadline else { return false }
        return now >= deadline
    }
}

/// Same-connection migration first requires a selected path and a matching
/// control reply. A canvas also requires a fresh frame after the Mac's pong.
/// Mac receive and capture timestamps share a clock. All waits use phone uptime.
struct RouteRecovery {
    enum Step: Equatable { case idle, requestFrame, resume, reopen, reconnect }
    private var started: UInt64?
    private var captureFloor: UInt64?
    private var requested = false
    private var interruptedRelay = false
    var pending: Bool { started != nil }

    static func changed(old: UInt8, new: UInt8, previous: UInt64, revision: UInt64) -> Bool {
        (old != 0 && old != new) || (previous != 0 && revision != 0 && previous != revision)
    }

    mutating func begin(at time: UInt64, relayInterruption: Bool = false) {
        if started == nil { started = time }
        interruptedRelay = interruptedRelay || relayInterruption
        captureFloor = nil
        requested = false
    }

    /// A closing reader can report its EOF before the failover task's reason.
    /// Only skip the ordinary initial backoff for this connection's outage.
    func shouldRedialImmediately(reason: String) -> Bool {
        reason == "relay failover" || (interruptedRelay && reason == "control stream closed")
    }

    mutating func confirm(hostTime: UInt64, selected: Bool) {
        guard pending, selected, hostTime > 0, captureFloor == nil else { return }
        interruptedRelay = false
        captureFloor = hostTime
    }

    mutating func poll(at now: UInt64, canvas: Bool, selected: Bool, fresh: UInt64? = nil) -> Step {
        guard let started, now >= started else { return .idle }
        if let floor = captureFloor, selected {
            if !canvas || (fresh ?? 0) >= floor {
                self = .init()
                return .resume
            }
            if now - started >= 4_000_000 {
                self = .init()
                return .reopen
            }
            if !requested && now - started >= 1_000_000 {
                requested = true
                return .requestFrame
            }
        } else if now - started >= 7_000_000 {
            self = .init()
            return .reconnect
        }
        return .idle
    }
}

/// Durations only, local to the current connection group. No host or window identifiers.
struct InteractionTimings {
    enum Kind: Int, Hashable { case open, pane, foreground, reconnect, network, visibleChange, stall, probeWait, redial, tapReceipt }
    struct Row: Identifiable, Equatable {
        let route: UInt8
        let kind: Kind
        var id: Int { Int(route) * 100 + kind.rawValue }
        private var samples: [UInt32] = []
        var failures = 0
        var count: Int { samples.count }
        var totalMs: UInt64 { samples.reduce(0) { $0 + UInt64($1) } }
        var median: UInt32? { samples.isEmpty ? nil : samples.sorted()[(count - 1) / 2] }
        var p95: UInt32? { count < 20 ? nil : samples.sorted()[(count * 95 - 1) / 100] }

        init(route: UInt8, kind: Kind) {
            self.route = route
            self.kind = kind
        }

        mutating func add(_ ms: UInt32?) {
            guard let ms else { failures += 1; return }
            if count == 120 { samples.removeFirst() }
            samples.append(ms)
        }
    }

    private(set) var rows = [Row]()
    private var starts = [Kind: UInt64]()
    var waiting: Bool { !starts.isEmpty }

    mutating func start(_ kind: Kind, at time: UInt64) {
        if kind == .open || kind == .pane {
            starts[.open] = nil
            starts[.pane] = nil
        }
        // A second path notification during the same migration must not move the start.
        if starts[kind] == nil { starts[kind] = time }
    }

    mutating func add(_ kind: Kind, route: UInt8, ms: UInt32?) {
        let key = route <= 3 ? route : 0
        if let i = rows.firstIndex(where: { $0.kind == kind && $0.route == key }) {
            rows[i].add(ms)
        } else {
            var row = Row(route: key, kind: kind)
            row.add(ms)
            rows.append(row)
            rows.sort { $0.id < $1.id }
        }
    }

    mutating func finish(route: UInt8, at time: UInt64, failed: Bool = false) {
        for kind in starts.keys { finish(kind, route: route, at: time, failed: failed) }
    }

    mutating func finish(_ kind: Kind, route: UInt8, at time: UInt64, failed: Bool = false) {
        guard let start = starts[kind], time >= start else { return }
        add(kind, route: route, ms: failed ? nil : UInt32(clamping: (time - start) / 1_000))
        starts[kind] = nil
    }

    mutating func cancel() { starts.removeAll() }
}

/// An address class says nothing about the interface in use or how long a
/// round trip takes. The local QUIC snapshot owns the displayed route.
struct NetworkReadings {
    struct Path: Equatable {
        let kind: UInt8
        let rtt: UInt32?

        init(_ kind: UInt8 = 0, _ rtt: UInt32 = 0) {
            self.kind = (1...3).contains(kind) ? kind : 0
            self.rtt = self.kind != 0 && rtt > 0 ? rtt : nil
        }
    }

    private(set) var phone = Path()
    private(set) var host = Path()
    private(set) var control: UInt32?
    private var phoneAt: UInt64?
    private var hostAt: UInt64?
    private var controlAt: UInt64?

    mutating func local(_ path: Path, at now: UInt64) {
        phone = path
        phoneAt = now
    }

    mutating func remote(_ path: Path, at now: UInt64) {
        host = path
        hostAt = now
    }

    mutating func acknowledged(_ ms: UInt32, at now: UInt64) {
        control = ms
        controlAt = now
    }

    /// Only expire display samples. This must never extend a connection deadline.
    mutating func expire(at now: UInt64) {
        if let phoneAt, now >= phoneAt + 5_000_000 { phone = Path(); self.phoneAt = nil }
        if let hostAt, now >= hostAt + 5_000_000 { host = Path(); self.hostAt = nil }
        if let controlAt, now >= controlAt + 5_000_000 { control = nil; self.controlAt = nil }
    }
}

/// Compare each cumulative count only with itself, never with a counter from
/// another clock, stream, or connection. The result is diagnostic only.
struct VideoStageProgress {
    enum Stage: Int, CaseIterable {
        case capture, encode, write, receive, decode, display

        var feedbackCode: UInt32 {
            switch self {
            case .write, .receive: 1
            case .decode, .display: 2
            case .capture, .encode: 3
            }
        }
    }
    private var counts = [UInt64]()
    private var lastProgress = [UInt64]()
    private var lastReport: UInt64?

    mutating func update(captured: UInt64, encoded: UInt64, written: UInt64,
                         received: UInt64, decoded: UInt64, displayed: UInt64, at now: UInt64) {
        let next = [captured, encoded, written, received, decoded, displayed]
        if counts.isEmpty || zip(next, counts).contains(where: { $0.0 < $0.1 }) {
            lastProgress = Array(repeating: now, count: next.count)
        } else {
            for i in next.indices where next[i] > counts[i] { lastProgress[i] = now }
        }
        counts = next
        lastReport = now
    }

    /// No updated host report, no signal. No change anywhere can be a still
    /// page or a source freeze. Distinguish those via Mac-side evidence only.
    func waiting(at now: UInt64) -> Stage? {
        guard let lastReport, now >= lastReport, now - lastReport < 3_000_000 else { return nil }
        for i in lastProgress.indices.dropFirst() {
            if lastProgress[i - 1] == lastReport, lastProgress[i - 1] > lastProgress[i],
               now - lastProgress[i] >= 1_000_000 {
                return Stage(rawValue: i)
            }
        }
        return nil
    }
}

/// Input carries only its phase. Reading requires a quiet period with no
/// known backlog. A delayed end event cannot leave the stream in scroll mode.
struct VideoActivity {
    enum Kind: UInt32 {
        case legacy = 0, reading, scrolling, settling, input, dynamic
    }
    struct Hints: Equatable {
        var activity: Kind = .legacy
        var bottleneck: UInt32 = 0
        var networkCost: UInt32 = 0
        var videoLagMs: UInt32 = 0
    }

    private var gesture: (kind: Kind, until: UInt64)?
    private var quietSince: UInt64?

    mutating func input(at now: UInt64) {
        gesture = (.input, now + 600_000)
    }

    mutating func scroll(ended: Bool, at now: UInt64) {
        gesture = ended ? (.settling, now + 750_000) : (.scrolling, now + 500_000)
    }

    mutating func feedback(at now: UInt64, enabled: Bool, displayedFPS: Float,
                           stage: VideoStageProgress.Stage?, lag: UInt32,
                           expensive: Bool, constrained: Bool) -> Hints {
        guard enabled else {
            self = .init()
            return .init()
        }
        let activity: Kind
        if let gesture, now < gesture.until {
            activity = gesture.kind
            quietSince = nil
        } else if displayedFPS > 5 || stage != nil || lag != 0 {
            quietSince = nil
            activity = .dynamic
        } else {
            if quietSince == nil { quietSince = now }
            activity = now >= (quietSince ?? now) + 1_250_000 ? .reading : .dynamic
        }
        return Hints(activity: activity, bottleneck: stage?.feedbackCode ?? 0,
                     networkCost: constrained ? 2 : expensive ? 1 : 0, videoLagMs: lag)
    }
}

/// Idle desktops produce no frames. Arm once after real input and cap the watch
/// at four seconds. A lost update can cause one probe, never a stream of IDRs.
struct FrameRecovery {
    private var waitingSince: UInt64?
    private var requested = false
    private var scrollEnded: UInt64?
    private var lossDuringScroll = false
    private var scrolling = false
    private var lastIDR: UInt64?

    mutating func input(at time: UInt64) {
        if waitingSince == nil { waitingSince = time; requested = false }
    }

    mutating func scroll(ended: Bool, at time: UInt64) {
        if !scrolling && !ended { lossDuringScroll = false }
        scrolling = !ended
        scrollEnded = ended ? time : nil
        if !ended { input(at: time) }
    }

    mutating func presented(at time: UInt64) -> UInt32? {
        guard let start = waitingSince, time >= start else { return nil }
        waitingSince = nil
        let duration = time - start
        guard duration > 500_000 else { return nil }
        return UInt32(min(duration, 4_000_000) / 1_000)
    }

    mutating func timeout(at time: UInt64) -> UInt32? {
        guard let start = waitingSince, time >= start + 4_000_000 else { return nil }
        return presented(at: time)
    }

    mutating func needsRecovery(at time: UInt64, drops: UInt32, forced: Bool,
                                allowSharpen: Bool = true) -> Bool {
        if scrolling || scrollEnded != nil { lossDuringScroll = lossDuringScroll || drops > 0 }
        var sharpen = false
        if let ended = scrollEnded, time >= ended + 200_000 {
            sharpen = allowSharpen && lossDuringScroll && time <= ended + 1_000_000
            scrollEnded = nil
            lossDuringScroll = false
        }
        let stalled = waitingSince.map { time >= $0 + 800_000 } == true && !requested
        guard forced || ((stalled || sharpen) && lastIDR.map({ time >= $0 + 2_000_000 }) != false) else { return false }
        lastIDR = time
        requested = true
        return true
    }
}

/// Polled by the existing 250 ms foreground task. A still canvas is healthy
/// whenever pongs arrive. Other packets can veto an early timeout, but cannot
/// prove that the outbound control stream works.
struct ConnectionWatch {
    enum Decision: Equatable { case idle, ping, timeout(quietMS: UInt32) }
    private var baseline: UInt64?
    private var lastTick: UInt64 = 0
    private var lastProbe: UInt64 = 0
    private var lastEvidence: UInt64 = 0
    private var extraProbes = 0
    private var graceUntil: UInt64 = 0
    private var stalledUntil: UInt64 = 0

    /// Call immediately before the first ping. Repeated route notifications
    /// never renew the original ten-second no-response budget.
    mutating func begin(at now: UInt64, migrating: Bool = false) {
        if !migrating || baseline == nil {
            baseline = now
            extraProbes = 0
            stalledUntil = 0
        }
        lastTick = now
        lastProbe = now
        lastEvidence = now
        graceUntil = migrating ? now + 6_500_000 : now
    }

    /// Only called for a matched, current-generation pong after validation.
    mutating func acknowledged(at now: UInt64) {
        guard let baseline, now >= baseline else { return }
        self.baseline = now
        stalledUntil = 0
        extraProbes = 0
        graceUntil = now
    }

    mutating func heardHost(at now: UInt64) {
        lastEvidence = max(lastEvidence, now)
    }

    mutating func poll(at now: UInt64, canvas: Bool, route: UInt8, rttMS: UInt32) -> Decision {
        guard let baseline, now >= lastTick, now >= baseline else { return .idle }
        let delayed = now - lastTick > 1_500_000
        lastTick = now
        if delayed && stalledUntil == 0 {
            // A delayed task may run before queued replies on the main actor.
            // Allow a fresh round trip before acting on stale time.
            lastProbe = now
            stalledUntil = now + 1_250_000
            return .ping
        }
        guard now >= stalledUntil else { return .idle }
        let quiet = now - baseline
        let sinceProbe = now - lastProbe
        let measuredFastIP = (route == 1 || route == 2) && (1...250).contains(rttMS)
        let limit: UInt64 = measuredFastIP ? 4_500_000 : 6_500_000
        let failedChecks = canvas && extraProbes == 2 && quiet >= limit
            && now >= graceUntil && now >= lastEvidence + 2_500_000 && sinceProbe >= 1_000_000
        if failedChecks || quiet >= 10_000_000 {
            self.baseline = nil
            return .timeout(quietMS: UInt32(clamping: quiet / 1_000))
        }
        if sinceProbe >= 2_000_000 {
            lastProbe = now
            return .ping
        }
        // Never increase the normal ping cadence on a responsive connection.
        // Two additional probes per silence episode, independent of FPS.
        if canvas && extraProbes < 2 && quiet >= 2_250_000
            && sinceProbe >= (extraProbes == 0 ? 500_000 : 750_000) {
            extraProbes += 1
            lastProbe = now
            return .ping
        }
        return .idle
    }
}

/// Compare two *Mac* capture timestamps. Only the elapsed wait uses phone uptime.
/// An idle editor, a duplicate redraw, or an older peer is not evidence of loss.
struct VideoProgressWatch {
    enum Decision { case idle, requestFrame, reconnect }
    private(set) var stream: UInt64
    private(set) var latest: UInt64 = 0
    private(set) var displayed: UInt64 = 0
    private var behindSince: UInt64?
    private var reportAt: UInt64?
    private(set) var stalled = false

    init(stream: UInt64 = 0) { self.stream = stream }

    /// Do not allow a path reset to clear an existing input lock. Only a
    /// displayed frame can do that. Renew the grace period for the new path.
    mutating func migrated(at now: UInt64) {
        reportAt = nil
        if behindSince != nil { behindSince = now }
    }

    func lagMs(at now: UInt64) -> UInt32 {
        guard let reportAt, now >= reportAt, now - reportAt < 3_000_000,
              displayed > 0, latest > displayed else { return 0 }
        return UInt32(clamping: (latest - displayed) / 1_000)
    }

    mutating func report(stream: UInt64, encoded: UInt64, at now: UInt64) {
        guard stream != 0, stream == self.stream, encoded >= stream, encoded >= latest else { return }
        reportAt = now
        latest = encoded
        if displayed != 0 && displayed < latest && behindSince == nil { behindSince = now }
    }

    /// The independent window sample changed but the encoder stopped.
    /// A redraw of the old texture cannot satisfy this lower bound.
    mutating func sourceStopped(stream: UInt64, lastEncoded: UInt64, at now: UInt64) -> Bool {
        guard stream == self.stream, stream != 0, lastEncoded >= stream,
              lastEncoded < UInt64.max, lastEncoded >= latest, lastEncoded >= displayed else { return false }
        latest = lastEncoded + 1
        reportAt = now
        if behindSince == nil { behindSince = now }
        stalled = true
        return true
    }

    mutating func presented(_ capture: UInt64, at now: UInt64) {
        guard stream != 0, capture >= stream, capture > displayed else { return }
        displayed = capture
        if capture >= latest {
            behindSince = nil
            stalled = false
        } else if behindSince == nil || (!stalled && latest - capture < 500_000) {
            behindSince = now
        }
    }

    mutating func poll(at now: UInt64, rttMS: UInt32) -> Decision {
        guard let since = behindSince, now >= since else { return .idle }
        // Give control packets overtaking a large IDR time to settle.
        let limit = min(3_000_000, max(1_250_000, UInt64(rttMS) * 2_000 + 500_000))
        if stalled {
            return now - since >= limit + 5_000_000 ? .reconnect : .idle
        }
        guard now - since >= limit else { return .idle }
        stalled = true
        return .requestFrame
    }
}
