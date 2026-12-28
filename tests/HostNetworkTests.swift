@main
struct HostNetworkTests {
    static func main() {
        let system = HostSystemNetwork(available: true, interfaces: [.wifi, .other],
                                       expensive: true, constrained: true)
        let pending = HostNetwork(system: system, pathKind: 0, rttMs: 35, relayOnline: true,
                                  routeRevision: 11, sentPackets: 80, receivedPackets: 10)
        precondition(pending.transport == .negotiating && pending.quicRTT == nil)
        precondition(pending.relayOnline && pending.routeRevision == 0)
        precondition(pending.sentPackets == 0 && pending.receivedPackets == 0)
        precondition(pending.system?.interfaces == [.wifi, .other])
        precondition(system.expensive && system.constrained)

        let direct = HostNetwork(system: system, pathKind: 1, rttMs: 300, relayOnline: true,
                                 routeRevision: 12, sentPackets: 802, receivedPackets: 104)
        precondition(direct.transport == .privateIP && direct.quicRTT == 300 && direct.relayOnline)
        precondition(direct.routeRevision == 12 && direct.sentPackets == 802 && direct.receivedPackets == 104)
        let other = HostNetwork(pathKind: 2, rttMs: 0)
        precondition(other.transport == .otherIP && other.quicRTT == nil && other.system == nil)
        let relay = HostNetwork(pathKind: 3, rttMs: 8)
        precondition(relay.transport == .relay && !relay.relayOnline && relay.quicRTT == 8)
        precondition(HostNetwork(pathKind: .max, rttMs: 5).quicRTT == nil)

        let down = HostSystemNetwork(available: false, interfaces: [.wifi], expensive: true, constrained: true)
        precondition(down.interfaces.isEmpty && !down.expensive && !down.constrained)
        var updates = HostPathUpdates()
        precondition(updates.observed() == nil)
        let first = updates.observed()!
        let replacement = updates.observed()!
        precondition(!updates.current(first) && updates.current(replacement))
        updates.stop()
        precondition(!updates.current(replacement) && updates.observed() == nil)

        let defaults = HostRelaySettings(stored: nil, legacy: nil)
        precondition(defaults.mode == .builtIn && defaults.addresses.isEmpty)
        var config = HostRelaySettings(stored: nil, legacy: " https://relay.test/ ")
        precondition(config.mode == .privateOnly && config.addresses == "https://relay.test/")
        config.mode = .publicFallback
        config.urls = "https://one.test/,https://two.test/\nhttps://three.test/"
        precondition(HostRelaySettings(stored: config.stored, legacy: nil) == config)
        config.mode = .builtIn
        precondition(HostRelaySettings(stored: config.stored, legacy: "old") == defaults)
        let invalid = HostRelaySettings(stored: ["mode": "42", "urls": "bad"], legacy: nil)
        precondition(invalid.mode == .privateOnly && invalid.addresses.isEmpty)
        testHostControls()
        testAdaptivePacing()
        print("Mac path scope, relay settings, adaptive pacing and final frame delivery passed")
    }

    static func testHostControls() {
        let builtIn = HostRelaySettings(stored: nil, legacy: nil)
        var draft = builtIn
        draft.urls = "https://unused.test"
        precondition(!draft.differs(from: builtIn))
        let saved = HostRelaySettings(stored: nil, legacy: "https://one.test,https://two.test")
        draft.mode = .privateOnly
        draft.urls = "  https://one.test,  \nhttps://two.test  "
        precondition(!draft.differs(from: saved))
        draft.urls = "https://new.test"
        precondition(draft.differs(from: saved) && draft.canRestore(saved))
        precondition(!draft.canRestore(builtIn))
        draft.mode = .publicFallback
        precondition(draft.canRestore(saved) && !saved.canRestore(draft))

        let disconnect = HostDeviceAction(peerID: "A", sessionID: 14, revoke: false)
        let revoke = HostDeviceAction(peerID: "A", sessionID: 14, revoke: true)
        for action in [disconnect, revoke] {
            precondition(action.matches(connectedPeer: "A", session: 14))
            precondition(!action.matches(connectedPeer: nil, session: 0))
            precondition(!action.matches(connectedPeer: "A", session: 15))
            precondition(!action.matches(connectedPeer: "B", session: 14))
        }
        let offline = HostDeviceAction(peerID: "A", sessionID: nil, revoke: true)
        precondition(offline.matches(connectedPeer: "B", session: 23))
        precondition(!offline.matches(connectedPeer: "A", session: 15))
        precondition(!HostDeviceAction(peerID: "A", sessionID: nil, revoke: false)
            .matches(connectedPeer: nil, session: 0))

        var curtain = HostCurtainState()
        let start = curtain.request()
        precondition(!curtain.enabled)
        precondition(curtain.confirm(start, ids: [1, 2], failed: false) && curtain.enabled)
        precondition(curtain.confirm(start, ids: [3], failed: false) && curtain.ids == [3])
        let stop = curtain.request()
        precondition(!curtain.confirm(start, ids: [1], failed: false))
        precondition(curtain.confirm(stop, ids: [], failed: false) && !curtain.enabled)
        let retry = curtain.request()
        precondition(curtain.confirm(retry, ids: [1], failed: true))
        precondition(!curtain.enabled && curtain.failed)
        _ = curtain.reset()
        precondition(!curtain.confirm(retry, ids: [1], failed: false))
        precondition(!curtain.enabled && !curtain.failed)
        print("Relay draft, private rollback, peer identity and curtain state passed")
    }

