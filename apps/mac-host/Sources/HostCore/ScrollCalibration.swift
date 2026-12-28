import CoreGraphics
import CoreVideo
import Foundation

/// A sparse, short-lived sample from the Y plane. Coordinates are in the captured
/// content rectangle, excluding the window's top bar.
struct ScrollSample {
    static let columns = 192
    static let rows = 256
    let luma: [UInt8]

    init?(_ buffer: CVPixelBuffer, excludingTop fraction: CGFloat = 0, columns: Range<CGFloat> = 0..<1) {
        guard (0..<1).contains(fraction), columns.lowerBound >= 0, columns.upperBound <= 1,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        // Sample fully covered pixels only. Do not let an animated neighbour
        // contribute motion to a column inside the full-window video.
        let left = Int((columns.lowerBound * CGFloat(width)).rounded(.up))
        let w = Int((columns.upperBound * CGFloat(width)).rounded(.down)) - left
        // Pixel scale may be capped and rounded by the encoder. Exclude
        // even the partially covered row at a fractional title-bar edge.
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let skip = Int((fraction * CGFloat(height)).rounded(.up))
        let h = height - skip
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard w >= Self.columns, h >= Self.rows, stride >= width,
              let ptr = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        var values = [UInt8](repeating: 0, count: Self.columns * Self.rows)
        let offsets = (0..<Self.columns).map { left + (2 * $0 + 1) * w / (2 * Self.columns) }
        for y in 0..<Self.rows {
            let first = (skip + (4 * y + 1) * h / (4 * Self.rows)) * stride
            let last = (skip + (4 * y + 3) * h / (4 * Self.rows)) * stride
            for x in 0..<Self.columns {
                let offset = offsets[x]
                values[y * Self.columns + x] = UInt8((Int(ptr[first + offset]) + Int(ptr[last + offset])) / 2)
            }
        }
        luma = values
    }

    /// Find a moving column next to one or two stationary, populated regions.
    /// The sign is that of a pixel-based wheel event (positive moves content down).
    func cuts(since old: Self, anchor: CGPoint, direction: Int, width: CGFloat) -> [CGFloat] {
        let w = Self.columns, h = Self.rows
        guard direction == 1 || direction == -1 else { return [] }
        var changes = [Int](repeating: 0, count: w)
        var texture = changes
        var bands = [Int](repeating: 0, count: 8)
        var moving = [Int]()
        let maxShift = 44
        for y in 1..<h {
            for x in 0..<w {
                let i = y * w + x
                if abs(Int(luma[i]) - Int(luma[i - w])) > 20 { texture[x] += 1 }
                if abs(Int(luma[i]) - Int(old.luma[i])) > 24 {
                    changes[x] += 1
                    bands[y * 8 / h] += 1
                    if y >= maxShift && y < h - maxShift && y.isMultiple(of: 2) && x.isMultiple(of: 2) {
                        moving.append(i)
                    }
                }
            }
        }

        let active = changes.indices.filter { changes[$0] >= 8 }
        guard active.count >= 22, let left = active.first, let right = active.last,
              right - left >= 30, moving.count >= 100,
              CGFloat(left - 4) <= anchor.x * CGFloat(w), anchor.x * CGFloat(w) <= CGFloat(right + 4),
              bands.filter({ $0 >= 48 }).count >= 5,
              let first = bands.firstIndex(where: { $0 >= 48 }),
              let last = bands.lastIndex(where: { $0 >= 48 }),
              (CGFloat(first)...CGFloat(last + 1)).contains(anchor.y * 8) else { return [] }

        // Place the cut in the gutter between stationary ink and motion. Empty
        // margins around a centered article do not constitute another pane.
        func boundary(edge: Int, outward: Int) -> CGFloat? {
            let side = stride(from: edge + outward, to: outward < 0 ? -1 : w, by: outward)
            let ink = side.filter { texture[$0] >= 8 && changes[$0] < 4 }
            guard ink.count >= 10, let nearest = ink.first, abs(edge - nearest) >= 3 else { return nil }
            // A short list label may leave a very wide gap before the next
            // pane. Keep up to 20pt of padding next to the moving content.
            let halfGap = CGFloat(abs(edge - nearest)) / CGFloat(2 * w)
            let x = (CGFloat(edge) + 0.5) / CGFloat(w) + CGFloat(outward) * min(halfGap, 20 / width)
            guard min(x, 1 - x) * width >= 130, min(x, 1 - x) >= 0.13 else { return nil }
            return x
        }
        let candidate = [boundary(edge: left, outward: -1), boundary(edge: right, outward: 1)].compactMap { $0 }
        guard !candidate.isEmpty, candidate.count < 2 || (candidate[1] - candidate[0]) * width >= 200 else { return [] }
        return translated(since: old, moving: moving, direction: direction, maxShift: maxShift) ? candidate : []
    }

