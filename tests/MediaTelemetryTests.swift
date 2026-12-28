import Foundation

@main
struct MediaTelemetryTests {
    static func main() {
        let verifyPong = MediaTelemetry()
        verifyPong.reset(at: 0)
        verifyPong.probe(90, at: 100_000)
        verifyPong.probe(80, at: 200_000) // wall-clock token went backwards
        precondition(verifyPong.pong(80, host: 50, at: 210_000) == 10)
        precondition(verifyPong.pong(90, host: 40, at: 220_000) == nil)
        verifyPong.probe(100, at: 300_000)
        verifyPong.reset(at: 310_000)
        precondition(verifyPong.pong(100, host: 100, at: 320_000) == nil)
        verifyPong.probe(101, at: 400_000)
        precondition(verifyPong.pong(101, host: 100, at: 5_400_001) == nil)
        let stream = MediaTelemetry()
        stream.reset(at: 1_000_000)
        // A Mac clock with a very different epoch and a 20 ms probe.
        let offset: UInt64 = 1_800_000_000_000_000
        stream.probe(19, at: 1_000_000)
        precondition(stream.pong(19, host: offset + 1_010_000, at: 1_020_000) == 20)
        precondition(stream.pong(19, host: 1, at: 1_021_000) == nil)
        stream.probe(20, at: 1_020_000)
        precondition(stream.pong(20, host: offset + 1_040_000, at: 1_080_000) == 60)
        stream.tap(window: 21, id: 7, at: 1_090_000)
        for id: UInt32 in [10, 13] {
            let cap = id == 10 ? 1_100_000 : 1_120_000
            stream.received(id: id, capture: offset + UInt64(cap), at: UInt64(cap + 20_000))
            stream.decoded()
            stream.presented(capture: offset + UInt64(cap), at: UInt64(cap + 40_000))
        }
        stream.decoderDropped(1)
        // A late marker must not claim the frame captured before the input.
        precondition(stream.marker(window: 22, id: 7, injected: offset + 1_091_000, at: 1_170_000) == nil)
        precondition(stream.marker(window: 21, id: 7, injected: offset + 1_110_000, at: 1_180_000) == 90)
        precondition(stream.marker(window: 21, id: 7, injected: offset + 1_110_000, at: 1_181_000) == nil)
        let first = stream.drain(at: 1_500_000)
        precondition(first.totals == .init(received: 2, decoded: 2, displayed: 2))
        precondition(first.decodedFPS == 4 && first.displayedFPS == 4)
        precondition(first.renderMs == 40 && first.localMs == 20 && first.tapMs == 70)
        precondition(first.missingTotal == 2 && first.decoderTotal == 1 && first.dropped == 3)
        // A new encoder starts at zero. Don't report the last interval again.
        stream.received(id: 0, capture: offset + 1_600_000, at: 1_620_000)
        let idle = stream.drain(at: 1_750_000)
        precondition(idle.dropped == 0 && idle.missingTotal == 2 && idle.renderMs == nil)
        precondition(idle.displayedFPS == 0 && idle.decodedFPS == 0)
        stream.reset(at: 2_000_000)
        stream.tap(window: 21, id: 8, at: 2_010_000)
        stream.marker(window: 21, id: 8, injected: offset + 2_020_000, at: 2_035_000)
        stream.received(id: 0, capture: offset + 2_030_000, at: 2_040_000)
        stream.presented(capture: offset + 2_030_000, at: 2_050_000)
        let uncalibrated = stream.drain(at: 2_250_000)
        precondition(uncalibrated.renderMs == nil && uncalibrated.tapMs == 40)
        precondition(uncalibrated.missingTotal == 0 && uncalibrated.decoderTotal == 0)
        stream.probe(21, at: 2_300_000)
        _ = stream.pong(21, host: offset + 2_310_000, at: 2_320_000)
        for n in 1...20 {
            let time = 2_320_000 + UInt64(n) * 25_000
            stream.received(id: UInt32(n), capture: offset + time, at: time)
            stream.presented(capture: offset + time, at: time + UInt64(n) * 1_000)
        }
        let summary = stream.drain(at: 3_000_000)
        precondition(summary.renderMs == 10 && summary.renderP95Ms == 19)
        stream.received(id: 21, capture: offset + 25_000_000, at: 25_040_000)
        stream.presented(capture: offset + 25_000_000, at: 25_060_000)
        precondition(stream.drain(at: 26_000_000).renderMs == nil)
        stream.reset(at: 100)
        stream.beginStream(7)
        let blank = LumaProbe(samples: [0, 0, 0, 0, 0])
        let blink = LumaProbe(samples: [55, 0, 0, 0, 0])
        let text = LumaProbe(samples: [0, 55, 55, 55, 55])
        func present(_ cap: UInt64, _ t: UInt64, _ probe: LumaProbe) {
            stream.received(id: UInt32(cap), capture: cap, at: t - 10)
            stream.decoded(capture: cap, probe: probe)
            stream.presented(capture: cap, at: t)
        }
        present(8, 1_000, blank)
        stream.tap(window: 21, id: 9, at: 2_000)
        precondition(stream.marker(window: 21, id: 9, injected: 5, at: 3_000) == nil)
        present(9, 4_000, text)  // acquired before injection
        present(10, 7_000, blink)
        present(11, 18_000, text)
        precondition(stream.marker(window: 21, id: 9, injected: 10, at: 20_000) == 18)
        let changed = stream.drain(at: 25_000)
        precondition(changed.tapMs == 5 && changed.changes == [16])
        precondition(stream.drain(at: 30_000).changes.isEmpty)
        stream.tap(window: 21, id: 10, at: 40_000)
        stream.beginStream(15)
        present(16, 50_000, blank)
        precondition(stream.marker(window: 21, id: 10, injected: 16, at: 60_000) == nil)
        stream.tap(window: 21, id: 11, at: 65_000)
        precondition(stream.marker(window: 21, id: 11, injected: 17, at: 2_065_001) == nil)
        let stale = stream.drain(at: 70_000)
        precondition(stale.tapMs == nil && stale.changes.isEmpty)
        print("Media feedback, clock calibration, presentation and tap timing tests passed")
    }
}