    static func testAdaptivePacing() {
        precondition(!HostVideoBudget.accepts(session: 0, stream: 1, reportSession: 0, reportStream: 0))
        precondition(!HostVideoBudget.accepts(session: 7, stream: 2, reportSession: 6, reportStream: 2))
        precondition(!HostVideoBudget.accepts(session: 7, stream: 2, reportSession: 7, reportStream: 1))
        precondition(HostVideoBudget.accepts(session: 7, stream: 2, reportSession: 0, reportStream: 0))
        precondition(HostVideoBudget.accepts(session: 7, stream: 2, reportSession: 7, reportStream: 2))

        precondition(HostVideoBudget().startupKbps == 2_800)
        precondition(HostVideoBudget(pathKind: 1, rttMs: 10).startupKbps == 4_000)
        precondition(HostVideoBudget(pathKind: 2, rttMs: 10).startupKbps == 4_000)
        precondition(HostVideoBudget(pathKind: 1, rttMs: 300).startupKbps == 1_800)
        var budget = HostVideoBudget(pathKind: 3, rttMs: 60)
        precondition(budget.startupKbps == 2_800)
        precondition(budget.intervalUs(sourceFPS: 60, clientLimit: 0) == 32_000)
        budget.fpsLimit = 60
        precondition(budget.intervalUs(sourceFPS: 60, clientLimit: 0) == 0)
        precondition(budget.intervalUs(sourceFPS: 60, clientLimit: 20) == 50_000)
        budget.fpsLimit = 8
        precondition(budget.intervalUs(sourceFPS: 60, clientLimit: 20) == 125_000)
        budget.input(at: 12_000)
        let awake = budget.intervalUs(sourceFPS: 60, clientLimit: 20, now: 16_000)
        precondition(awake == 66_666)
        precondition(budget.intervalUs(sourceFPS: 60, clientLimit: 10, now: 16_000) == 100_000)
        precondition(budget.intervalUs(sourceFPS: 60, clientLimit: 20, now: 312_000) == 125_000)
        var wake = HostFramePacer<Int>()
        precondition(wake.offer(1, now: 0, interval: 125_000) == .submit)
        guard case .schedule(let reading, _) = wake.offer(2, now: 10_000, interval: 125_000),
              case .schedule(let input, 50_666) = wake.offer(3, now: 16_000, interval: awake)
        else { fatalError("A pending idle frame should not delay a verified input") }
        precondition(wake.fire(input, now: 66_666) == 3)
        precondition(wake.fire(reading, now: 125_000) == nil)

        var pacer = HostFramePacer<Int>()
        precondition(pacer.offer(1, now: 0, interval: 125_000) == .submit)
        guard case .schedule(let ticket, 105_000) = pacer.offer(2, now: 20_000, interval: 125_000)
        else { fatalError("Expected one delayed submission") }
        precondition(pacer.offer(3, now: 40_000, interval: 125_000) == .replaced)
        precondition(pacer.fire(ticket, now: 125_000) == 3)
        precondition(pacer.fire(ticket, now: 125_001) == nil)

        guard case .schedule(let old, _) = pacer.offer(4, now: 140_000, interval: 125_000)
        else { fatalError("Missing old timer") }
        pacer.reset()
        precondition(pacer.offer(5, now: 150_000, interval: 45_000) == .submit)
        guard case .schedule(let new, _) = pacer.offer(6, now: 160_000, interval: 45_000)
        else { fatalError("Missing new timer") }
        precondition(pacer.fire(old, now: 161_000) == nil)
        precondition(pacer.forceKeyframe(now: 162_000) == 6)
        precondition(pacer.fire(new, now: 195_000) == nil)
        precondition(pacer.forceKeyframe(now: 196_000) == nil)
        precondition(pacer.offer(7, now: 197_000, interval: 125_000) == .submit)

        guard case .schedule(let slow, _) = pacer.offer(8, now: 200_000, interval: 125_000)
        else { fatalError("Missing slow timer") }
        precondition(pacer.offer(9, now: 225_000, interval: 0) == .submit)
        precondition(pacer.fire(slow, now: 327_000) == nil)
    }
}