    /// Find one moving block touching the top or bottom of the captured parent.
    /// A populated stationary sibling must lie on the opposite side of a gutter.
    func rowCut(since old: Self, anchor: CGPoint, direction: Int, height: CGFloat) -> CGFloat? {
        let w = Self.columns, h = Self.rows
        guard direction == 1 || direction == -1, height >= 300 else { return nil }
        var changes = [Int](repeating: 0, count: h)
        var texture = changes
        var tracks = [Int](repeating: 0, count: w)
        for y in 0..<h {
            for x in 1..<w {
                let i = y * w + x
                if abs(Int(luma[i]) - Int(luma[i - 1])) > 20 { texture[y] += 1 }
                if abs(Int(luma[i]) - Int(old.luma[i])) > 24 {
                    changes[y] += 1
                    tracks[x] += 1
                }
            }
        }
        let active = changes.indices.filter { changes[$0] >= 9 }
        let columns = tracks.indices.filter { tracks[$0] >= 4 }
        guard let first = active.first, let last = active.last, last - first >= 32,
              active.count >= 14, active.count * 5 >= last - first,
              zip(active, active.dropFirst()).allSatisfy({ $1 - $0 <= 24 }),
              (CGFloat(first - 4)...CGFloat(last + 4)).contains(anchor.y * CGFloat(h)),
              columns.count >= 40, let left = columns.first, let right = columns.last,
              right - left >= 54,
              (CGFloat(left - 4)...CGFloat(right + 4)).contains(anchor.x * CGFloat(w)) else { return nil }
        let topMoves = first <= 26
        guard topMoves != (last >= h - 27) else { return nil } // Whole page or interior animation.
        // Don't extend a console across a missed stationary sidebar. Empty
        // margins on either side of short text remain valid.
        for side in [0..<left, (right + 1)..<w] where side.count >= 24 {
            var occupied = 0
            for y in first...last {
                var edges = 0
                for x in side.dropFirst() {
                    let i = y * w + x
                    if abs(Int(luma[i]) - Int(luma[i - 1])) > 20 { edges += 1 }
                }
                if edges >= 5 { occupied += 1 }
                if occupied >= 8 { return nil }
            }
        }
        let edge = topMoves ? last : first
        let outward = topMoves ? 1 : -1
        let side = stride(from: edge + outward, to: topMoves ? h : -1, by: outward)
        let ink = side.filter { texture[$0] >= 6 && changes[$0] < 4 }
        guard ink.count >= 9, let nearest = ink.first, let farthest = ink.last,
              CGFloat(abs(farthest - nearest)) * height >= CGFloat(54 * h),
              abs(edge - nearest) >= 3, abs(edge - nearest) <= 24 else { return nil }
        let cut = CGFloat(edge + nearest + 1) / CGFloat(2 * h)
        guard cut * height >= 180, (1 - cut) * height >= 120 else { return nil }

        // Keep the comparison inside the moving block, even for a short console.
        let maxShift = min(44, (last - first) / 4)
        var moving = [Int]()
        for y in active where y >= first + maxShift && y <= last - maxShift {
            for x in stride(from: left, through: right, by: 2) {
                let i = y * w + x
                if abs(Int(luma[i]) - Int(old.luma[i])) > 24 { moving.append(i) }
            }
        }
        guard moving.count >= 100,
              translated(since: old, moving: moving, direction: direction, maxShift: maxShift,
                         checkReverse: true) else { return nil }
        return cut
    }

