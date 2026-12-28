import Network
import Foundation

/// System-wide default route, independent of iroh's selected path. In particular,
/// .other can coexist with Wi-Fi and doesn't tell us whether a VPN is in use.
public struct HostSystemNetwork: Sendable, Equatable {
    public enum Interface: Sendable {
        case wifi, ethernet, cellular, other, loopback
    }

    public let available: Bool
    public let interfaces: [Interface]
    public let expensive: Bool
    public let constrained: Bool

    init(available: Bool, interfaces: [Interface], expensive: Bool, constrained: Bool) {
        self.available = available
        self.interfaces = available ? interfaces : []
        self.expensive = available && expensive
        self.constrained = available && constrained
    }

    init(_ path: NWPath) {
        var interfaces: [Interface] = []
        if path.usesInterfaceType(.wifi) { interfaces.append(.wifi) }
        if path.usesInterfaceType(.wiredEthernet) { interfaces.append(.ethernet) }
        if path.usesInterfaceType(.cellular) { interfaces.append(.cellular) }
        if path.usesInterfaceType(.other) { interfaces.append(.other) }
        if path.usesInterfaceType(.loopback) { interfaces.append(.loopback) }
        self.init(available: path.status == .satisfied, interfaces: interfaces,
                  expensive: path.isExpensive, constrained: path.isConstrained)
    }
}

/// Store only the selected QUIC transport and its measurement. Neither a private
/// IP range nor the presence of a configured relay describes the actual route.
public struct HostNetwork: Sendable, Equatable {
    public enum Transport: UInt8, Sendable {
        case negotiating = 0, privateIP = 1, otherIP = 2, relay = 3
    }

    public let system: HostSystemNetwork?
    public let transport: Transport
    public let quicRTT: UInt32?
    public let relayOnline: Bool
    public let routeRevision: UInt64
    public let sentPackets: UInt64
    public let receivedPackets: UInt64

    public init(system: HostSystemNetwork? = nil, pathKind: UInt8 = 0, rttMs: UInt32 = 0,
                relayOnline: Bool = false, routeRevision: UInt64 = 0,
                sentPackets: UInt64 = 0, receivedPackets: UInt64 = 0) {
        self.system = system
        self.transport = Transport(rawValue: pathKind) ?? .negotiating
        self.quicRTT = transport != .negotiating && rttMs > 0 ? rttMs : nil
        self.relayOnline = relayOnline
        self.routeRevision = transport == .negotiating ? 0 : routeRevision
        self.sentPackets = transport == .negotiating ? 0 : sentPackets
        self.receivedPackets = transport == .negotiating ? 0 : receivedPackets
    }
}

/// Every NWPath callback after the initial observation may indicate a change,
/// including two different Wi-Fi networks with identical interface summaries.
struct HostPathUpdates {
    private var revision: UInt64 = 0
    private(set) var stopped = false

    mutating func observed() -> UInt64? {
        guard !stopped else { return nil }
        revision &+= 1
        return revision == 1 ? nil : revision
    }
    func current(_ ticket: UInt64) -> Bool { !stopped && revision == ticket }
    mutating func stop() { stopped = true }
}

public struct HostRelaySettings: Sendable, Equatable {
    public enum Mode: UInt8, Sendable {
        case builtIn = 0, publicFallback = 1, privateOnly = 2
    }
    public var mode: Mode
    public var urls: String

    /// Legacy hosts configured with a single relay opted out of the public set.
    /// Invalid stored values must fail validation instead of enabling discovery.
    public init(stored: Any?, legacy: String?) {
        guard let stored else {
            urls = legacy?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            mode = urls.isEmpty ? .builtIn : .privateOnly
            return
        }
        guard let values = stored as? [String: String], let raw = values["mode"],
              let id = UInt8(raw), let mode = Mode(rawValue: id), let urls = values["urls"] else {
            self.mode = .privateOnly
            self.urls = ""
            return
        }
        self.mode = mode
        self.urls = urls
    }

