// swiftc apps/ios/MoteIOS/Video/PlaybackPolicy.swift tests/PlaybackPolicyTests.swift -o /tmp/mote-playback && /tmp/mote-playback
import Foundation

@main
struct PlaybackPolicyTests {
    static func main() {
        var floorCheck = VideoPresentation()
        floorCheck.minimumCapture = nil
        precondition(!floorCheck.canDraw(190))
        floorCheck.minimumCapture = 200
        precondition(!floorCheck.canDraw(199) && floorCheck.canDraw(200))
        floorCheck.reset()
        precondition(floorCheck.canDraw(100))
        var gate = DecodeAdmission()
        var now: TimeInterval = 0
        func accept(_ id: UInt32, keyframe: Bool = false) -> DecodeAdmission.Ticket {
            guard case .admit(let ticket) = gate.admit(id: id, isKeyframe: keyframe, now: now) else {
                fatalError("Expected admission")
            }
            return ticket
        }
        func reject(_ id: UInt32, keyframe: Bool = false, request: Bool) {
            guard case .drop(let ask) = gate.admit(id: id, isKeyframe: keyframe, now: now) else {
                fatalError("Expected drop")
            }
            precondition(ask == request)
        }
        func finish(_ ticket: DecodeAdmission.Ticket, ok: Bool = true, request: Bool = false) {
            precondition(gate.finish(ticket, succeeded: ok, now: now) == request)
        }

        // A fresh or discontinuous stream must begin at a random access frame.
        reject(1, request: true)
        reject(2, request: false)
        now += 0.2
        reject(3, request: true)
        now += 0.2
        finish(accept(.max, keyframe: true))
        finish(accept(0))
        reject(2, request: true)
        reject(3, request: false)

        // Bound work even before dispatch, reserving room for one recovery IDR.
        let queued = [accept(4, keyframe: true), accept(5), accept(6)]
        now += 0.2
        reject(7, request: true)
        let idr = accept(8, keyframe: true)
        reject(9, keyframe: true, request: true)
        queued.forEach { finish($0) }
        finish(idr)
        reject(10, request: false)

        // A failed decode followed by an already queued IDR recovers locally.
        let broken = accept(11, keyframe: true)
        let waiting = accept(12)
        let replacement = accept(13, keyframe: true)
        now += 0.2
        finish(broken, ok: false)
        finish(waiting, ok: false)
        finish(replacement)
        finish(accept(14))
        finish(accept(15), ok: false, request: true)
        reject(16, request: false)

        // Background packets are ignored rather than counted as channel loss.
        finish(accept(17, keyframe: true), ok: false, request: true)
        let old = accept(18, keyframe: true)
        gate.reset(paused: true)
        guard case .ignore = gate.admit(id: 18, isKeyframe: true, now: now) else {
            fatalError("Paused decoder must not queue work")
        }
        gate.reset(paused: false)
        precondition(!gate.isCurrent(old))
        reject(19, request: true)
        let fresh = accept(20, keyframe: true)
        finish(old, ok: false)
        precondition(gate.isCurrent(fresh))
        finish(fresh)
        finish(accept(21))

        // One redraw may arrive before the original presentation callback.
        var display = VideoPresentation()
        display.submit()
        let first = display.version
        precondition(!display.didPresent(first, time: 0))
        display.minimumCapture = nil
        precondition(display.retryDelay(first, capture: 100) == nil)
        display.minimumCapture = 100
        precondition(display.retryDelay(first, capture: 99) == nil)
        for delay in [32, 80, 160, 320] {
            precondition(display.retryDelay(first, capture: 100) == delay)
        }
        precondition(display.retryDelay(first, capture: 100) == nil)
        precondition(display.didPresent(first, time: 1))
        precondition(!display.didPresent(first, time: 2))
        display.submit()
        let late = display.version
        precondition(display.retryDelay(first, capture: 100) == nil)
        precondition(display.retryDelay(late, capture: 101) == 32)
        display.submit()
        precondition(display.didPresent(display.version, time: 3))
        precondition(!display.didPresent(late, time: 4))
        display.submit()
        display.reset()
        precondition(display.retryDelay(display.version, capture: 101) == nil)
        precondition(!display.didPresent(display.version, time: 5))
        display.submit()
        precondition(display.didPresent(display.version, time: 6))
        // A static image can survive many switches. Each new local crop
        // has an independent retry budget. A discarded old view cannot reset it.
        for view in 1...100 as ClosedRange<UInt64> {
            precondition(display.retryDelay(display.version, capture: 400, view: view) == 32)
            precondition(display.retryDelay(display.version, capture: 400, view: view - 1) == nil)
            precondition(display.retryDelay(display.version, capture: 400, view: view) == 80)
        }
        print("Playback admission, recovery and presentation tests passed")
    }
}