    private func translated(since old: Self, moving: [Int], direction: Int, maxShift: Int,
                            checkReverse: Bool = false) -> Bool {
        // An animation can repaint a large rectangle. Require the same signed
        // translation to explain changed pixels across it, within 17% of height.
        let baseline = moving.reduce(0) { $0 + min(96, abs(Int(luma[$1]) - Int(old.luma[$1]))) }
        func bestCost(sign: Int, limit: Int) -> Int? {
            var best = limit + 1
            for shift in 1...maxShift {
                let dy = sign * shift * Self.columns
                var cost = 0
                for i in moving {
                    cost += min(96, abs(Int(luma[i]) - Int(old.luma[i - dy])))
                    if cost >= best { break }
                }
                best = min(best, cost)
                if best == 0 || (!checkReverse && best <= limit) { break }
            }
            return best <= limit ? best : nil
        }
        guard let forward = bestCost(sign: direction, limit: baseline * 38 / 100) else { return false }
        // Repeated rows can resemble a shorter scroll in the wrong direction.
        return !checkReverse || bestCost(sign: -direction, limit: forward + baseline / 30) == nil
    }
}

/// Only numeric votes survive a scroll. A divergent proposal restarts the vote.
struct ScrollVotes {
    private(set) var cuts: [CGFloat] = []
    private var count = 0
    private var last: TimeInterval = -.infinity

    mutating func record(_ proposal: [CGFloat], width: CGFloat, now: TimeInterval, tolerance: CGFloat = 22) {
        guard !proposal.isEmpty else {
            if now - last > 0.55 { self = ScrollVotes() }
            return
        }
        if now - last > 0.55 || proposal.count != cuts.count
            || zip(proposal, cuts).contains(where: { abs($0 - $1) * width > tolerance }) {
            cuts = proposal
            count = 0
        }
        count += 1
        last = now
    }

    func stable(at now: TimeInterval) -> [CGFloat] {
        count >= 4 && now - last <= 4 ? cuts : []
    }
}