    public var addresses: String {
        mode == .builtIn ? "" : urls.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Match the separators accepted by the relay bridge. Ignore harmless
    /// whitespace and hidden custom URLs while using the built-in strategy.
    public func differs(from saved: Self) -> Bool {
        mode != saved.mode || entries != saved.entries
    }

    private var entries: [String] {
        addresses.components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// A failed switch to private-only must not silently start public relays.
    public func canRestore(_ saved: Self) -> Bool {
        mode != .privateOnly || saved.mode == .privateOnly
    }

    public var stored: [String: String] {
        ["mode": String(mode.rawValue), "urls": addresses]
    }
}

/// Confirm a specific pairing and, for a live action, a specific connection.
/// Replacing a connection under the same display name invalidates the prompt.
public struct HostDeviceAction: Sendable {
    public let peerID: String
    public let sessionID: UInt64?
    public let revoke: Bool

    public init(peerID: String, sessionID: UInt64?, revoke: Bool) {
        self.peerID = peerID
        self.sessionID = sessionID
        self.revoke = revoke
    }

    public func matches(connectedPeer: String?, session: UInt64) -> Bool {
        guard !peerID.isEmpty else { return false }
        if let sessionID {
            return peerID == connectedPeer && sessionID != 0 && sessionID == session
        }
        return revoke && peerID != connectedPeer
    }
}

/// Kept under the session lock. AppKit results can return after a later tap,
/// a peer replacement or teardown. No pending request is a positive result.
struct HostCurtainState {
    private(set) var revision: UInt64 = 0
    private(set) var ids: Set<UInt32> = []
    private(set) var failed = false
    var enabled: Bool { !ids.isEmpty }

    mutating func request() -> UInt64 {
        revision &+= 1
        return revision
    }

    mutating func reset() -> UInt64 {
        ids.removeAll()
        failed = false
        return request()
    }

    mutating func confirm(_ ticket: UInt64, ids: Set<UInt32>, failed: Bool) -> Bool {
        guard revision == ticket else { return false }
        self.ids = failed ? [] : ids
        self.failed = failed
        return true
    }
}

/// Kept under the host session lock. Missing IDs are for legacy feedback only.
struct HostVideoBudget {
    var pathKind: UInt8 = 0
    var rttMs: UInt32 = 0
    var fpsLimit: UInt32 = 0
    var interactiveUntilUs: UInt64 = 0

    mutating func input(at now: UInt64) {
        interactiveUntilUs = now + 300_000
    }

    static func accepts(session: UInt64, stream: UInt64, reportSession: UInt64, reportStream: UInt64) -> Bool {
        session != 0 && stream != 0 && (reportSession == 0 || reportSession == session)
            && (reportStream == 0 || reportStream == stream)
    }

    var startupKbps: UInt32 {
        if rttMs > 250 { return 1_800 }
        guard (pathKind == 1 || pathKind == 2), (1...160).contains(rttMs) else { return 2_800 }
        return 4_000
    }

    /// A zero ABR limit selects the previous relay / high-RTT pacing policy.
    /// The client's lower power/thermal budget always takes precedence.
    func intervalUs(sourceFPS: UInt32, clientLimit: UInt32, now: UInt64 = 0) -> UInt64 {
        let power: UInt64 = clientLimit > 0 && clientLimit < sourceFPS ? 960_000 / UInt64(clientLimit) : 0
        if fpsLimit == 0 {
            let legacy: UInt64 = pathKind == 3 || rttMs > 160 ? (rttMs > 280 ? 45_000 : 32_000) : 0
            return max(legacy, power)
        }
        // Only lift the known 8 fps reading mode for the first input response.
        // 15 fps is the lowest non-reading cap under network pressure.
        let adaptive = fpsLimit == 8 && now < interactiveUntilUs ? 15 : fpsLimit
        let fps = clientLimit == 0 ? adaptive : min(clientLimit, adaptive)
        return fps < sourceFPS ? 1_000_000 / UInt64(fps) : 0
    }
}

/// ScreenCaptureKit can stop delivering buffers as soon as the desktop goes
/// quiet. Keep at most the latest sample until its deadline, including the
/// last change on an otherwise static page. Never retain a timer per sample.
struct HostFramePacer<Frame> {
    enum Action: Equatable {
        case submit
        case schedule(ticket: UInt64, delayUs: UInt64)
        case replaced
    }

    private var ticket: UInt64 = 0
    private var lastUs: UInt64?
    private var pending: Frame?
    private var scheduledInterval: UInt64 = 0

    mutating func reset() {
        lastUs = nil
        pending = nil
        ticket &+= 1
    }

    mutating func offer(_ frame: Frame, now: UInt64, interval: UInt64) -> Action {
        if let lastUs, now >= lastUs, now - lastUs < interval {
            let scheduled = pending != nil && scheduledInterval <= interval
            pending = frame
            if scheduled { return .replaced }
            scheduledInterval = interval
            ticket &+= 1
            return .schedule(ticket: ticket, delayUs: interval - (now - lastUs))
        }
        pending = nil
        self.lastUs = now
        return .submit
    }

    mutating func fire(_ token: UInt64, now: UInt64) -> Frame? {
        guard token == ticket, let frame = pending else { return nil }
        pending = nil
        lastUs = now
        return frame
    }

    /// A requested IDR can immediately use the newest unsent sample. Otherwise
    /// allow the next capture through, without reusing previously sent pixels.
    mutating func forceKeyframe(now: UInt64) -> Frame? {
        if pending == nil { lastUs = nil }
        return fire(ticket, now: now)
    }
}
