import Foundation
import CoreVideo

/// Sparse NV12 luma samples. Only differences for taps in flight are retained
/// alongside presentation times. No image conversion, texture readback or I/O.
struct LumaProbe {
    let samples: [UInt8]

    func changed(from baseline: Self) -> Bool {
        guard samples.count == baseline.samples.count, !samples.isEmpty else { return false }
        var changed = 0
        for i in samples.indices where abs(Int(samples[i]) - Int(baseline.samples[i])) >= 20 {
            changed += 1
            if changed >= 4 { return true }
        }
        return false
    }

    static func read(_ buffer: CVPixelBuffer) -> Self? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let bytes = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard width > 0, height > 0 else { return nil }
        var samples = [UInt8]()
        samples.reserveCapacity(384)
        for y in 0..<24 {
            let row = (2 * y + 1) * height / 48 * stride
            for x in 0..<16 { samples.append(bytes[row + (2 * x + 1) * width / 32]) }
        }
        return Self(samples: samples)
    }
}

/// Session-local, bounded measurements. Mac timestamps are only compared with other
/// Mac timestamps until a round trip establishes an offset to the iPhone uptime clock.
final class MediaTelemetry: @unchecked Sendable {
    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000 }

    struct Totals: Equatable {
        var received: UInt64 = 0
        var decoded: UInt64 = 0
        var displayed: UInt64 = 0
    }

    struct Report: Equatable {
        var totals = Totals()
        var decodedFPS: Float = 0
        var displayedFPS: Float = 0
        var dropped: UInt32 = 0
        var missingTotal: UInt64 = 0
        var decoderTotal: UInt64 = 0
        var renderMs: UInt32?
        var renderP95Ms: UInt32?
        var localMs: UInt32?
        var tapMs: UInt32?
        var changes = [UInt32]()
    }

    private struct Tap {
        let window: UInt32
        let id: UInt64
        let start: UInt64
        var injection: UInt64?
        var sawFrame = false
        var baseline: LumaProbe?
    }

    private struct State {
        var totals = Totals()
        var since: UInt64
        var probes: [UInt64: UInt64] = [:]
        var newestReplySentAt: UInt64?
        var clocks: [(rtt: UInt64, offset: Int64, time: UInt64)] = []
        var decoded = 0
        var displayed = 0
        var missing: UInt64 = 0
        var dropped: UInt64 = 0
        var pendingDrops: UInt64 = 0
        var previousID: UInt32?
        var arrivals: [(capture: UInt64, time: UInt64)] = []
        var stream: UInt64 = 0
        var decodedProbes: [(capture: UInt64, probe: LumaProbe)] = []
        var displayedProbe: LumaProbe?
        var changes = [UInt32]()
        var presented: [(capture: UInt64, time: UInt64, changed: [UInt64])] = []
        var local: [UInt32] = []
        var renders: [UInt32] = []
        var recent: [UInt32] = []
        var taps: [Tap] = []
        var lastTap: (start: UInt64, ms: UInt32)?

        mutating func matchTaps(_ now: UInt64) {
            // The reliable input marker can arrive after the video.
            for i in taps.indices.reversed() {
                let tap = taps[i]
                if now > tap.start + 2_000_000 {
                    taps.remove(at: i)
                } else if let injected = tap.injection,
                          let first = presented.first(where: { $0.time >= tap.start && $0.capture >= injected }) {
                    if !tap.sawFrame {
                        if tap.start >= (lastTap?.start ?? 0) {
                            lastTap = (tap.start, UInt32(clamping: (first.time - tap.start) / 1_000))
                        }
                        taps[i].sawFrame = true
                    }
                    if let changed = presented.first(where: {
                        $0.time >= tap.start && $0.capture >= injected && $0.changed.contains(tap.id)
                    }) {
                        changes.append(UInt32(clamping: (changed.time - tap.start) / 1_000))
                        taps.remove(at: i)
                    } else if tap.baseline == nil {
                        taps.remove(at: i)
                    }
                }
            }
        }
    }

    private let lock = NSLock()
    private var state = State(since: MediaTelemetry.now())
    var totals: Totals { lock.withLock { state.totals } }

    func reset(at now: UInt64 = now()) {
        lock.withLock { state = State(since: now) }
    }

    /// Keep the wire ping token compatible with wall-clock peers. Time intervals
    /// on this device always use uptime, including across manual clock changes.
    func probe(_ token: UInt64, at now: UInt64 = now()) {
        lock.withLock {
            state.probes = state.probes.filter { $0.value + 5_000_000 >= now }
            state.probes[token] = now
        }
    }

    func pong(_ token: UInt64, host: UInt64, at now: UInt64 = now()) -> UInt32? {
        lock.withLock {
            guard let sent = state.probes.removeValue(forKey: token), now >= sent,
                  now - sent <= 5_000_000, host > 0, host < UInt64(Int64.max) else { return nil }
            // Late replies must not renew connectivity after a newer one.
            // Tokens carry wall time, so compare local monotonic send times.
            if let newer = state.newestReplySentAt, sent <= newer { return nil }
            state.newestReplySentAt = sent
            let rtt = now - sent
            let offset = Int64(host) - Int64(sent + rtt / 2)
            state.clocks.removeAll { $0.time + 12_000_000 < now }
            if let best = state.clocks.min(by: { $0.rtt < $1.rtt }),
               abs(Double(best.offset) - Double(offset)) > Double(250_000 + rtt) {
                state.clocks.removeAll()
                state.recent.removeAll()
                state.renders.removeAll()
            }
            state.clocks.append((rtt, offset, now))
            if state.clocks.count > 6 { state.clocks.removeFirst() }
            return UInt32(rtt / 1_000)
        }
    }

    func received(id: UInt32, capture: UInt64, at now: UInt64 = now()) {
        lock.withLock {
            guard capture >= state.stream else { return }
            // A fresh encoder restarts frame IDs at zero. Do not count a change
            // of encoder or a backwards ID as a burst of lost packets.
            if let previous = state.previousID, id > previous, id - previous > 1 {
                let gap = UInt64(id - previous - 1)
                state.missing += gap
                state.pendingDrops += gap
            }
            state.totals.received &+= 1
            state.previousID = id
            state.arrivals.append((capture, now))
            if state.arrivals.count > 32 { state.arrivals.removeFirst() }
        }
    }

    func decoderDropped(_ count: UInt32) {
        lock.withLock {
            state.dropped += UInt64(count)
            state.pendingDrops += UInt64(count)
        }
    }

    func beginStream(_ id: UInt64) {
        lock.withLock {
            state.stream = id
            state.previousID = nil
            state.changes.removeAll()
            state.recent.removeAll()
            state.renders.removeAll()
            state.local.removeAll()
            state.arrivals.removeAll { $0.capture < id }
            state.taps.removeAll()
            state.presented.removeAll()
            state.decodedProbes.removeAll { $0.capture < id }
            state.displayedProbe = nil
            state.lastTap = nil
        }
    }

    func decoded(capture: UInt64 = 0, probe: LumaProbe? = nil) {
        lock.withLock {
            guard capture >= state.stream else { return }
            state.totals.decoded &+= 1
            state.decoded += 1
            if let probe {
                state.decodedProbes.append((capture, probe))
                if state.decodedProbes.count > 6 { state.decodedProbes.removeFirst() }
            }
        }
    }

    func tap(window: UInt32, id: UInt64, at now: UInt64 = now()) {
        lock.withLock {
            // Attribute a visual difference to at most the newest tap.
            for i in state.taps.indices { state.taps[i].baseline = nil }
            state.taps.append(Tap(window: window, id: id, start: now, baseline: state.displayedProbe))
            if state.taps.count > 8 { state.taps.removeFirst() }
        }
    }

    /// Local tap to arrival of the dispatch marker. A posted click is not a
    /// confirmation of the target's response or of the next visible change.
    @discardableResult
    func marker(window: UInt32, id: UInt64, injected: UInt64, at now: UInt64 = now()) -> UInt32? {
        lock.withLock {
            guard injected > 0, injected >= state.stream,
                  let i = state.taps.firstIndex(where: { $0.window == window && $0.id == id }),
                  state.taps[i].injection == nil else { return nil }
            let start = state.taps[i].start
            guard now >= start, now - start <= 2_000_000 else { return nil }
            state.taps[i].injection = injected
            state.matchTaps(now)
            return UInt32((now - start) / 1_000)
        }
    }

    func presented(capture: UInt64, at now: UInt64) {
        lock.withLock {
            guard capture >= state.stream, let arrival = state.arrivals.last(where: { $0.capture == capture }), now >= arrival.time else { return }
            state.totals.displayed &+= 1
            state.displayed += 1
            state.local.append(UInt32(clamping: (now - arrival.time) / 1_000))
            if state.local.count > 120 { state.local.removeFirst() }
            let probe = state.decodedProbes.last(where: { $0.capture == capture })?.probe
            state.displayedProbe = probe
            let changed = state.taps.compactMap { tap -> UInt64? in
                guard let baseline = tap.baseline, probe?.changed(from: baseline) == true else { return nil }
                return tap.id
            }
            state.presented.append((capture, now, changed))
            if state.presented.count > 128 { state.presented.removeFirst() }
            state.matchTaps(now)
            guard let best = state.clocks.filter({ $0.time + 12_000_000 >= now }).min(by: { $0.rtt < $1.rtt }) else { return }
            let delay = Double(now) + Double(best.offset) - Double(capture)
            guard (0...5_000_000).contains(delay) else { return }
            let ms = UInt32(delay / 1_000)
            state.renders.append(ms)
            if state.renders.count > 120 { state.renders.removeFirst() }
            state.recent.append(ms)
            if state.recent.count > 120 { state.recent.removeFirst() }
        }
    }

    func drain(at now: UInt64 = now()) -> Report {
        lock.withLock {
            let elapsed = Float(max(1, now > state.since ? now - state.since : 1)) / 1_000_000
            func percentile(_ samples: [UInt32], _ p: Int) -> UInt32? {
                guard !samples.isEmpty else { return nil }
                return samples.sorted()[(samples.count * p - 1) / 100]
            }
            state.matchTaps(now)
            let result = Report(totals: state.totals, decodedFPS: Float(state.decoded) / elapsed,
                                displayedFPS: Float(state.displayed) / elapsed,
                                dropped: UInt32(clamping: state.pendingDrops),
                                missingTotal: state.missing, decoderTotal: state.dropped,
                                renderMs: percentile(state.renders, 50),
                                renderP95Ms: state.recent.count >= 20 ? percentile(state.recent, 95) : nil,
                                localMs: percentile(state.local, 50), tapMs: state.lastTap?.ms, changes: state.changes)
            state.changes.removeAll(keepingCapacity: true)
            state.decoded = 0
            state.displayed = 0
            state.pendingDrops = 0
            state.renders.removeAll(keepingCapacity: true)
            state.local.removeAll(keepingCapacity: true)
            state.since = now
            return result
        }
    }
}