/// One instance per complete main pane. The capture callback never waits
/// for analysis. At most one read-only frame is handed off at a time.
final class ScrollCalibration: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.mote.scroll-calibration", qos: .utility)
    private let lock = NSLock()
    private let base: CGRect
    private let wholeWindow: Bool
    private var localColumn: CGRect?
    private var localStart: CGPoint?
    private var sampled: CGRect { localColumn ?? base } // under lock
    private let excludedTop: CGFloat
    private let allowColumns: Bool
    private var anchor = CGPoint.zero
    private var direction = 0
    private var lastInput: TimeInterval = -.infinity
    private var lastSample: TimeInterval = -.infinity
    private var busy = false
    private var votes = ScrollVotes()
    private var rowVotes = ScrollVotes()
    private var previous: ScrollSample?
    private var generation = 0

    init?(content: CGRect, captured: CGRect, parent: CGRect? = nil, wholeWindow: Bool = false) {
        let region = parent ?? content
        guard content.contains(region), region.width >= (parent == nil ? 420 : 280),
              region.height >= 300 else { return nil }
        if wholeWindow {
            // Only a complete window may extend above the content. No
            // clipped display crop or partial column qualifies.
            guard parent == nil, captured.minX == content.minX, captured.width == content.width,
                  captured.minY <= content.minY, abs(captured.maxY - content.maxY) < 0.0001 else { return nil }
            let top = (content.minY - captured.minY) / captured.height
            guard (0..<1).contains(top) else { return nil }
            excludedTop = top
        } else {
            guard captured == region else { return nil }
            excludedTop = 0
        }
        self.wholeWindow = wholeWindow
        base = region
        allowColumns = parent == nil
    }

    struct Pane {
        let rect: CGRect
        let isMain: Bool
        let parentIndex: Int
    }

    /// The phone keeps the start point fixed in video coordinates through
    /// inertia. Resolve it only once and discard votes from any earlier route.
    @discardableResult
    func beginLocalScroll(at point: CGPoint, panes: [Pane]) -> Bool {
        reset()
        guard wholeWindow, panes.count > 1, (0..<1).contains(point.x), (excludedTop..<1).contains(point.y)
        else { return false }
        let global = CGPoint(x: base.minX + point.x * base.width,
                             y: base.minY + (point.y - excludedTop) / (1 - excludedTop) * base.height)
        let hits = panes.indices.filter { panes[$0].rect.contains(global) }
        guard hits.count == 1, let index = hits.first, panes[index].isMain, panes[index].parentIndex == -1,
              !panes.contains(where: { $0.parentIndex == index }) else { return false }
        let column = panes[index].rect
        guard base.contains(column), column.width >= 280,
              column.minY == base.minY, column.height == base.height,
              column.insetBy(dx: 12, dy: 12).contains(global),
              !panes.indices.contains(where: { $0 != index && !panes[$0].rect.intersection(column).isEmpty })
        else { return false }
        lock.withLock {
            localColumn = column
            localStart = point
        }
        return true
    }

    func endLocalScroll(at point: CGPoint) {
        lock.withLock {
            if point != localStart { resetLocked() }
            localStart = nil
        }
    }

    func scroll(at point: CGPoint, dx: Float, dy: Float, local: Bool = false) {
        guard (excludedTop..<1).contains(point.y), (0..<1).contains(point.x) else {
            reset()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            guard local == (localColumn != nil), !local || localStart == point else {
                resetLocked()
                return
            }
            guard abs(dy) >= 1, abs(dy) > abs(dx) else { return }
            var x = point.x
            if let localColumn {
                x = (base.minX + point.x * base.width - localColumn.minX) / localColumn.width
            }
            let point = CGPoint(x: x, y: (point.y - excludedTop) / (1 - excludedTop))
            let sign = dy > 0 ? 1 : -1
            let newColumn = abs(point.x - anchor.x) > 0.04
            let newRow = abs(point.y - anchor.y) > 0.04
            if newColumn || now - lastInput > 0.55 {
                votes = ScrollVotes()
            }
            if newColumn || newRow || sign != direction || now - lastInput > 0.55 {
                rowVotes = ScrollVotes()
            }
            if sign != direction || now - lastInput > 0.24 || newColumn || newRow {
                generation &+= 1
                previous = nil
            }
            lastInput = now
            direction = sign
            anchor = point
        }
    }

    struct Proposal: Equatable {
        let cuts: [CGFloat]
        let anchorX: CGFloat
        var upperPane: CGRect? = nil // Global screen points, including the actual parent origin.
    }

    func settledProposal() -> Proposal? {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            let cuts = votes.stable(at: now)
            guard localStart == nil, now - lastInput > 0.24 else { return nil }
            if !cuts.isEmpty { return Proposal(cuts: cuts, anchorX: anchor.x) }
            guard let y = rowVotes.stable(at: now).first else { return nil }
            var upper = sampled
            upper.size.height *= y
            return Proposal(cuts: [], anchorX: anchor.x, upperPane: upper)
        }
    }

    var hasProposal: Bool {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            return !votes.stable(at: now).isEmpty || !rowVotes.stable(at: now).isEmpty
        }
    }

    func reset() {
        lock.withLock { resetLocked() }
    }

    private func resetLocked() {
        generation &+= 1
        localColumn = nil
        localStart = nil
        previous = nil
        lastInput = -.infinity
        votes = ScrollVotes()
        rowVotes = ScrollVotes()
    }

    // The CVPixelBuffer is retained read-only until sparse sampling completes.
    private struct Frame: @unchecked Sendable { let buffer: CVPixelBuffer }

    func offer(_ buffer: CVPixelBuffer) {
        guard lock.try() else { return }
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        guard !busy, now - lastInput < 0.12, now - lastSample >= 0.05 else { return }
        let old = now - lastSample < 0.24 ? previous : nil
        let point = anchor, sign = direction, token = generation
        let region = sampled
        let columns = ((region.minX - base.minX) / base.width)..<((region.maxX - base.minX) / base.width)
        let detectColumns = allowColumns && localColumn == nil
        let frame = Frame(buffer: buffer)
        busy = true
        lastSample = now
        queue.async { [self] in
            let sample = ScrollSample(frame.buffer, excludingTop: excludedTop, columns: columns)
            var cuts = [CGFloat]()
            var row: CGFloat?
            if let old, let sample {
                if detectColumns {
                    cuts = sample.cuts(since: old, anchor: point, direction: sign, width: region.width)
                }
                if cuts.isEmpty {
                    row = sample.rowCut(since: old, anchor: point, direction: sign, height: region.height)
                }
            }
            lock.withLock {
                busy = false
                guard generation == token else { return }
                previous = sample
                if !cuts.isEmpty { rowVotes = ScrollVotes() }
                if row != nil { votes = ScrollVotes() }
                votes.record(cuts, width: region.width, now: now)
                rowVotes.record(row.map { [$0] } ?? [], width: region.height, now: now, tolerance: 12)
            }
            queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    if self.lastSample == now { self.previous = nil }
                }
            }
        }
    }
}
