import Foundation

@main
enum InteractionTimingsTests {
    static func main() {
        let oldOverride = RelaySettings(saved: nil, legacy: " https://one.example\n")
        precondition(oldOverride.mode == .privateOnly && oldOverride.candidates == "https://one.example")
        precondition(RelaySettings(saved: nil, legacy: nil).mode == .automatic)
        precondition(RelaySettings(saved: "bad", legacy: nil).mode == .privateOnly)
        precondition(RelaySettings(saved: ["mode": "24"], legacy: nil).mode == .privateOnly)
        let listed = RelaySettings(saved: ["mode": "1", "urls": "https://one.example\nhttps://two.example"], legacy: nil)
        precondition(listed.mode == .fallback && listed.candidates.split(separator: "\n").count == 2)

        precondition(!RouteRecovery.changed(old: 0, new: 1, previous: 0, revision: 1))
        precondition(!RouteRecovery.changed(old: 1, new: 1, previous: 2, revision: 2))
        precondition(RouteRecovery.changed(old: 1, new: 1, previous: 2, revision: 4))
        precondition(RouteRecovery.changed(old: 1, new: 3, previous: 0, revision: 0))
        precondition(RouteRecovery.changed(old: 3, new: 0, previous: 4, revision: 0))
        precondition(!RouteContinuity.needsMigration(from: nil, to: .cellular))
        precondition(!RouteContinuity.needsMigration(from: .cellular, to: .cellular))
        precondition(!RouteContinuity.needsMigration(from: .wifi, to: .wifi))
        precondition(RouteContinuity.needsMigration(from: .cellular, to: .wifi))
        precondition(RouteContinuity.needsMigration(from: .wifi, to: .cellular))
        precondition(RouteContinuity.needsMigration(from: .cellular, to: .unavailable))
        precondition(RouteContinuity.needsMigration(from: .unavailable, to: .cellular))

        // Same-session relay reselections during a cellular gesture and a
        // relay-to-IP upgrade must not enter the input suspension path.
        var continuity = RouteContinuity()
        for i in UInt64(1)...100 {
            let now = i * 1_500_000
            let newKind: UInt8 = i == 100 ? 2 : 3
            precondition(continuity.observe(old: 3, new: newKind, previous: i, revision: i + 1,
                                           controlMS: 48, recovering: false, at: now) == .probe)
            continuity.sent(i)
            continuity.acknowledged(i)
            precondition(!continuity.timedOut(at: now + 1_100_000))
        }
        precondition(continuity.observe(old: 2, new: 2, previous: 1, revision: 1,
                                       controlMS: 20, recovering: false, at: 0) == .keep)
        // The reply to a ping from before the change cannot mask a failure.
        continuity.sent(200)
        precondition(continuity.observe(old: 2, new: 3, previous: 1, revision: 2,
                                       controlMS: 20, recovering: false, at: 0) == .probe)
        continuity.sent(201)
        continuity.acknowledged(200)
        precondition(continuity.observe(old: 3, new: 3, previous: 2, revision: 3,
                                       controlMS: 20, recovering: false, at: 900_000) == .keep)
        precondition(!continuity.timedOut(at: 999_999) && continuity.timedOut(at: 1_000_000))
        continuity = RouteContinuity()
        precondition(continuity.observe(old: 3, new: 0, previous: 1, revision: 1,
                                       controlMS: 32, recovering: false, at: 0) == .suspend)
        precondition(continuity.observe(old: 3, new: 2, previous: 1, revision: 2,
                                       controlMS: nil, recovering: false, at: 0) == .suspend)
        precondition(continuity.observe(old: 3, new: 2, previous: 1, revision: 2,
                                       controlMS: 20, recovering: true, at: 0) == .suspend)
        precondition(continuity.observe(old: 3, new: 2, previous: 1, revision: 2,
                                       controlMS: 800, recovering: false, at: 0) == .probe)
        precondition(!continuity.timedOut(at: 1_999_999) && continuity.timedOut(at: 2_000_000))
        var migration = RouteRecovery()
        migration.begin(at: 0)
        migration.confirm(hostTime: 99, selected: false)
        precondition(migration.poll(at: 250_000, canvas: true, selected: true, fresh: 100) == .idle)
        migration.confirm(hostTime: 101, selected: true)
        precondition(migration.poll(at: 400_000, canvas: true, selected: true, fresh: 100) == .idle)
        precondition(migration.poll(at: 1_000_000, canvas: true, selected: true) == .requestFrame)
        precondition(migration.poll(at: 1_500_000, canvas: true, selected: true) == .idle)
        migration.confirm(hostTime: 105, selected: true)
        precondition(migration.poll(at: 1_700_000, canvas: true, selected: true, fresh: 103) == .resume)
        precondition(!migration.pending)
        migration.begin(at: 2_000_000)
        migration.confirm(hostTime: 200, selected: true)
        precondition(migration.poll(at: 6_000_000, canvas: true, selected: true) == .reopen)
        precondition(migration.poll(at: 6_500_000, canvas: true, selected: true) == .idle)
        migration.begin(at: 7_000_000)
        migration.confirm(hostTime: 250, selected: true)
        migration.begin(at: 9_000_000)
        precondition(migration.poll(at: 9_500_000, canvas: true, selected: true, fresh: 300) == .idle)
        migration.begin(at: 13_500_000)
        precondition(migration.poll(at: 14_000_000, canvas: true, selected: false) == .reconnect)
        migration.begin(at: 15_000_000)
        migration.confirm(hostTime: 500, selected: true)
        precondition(migration.poll(at: 15_100_000, canvas: false, selected: true) == .resume)

        // Home relay changes do not count as usable media or as a failed
        // control session. Only the old stream closing can trigger a redial.
        var relay = RouteRecovery()
        let eof = "control stream closed"
        precondition(relay.shouldRedialImmediately(reason: "relay failover"))
        precondition(!relay.shouldRedialImmediately(reason: "relay failover delayed"))
        relay.begin(at: 0)
        precondition(!relay.shouldRedialImmediately(reason: eof))
        relay.begin(at: 20_000, relayInterruption: true)
        relay.begin(at: 40_000)
        precondition(relay.shouldRedialImmediately(reason: eof))
        precondition(!relay.shouldRedialImmediately(reason: "unrelated disconnect"))
        relay.confirm(hostTime: 100, selected: false)
        precondition(relay.poll(at: 100_000, canvas: true, selected: true, fresh: 200) == .idle)
        precondition(relay.shouldRedialImmediately(reason: eof))
        relay.confirm(hostTime: 300, selected: true)
        precondition(!relay.shouldRedialImmediately(reason: eof))
        precondition(relay.poll(at: 110_000, canvas: true, selected: true, fresh: 299) == .idle)
        precondition(relay.poll(at: 120_000, canvas: true, selected: true, fresh: 301) == .resume)
        precondition(!relay.pending && !relay.shouldRedialImmediately(reason: eof))

        // Either old queue can be the one still in the FFI. A marker on the
        // other queue alone cannot authorize reusing the client.
        for controlFirst in [false, true] {
            let control = DispatchQueue(label: "test.control")
            let semantic = DispatchQueue(label: "test.semantic")
            control.suspend()
            semantic.suspend()
            let writes = pendingClientWrites(control: control, semantic: semantic)
            let first = controlFirst ? control : semantic
            first.resume()
            first.sync {}
            precondition(writes.wait(timeout: .now()) == .timedOut)
            (controlFirst ? semantic : control).resume()
            precondition(writes.wait(timeout: .now() + 1) == .success)
        }

        var readings = NetworkReadings()
        readings.remote(.init(3, 58), at: 0)
        readings.local(.init(1, 15), at: 30_000)
        readings.acknowledged(98, at: 70_000)
        readings.remote(.init(1, 52), at: 100_000)
        precondition(readings.phone.kind == 1 && readings.phone.rtt == 15)
        precondition(readings.host.kind == 1 && readings.host.rtt == 52 && readings.control == 98)
        readings.local(.init(0, 10), at: 120_000)
        precondition(readings.phone.rtt == nil && readings.phone.kind == 0)
        readings.local(.init(255, 100), at: 150_000)
        precondition(readings.phone == .init() && readings.control == 98)
        readings.expire(at: 5_070_000)
        precondition(readings.control == nil && readings.host.rtt == 52)
        readings.expire(at: 6_000_000)
        precondition(readings.host == .init())
        readings = NetworkReadings()
        precondition(readings.control == nil && readings.phone.kind == 0 && readings.host.kind == 0)

        var stages = VideoStageProgress()
        func update(_ counters: [UInt64], _ time: UInt64) {
            stages.update(captured: counters[0], encoded: counters[1], written: counters[2],
                          received: counters[3], decoded: counters[4], displayed: counters[5], at: time)
        }
        let staticFrame: [UInt64] = [8, 7, 1_000, 3, 2, 1]
        update(staticFrame, 0)
        update(staticFrame, 10_000_000)
        precondition(stages.waiting(at: 10_000_000) == nil)
        for stage in VideoStageProgress.Stage.allCases.dropFirst() {
            stages = VideoStageProgress()
            update(staticFrame, 0)
            var next = staticFrame
            for i in 0..<stage.rawValue { next[i] += 5 }
            update(next, 600_000)
            precondition(stages.waiting(at: 600_000) == nil)
            for i in 0..<stage.rawValue { next[i] += 5 }
            update(next, 1_200_000)
            precondition(stages.waiting(at: 1_200_000) == stage)
            precondition(stages.waiting(at: 4_200_000) == nil)
            update(staticFrame, 5_000_000)
            precondition(stages.waiting(at: 5_000_000) == nil)
        }
        var frozen = VideoProgressWatch(stream: 100)
        frozen.presented(120, at: 1)
        precondition(!frozen.sourceStopped(stream: 101, lastEncoded: 120, at: 2))
        precondition(!frozen.sourceStopped(stream: 100, lastEncoded: 119, at: 2))
        precondition(frozen.sourceStopped(stream: 100, lastEncoded: 120, at: 3))
        frozen.presented(120, at: 4)
        frozen.report(stream: 100, encoded: 120, at: 5)
        precondition(frozen.stalled)
        frozen.presented(125, at: 6)
        precondition(!frozen.stalled)
        precondition(!frozen.sourceStopped(stream: 100, lastEncoded: 120, at: 7))
        // A selected route and an old texture don't prove the Mac has
        // restarted capture. Neither check can release the other one's lock.
        var routeDuringFreeze = RouteRecovery()
        routeDuringFreeze.begin(at: 1_000_000)
        routeDuringFreeze.confirm(hostTime: 125, selected: true)
        precondition(frozen.sourceStopped(stream: 100, lastEncoded: 125, at: 1_020_000))
        frozen.migrated(at: 1_040_000)
        precondition(routeDuringFreeze.poll(at: 1_100_000, canvas: true, selected: true) == .idle)
        precondition(frozen.stalled && routeDuringFreeze.pending)
        precondition(routeDuringFreeze.poll(at: 2_100_000, canvas: true, selected: true) == .requestFrame)
        precondition(routeDuringFreeze.poll(at: 2_150_000, canvas: true, selected: true, fresh: 125) == .resume)
        frozen.presented(125, at: 2_150_000)
        precondition(frozen.stalled && !routeDuringFreeze.pending)
        frozen.presented(126, at: 2_250_000)
        precondition(!frozen.stalled)

        var progress = VideoProgressWatch(stream: 10)
        var lagWatch = VideoProgressWatch(stream: 200)
        lagWatch.report(stream: 200, encoded: 700_000, at: 500)
        precondition(lagWatch.lagMs(at: 2_000) == 0)
        lagWatch.presented(300_000, at: 3_000)
        precondition(lagWatch.lagMs(at: 5_000) == 400)
        lagWatch.report(stream: 199, encoded: 1_000_000, at: 6_000)
        precondition(lagWatch.lagMs(at: 7_000) == 400)
        precondition(lagWatch.lagMs(at: 3_000_500) == 0)
        lagWatch.report(stream: 200, encoded: 700_000, at: 3_010_000)
        precondition(lagWatch.lagMs(at: 3_011_000) == 400)
        lagWatch.migrated(at: 3_020_000)
        precondition(lagWatch.lagMs(at: 3_021_000) == 0)
        lagWatch.report(stream: 200, encoded: 710_000, at: 3_022_000)
        lagWatch.presented(720_000, at: 3_023_000)
        precondition(lagWatch.lagMs(at: 3_024_000) == 0)

        var activity = VideoActivity()
        func hint(_ now: UInt64, fps: Float = 0, stage: VideoStageProgress.Stage? = nil,
                  lag: UInt32 = 0, enabled: Bool = true, expensive: Bool = false,
                  constrained: Bool = false) -> VideoActivity.Hints {
            activity.feedback(at: now, enabled: enabled, displayedFPS: fps, stage: stage,
                              lag: lag, expensive: expensive, constrained: constrained)
        }
        precondition(hint(0).activity == .dynamic)
        precondition(hint(1_250_000, fps: 4).activity == .reading)
        precondition(hint(1_500_000, fps: 30).activity == .dynamic)
        activity.scroll(ended: false, at: 1_600_000)
        precondition(hint(1_750_000, fps: 60, expensive: true) ==
                     .init(activity: .scrolling, networkCost: 1))
        activity.scroll(ended: true, at: 1_800_000)
        precondition(hint(2_000_000, fps: 10).activity == .settling)
        activity.input(at: 2_100_000)
        precondition(hint(2_200_000, stage: .receive, lag: 470, expensive: true, constrained: true)
                     == .init(activity: .input, bottleneck: 1, networkCost: 2, videoLagMs: 470))
        precondition(hint(2_750_000, stage: .decode).bottleneck == 2)
        precondition(hint(3_000_000, stage: .encode).bottleneck == 3)
        precondition(hint(3_500_000, stage: .write, lag: 20, enabled: false, constrained: true) == .init())
        activity.scroll(ended: false, at: 3_600_000)
        precondition(hint(4_250_000).activity == .dynamic)
        precondition(hint(5_750_000, lag: 1_200).activity == .dynamic)
        precondition(hint(6_000_000).activity == .dynamic)
        precondition(hint(7_500_000).activity == .reading)
        progress.presented(11, at: 0)
        for stream: UInt64 in [0, 9, 12] { progress.report(stream: stream, encoded: 999, at: 0) }
        progress.report(stream: 10, encoded: 11, at: 0)
        precondition(progress.poll(at: 120_000_000, rttMS: 1) == .idle)
        progress.report(stream: 10, encoded: 23, at: 120_000_000)
        progress.presented(11, at: 121_000_000)
        precondition(progress.poll(at: 121_500_000, rttMS: 600) == .idle)
        precondition(progress.poll(at: 121_750_000, rttMS: 600) == .requestFrame)
        progress.migrated(at: 121_850_000)
        precondition(progress.stalled)
        progress.presented(22, at: 122_000_000)
        precondition(progress.stalled && progress.poll(at: 123_000_000, rttMS: 600) == .idle)
        progress.presented(23, at: 123_500_000)
        precondition(!progress.stalled && progress.poll(at: 140_000_000, rttMS: 600) == .idle)
        progress.report(stream: 10, encoded: 2_000_023, at: 140_000_000)
        progress.presented(1_000_023, at: 141_000_000)
        precondition(progress.poll(at: 141_250_000, rttMS: 20) == .requestFrame)
        precondition(progress.poll(at: 146_250_000, rttMS: 20) == .reconnect)
        progress = VideoProgressWatch(stream: 3_000_000)
        progress.report(stream: 10, encoded: 3_000_100, at: 146_500_000)
        precondition(!progress.stalled && progress.latest == 0)

        // Foreground watch runs on the 250 ms media tick. Values below use
        // synthetic uptime only, no timer, network, app or real operations.
        var watch = ConnectionWatch()
        func sample(_ ms: UInt64, canvas: Bool = true, route: UInt8 = 1,
                    rtt: UInt32 = 20) -> ConnectionWatch.Decision {
            watch.poll(at: ms * 1_000, canvas: canvas, route: route, rttMS: rtt)
        }
        precondition(sample(0) == .idle)
        watch.begin(at: 0)
        watch.acknowledged(at: 20_000)
        var pings = 0
        for t: UInt64 in stride(from: 250, through: 120_000, by: 250) {
            // A static window produces no video or control traffic except pongs.
            let response = sample(t)
            if response == .ping {
                watch.acknowledged(at: (t + 20) * 1_000)
                pings += 1
            } else { precondition(response == .idle) }
        }
        precondition(pings == 60)

        func silence(canvas: Bool = true, route: UInt8 = 1, rtt: UInt32 = 20,
                     receiving: Bool = false, timeout: UInt64) -> [UInt64] {
            watch.begin(at: 0)
            var sent = [UInt64]()
            for ms: UInt64 in stride(from: 250, through: timeout, by: 250) {
                if receiving && ms % 2_000 == 0 { watch.heardHost(at: ms * 1_000) }
                let decision = sample(ms, canvas: canvas, route: route, rtt: rtt)
                if ms < timeout {
                    if decision == .ping { sent.append(ms) }
                    else { precondition(decision == .idle) }
                } else { precondition(decision == .timeout(quietMS: UInt32(ms))) }
            }
            precondition(sample(timeout + 250) == .idle)
            return sent
        }
        precondition(silence(timeout: 4_500) == [2_000, 2_500, 3_250])
        precondition(silence(route: 2, timeout: 4_500).count == 3)
        precondition(silence(rtt: 0, timeout: 6_500).count == 4)
        for path: UInt8 in [0, 3] {
            precondition(silence(route: path, timeout: 6_500).count == 4)
        }
        precondition(silence(rtt: 360, timeout: 6_500).count == 4)
        precondition(silence(canvas: false, timeout: 10_000) == [2_000, 4_000, 6_000, 8_000])
        precondition(silence(receiving: true, timeout: 10_000).count == 6)

        watch.begin(at: 0)
        for t: UInt64 in stride(from: 250, through: 4_250, by: 250) { _ = sample(t) }
        watch.acknowledged(at: 4_300_000)
        precondition(sample(4_500) == .idle)
        // Entering background disarms all old deadlines and pongs.
        watch = ConnectionWatch()
        watch.acknowledged(at: 4_700_000)
        precondition(sample(420_000) == .idle)
        watch.begin(at: 420_000_000)
        precondition(sample(420_250) == .idle)
        // A delayed poll gives queued replies time to run before disconnecting.
        precondition(sample(432_000) == .ping && sample(432_500) == .idle)
        watch.acknowledged(at: 432_550_000)
        precondition(sample(432_750) == .idle)
        // Don't kill a newly migrated connection, or be kept alive by route changes.
        watch.begin(at: 0)
        for t: UInt64 in stride(from: 250, through: 9_750, by: 250) {
            if t == 2_000 || t == 8_250 || t == 9_750 { watch.begin(at: t * 1_000, migrating: true) }
            precondition(sample(t) != .timeout(quietMS: UInt32(t)))
        }
        precondition(sample(10_000) == .timeout(quietMS: 10_000))

        var reconnect = InteractionTimings()
        reconnect.add(.probeWait, route: 1, ms: 4_500)
        reconnect.start(.reconnect, at: 4_500_000)
        reconnect.start(.redial, at: 4_550_000)
        reconnect.start(.redial, at: 4_650_000)
        reconnect.finish(.redial, route: 1, at: 5_000_000)
        precondition(reconnect.waiting)
        reconnect.finish(route: 1, at: 5_900_000)
        precondition(reconnect.rows.first(where: { $0.kind == .redial })?.median == 450)
        precondition(reconnect.rows.first(where: { $0.kind == .reconnect })?.median == 1_400)
        precondition(reconnect.rows.first(where: { $0.kind == .probeWait })?.median == 4_500)
        precondition(!reconnect.waiting)
        var history = InteractionTimings()
        history.start(.open, at: 1_000)
        history.start(.open, at: 101_000)
        history.finish(route: 1, at: 102_000)
        precondition(history.rows[0].median == 1 && history.rows[0].p95 == nil)
        history.start(.pane, at: 102_000)
        history.start(.pane, at: 103_000)
        history.finish(route: 1, at: 102_001)
        precondition(history.waiting)
        history.finish(route: 1, at: 105_000, failed: true)
        precondition(history.rows[1].failures == 1 && history.rows[1].count == 0)
        history.start(.network, at: 200_000)
        history.start(.network, at: 210_000)
        history.start(.reconnect, at: 212_000)
        history.finish(route: 2, at: 230_000)
        precondition(history.rows[2].median == 18 && history.rows[3].median == 30)
        for n in 1...125 { history.add(.visibleChange, route: 3, ms: UInt32(n)) }
        let stats = history.rows.last!
        precondition(stats.count == 120 && stats.median == 65 && stats.p95 == 119)
        history.start(.foreground, at: 250_000)
        history.cancel()
        precondition(!history.waiting)
        var recovery = FrameRecovery()
        func check(_ time: UInt64, drops: UInt32 = 0) -> Bool {
            recovery.needsRecovery(at: time, drops: drops, forced: false)
        }
        precondition(!check(5_000_000))
        recovery.input(at: 5_000_010)
        recovery.input(at: 5_700_010)
        precondition(!check(5_800_000) && check(5_800_010))
        precondition(!check(7_900_000))
        precondition(recovery.presented(at: 8_000_010) == 3000)
        precondition(recovery.presented(at: 8_000_020) == nil)
        recovery.scroll(ended: false, at: 9_000_000)
        precondition(!check(9_100_000, drops: 2))
        recovery.scroll(ended: true, at: 9_120_000)
        precondition(recovery.presented(at: 9_140_000) == nil)
        precondition(!check(9_150_000) && check(9_320_000) && !check(9_500_000))
        recovery.input(at: 10_000_000)
        precondition(!check(10_900_000))
        precondition(recovery.timeout(at: 14_000_000) == 4000)
        precondition(!check(15_000_000))
        recovery.scroll(ended: false, at: 15_500_000)
        precondition(!check(15_550_000, drops: 1))
        recovery.scroll(ended: true, at: 15_600_000)
        precondition(recovery.presented(at: 15_700_000) == nil)
        precondition(!recovery.needsRecovery(at: 15_850_000, drops: 0, forced: false, allowSharpen: false))
        precondition(!check(16_000_000))
        precondition(recovery.needsRecovery(at: 16_010_000, drops: 0, forced: true, allowSharpen: false))
        print("Bounded transition, route, visual change and recovery tests passed")
    }
}
