import CoreVideo
import Foundation

@main
enum ScrollCalibrationTests {
    // Real padded NV12 buffers containing two or three borderless text-like panes.
    // No captured user data. Coordinates below use the analyzer's sample grid.
    static func frame(
        shift: Int, column: Range<Int> = 49..<192, dark: Bool = false,
        sideTextWidth: Int = 192, noise: Int = 0, movingRows: Range<Int> = 0..<256,
        rowGutter: Int? = nil, blankSibling: Bool = false, headerRows: Int = 0
    ) -> CVPixelBuffer {
        let width = 386, height = 512 + headerRows
        var result: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         nil, &result) == kCVReturnSuccess)
        let buffer = result!
        precondition(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let yPlane = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for row in 0..<height {
            for pixel in 0..<width {
                if row < headerRows {
                    yPlane[row * stride + pixel] = UInt8((row + pixel + shift) % 256)
                    continue
                }
                let x = pixel * 192 / width, y = (row - headerRows) / 2
                let scroll = column.contains(x) && movingRows.contains(y)
                let line = 300 + y - (scroll ? shift : 0)
                let gutter = abs(x - column.lowerBound) < 3 || abs(x - column.upperBound) < 3
                    || (rowGutter.map { abs(y - $0) < 3 } ?? false) || (blankSibling && !scroll)
                let ink = line % 11 < 4 && ((x * 23 + line * 7 + line / 11) % 17 < 8)
                var value: UInt8 = (ink && !gutter && (x < sideTextWidth || column.contains(x))) ? 40 : 220
                if noise > 0 && scroll {
                    var hash = UInt32(y * width + x + noise * 90001)
                    hash = (hash ^ (hash >> 13)) &* 0x9e3779b9
                    hash = (hash ^ (hash >> 11)) &* 0x5bd1e995
                    value = UInt8(hash >> 24)
                }
                yPlane[row * stride + pixel] = dark ? 255 - value : value
            }
        }
        return buffer
    }

    static func main() {
        let content = CGRect(x: -1250, y: 60, width: 1200, height: 768)
        precondition(ScrollCalibration(content: content, captured: content.insetBy(dx: 2, dy: 0)) == nil)
        precondition(ScrollCalibration(content: content, captured: content.offsetBy(dx: 0, dy: -40)) == nil)
        let anchor = CGPoint(x: 0.58, y: 0.5)
        func detect(_ old: CVPixelBuffer, _ new: CVPixelBuffer, point: CGPoint? = nil, sign: Int = 1) -> [CGFloat] {
            ScrollSample(new)!.cuts(since: ScrollSample(old)!, anchor: point ?? anchor,
                                     direction: sign, width: content.width)
        }
        let old = frame(shift: 0), next = frame(shift: 8)
        let left = detect(old, next)
        precondition(left.count == 1 && abs(left[0] - 0.255) < 0.012)
        let right = detect(frame(shift: 0, column: 0..<142, dark: true),
                           frame(shift: -12, column: 0..<142, dark: true), sign: -1)
        precondition(right.count == 1 && abs(right[0] - 0.74) < 0.012)
        let center = detect(frame(shift: 0, column: 38..<154), frame(shift: 7, column: 38..<154))
        precondition(center.count == 2 && abs(center[0] - 0.2) < 0.012 && abs(center[1] - 0.8) < 0.012)
        precondition(detect(old, old).isEmpty)
        precondition(detect(old, next, point: CGPoint(x: 0.1, y: 0.5)).isEmpty)
        precondition(detect(frame(shift: 0, sideTextWidth: 0), frame(shift: 7, sideTextWidth: 0)).isEmpty)
        let wideGap = detect(frame(shift: 0, sideTextWidth: 14), frame(shift: 7, sideTextWidth: 14))
        precondition(wideGap.count == 1 && abs(wideGap[0] - 0.255) < 0.012)
        precondition(detect(frame(shift: 0, column: 0..<192), frame(shift: 7, column: 0..<192)).isEmpty)
        precondition(detect(old, frame(shift: 7, movingRows: 80..<125)).isEmpty)
        precondition(detect(frame(shift: 0, noise: 1), frame(shift: 0, noise: 2)).isEmpty)
        precondition(detect(frame(shift: 0, column: 16..<192), frame(shift: 5, column: 16..<192)).isEmpty)

        // Upper editor and lower console scroll independently. Blank margins,
        // moving cards, unrelated repaints and a short footer are unsuitable.
        func row(_ rows: Range<Int>, pointY: CGFloat, split: Int = 148, shift: Int = 7,
                 sign: Int = 1, noisy: Bool = false, blank: Bool = false, left: Int = 0) -> CGFloat? {
            func sample(_ offset: Int, noise: Int) -> ScrollSample {
                ScrollSample(frame(shift: offset, column: left..<192, dark: shift < 0,
                                   noise: noisy ? noise : 0, movingRows: rows, rowGutter: split,
                                   blankSibling: blank))!
            }
            return sample(shift, noise: 2).rowCut(since: sample(0, noise: 1),
                anchor: CGPoint(x: 0.5, y: pointY), direction: sign, height: content.height)
        }
        let upper = row(0..<148, pointY: 0.28)
        let lower = row(148..<256, pointY: 0.86, shift: -8, sign: -1)
        let short = row(204..<256, pointY: 0.91, split: 204)
        precondition(abs((upper ?? 0) * 256 - 148) < 5)
        precondition(abs((lower ?? 0) * 256 - 148) < 5)
        precondition(abs((short ?? 0) * 256 - 204) < 5)
        precondition(row(0..<148, pointY: 0.83) == nil)
        precondition(row(148..<256, pointY: 0.18) == nil)
        precondition(row(148..<256, pointY: 0.86, left: 49) == nil)
        precondition(row(0..<148, pointY: 0.32, sign: -1) == nil)
        precondition(row(0..<256, pointY: 0.35) == nil)
        precondition(row(60..<148, pointY: 0.42) == nil)
        precondition(row(0..<148, pointY: 0.35, noisy: true) == nil)
        precondition(row(0..<148, pointY: 0.35, blank: true) == nil)
        precondition(row(0..<230, pointY: 0.5, split: 230) == nil)

        // The same safety check runs on a new suggestion and an already active cut.
        var rgba = [UInt8](repeating: 255, count: 240 * 160 * 4)
        func accepts(_ cuts: [CGFloat], boxes: [VisualTextBox] = []) -> Bool {
            VisualColumnDetector.acceptsScrollCuts(cuts, boxes: boxes, top: 0.1,
                                                   rgba: rgba, width: 240, height: 160)
        }
        for y in 20..<155 {
            for x in 0..<240 where x % 5 < 2 { rgba[(240 * y + x) * 4 + 1] = 50 }
        }
        precondition(accepts(left) && accepts(center))
        let line = VisualTextBox(rectNorm: CGRect(x: 0.1, y: 0.3, width: 0.28, height: 0.02), text: "")
        precondition(!accepts(left, boxes: [line]) && !accepts(center, boxes: [line]))
        precondition(!accepts([.nan]) && !accepts([0.7, 0.4]))
        for y in 0..<160 {
            for x in 0..<65 { rgba[(240 * y + x) * 4 + 1] = 255 }
        }
        precondition(!accepts(left))

        var votes = ScrollVotes()
        for i in 0..<3 { votes.record(left, width: content.width, now: 0.1 * Double(i)) }
        precondition(votes.stable(at: 0.3).isEmpty)
        votes.record(right, width: content.width, now: 0.4)
        precondition(votes.stable(at: 0.5).isEmpty)
        for i in 1...3 { votes.record(right, width: content.width, now: 0.4 + Double(i) * 0.1) }
        precondition(votes.stable(at: 1) == right && votes.stable(at: 5).isEmpty)
        votes.record(right, width: content.width, now: 5.2)
        precondition(votes.stable(at: 5.5).isEmpty)

        let stream = ScrollCalibration(content: content, captured: content)!
        let frames = (0..<8).map { frame(shift: $0 * 5) }
        for buffer in frames {
            stream.scroll(at: anchor, dx: 0, dy: 15)
            stream.offer(buffer)
            Thread.sleep(forTimeInterval: 0.07)
        }
        precondition(stream.hasProposal && stream.settledProposal() == nil)
        Thread.sleep(forTimeInterval: 0.25)
        precondition(stream.settledProposal() == ScrollCalibration.Proposal(cuts: left, anchorX: anchor.x))
        stream.reset()
        precondition(stream.settledProposal() == nil)

        // A whole window includes the top bar. A moving title bar is
        // excluded, and the remaining pixels equal the original content.
        let window = CGRect(x: -1250, y: -36, width: 1200, height: 864)
        precondition(ScrollCalibration(content: content, captured: window) == nil)
        precondition(ScrollCalibration(content: content, captured: window.offsetBy(dx: 0, dy: 1), wholeWindow: true) == nil)
        precondition(ScrollCalibration(content: content, captured: window.insetBy(dx: 1, dy: 0), wholeWindow: true) == nil)
        precondition(ScrollCalibration(content: content, captured: window, parent: content, wholeWindow: true) == nil)
        let header = frame(shift: 8, headerRows: 64)
        precondition(ScrollSample(header, excludingTop: 63.5 / 576)?.luma == ScrollSample(next)?.luma)
        precondition(ScrollSample(header, excludingTop: .nan) == nil)
        precondition(ScrollSample(header, excludingTop: 0.99) == nil)
        let full = ScrollCalibration(content: content, captured: window, wholeWindow: true)!
        let title = ScrollCalibration(content: content, captured: window, wholeWindow: true)!
        let rows = ScrollCalibration(content: content, captured: window, wholeWindow: true)!
        let upperAnchor = CGPoint(x: 0.5, y: (96 + 0.56 * 768) / 864)
        for i in 0..<8 {
            let columns = frame(shift: i * 5, headerRows: 64)
            full.scroll(at: anchor, dx: 0, dy: 15)
            full.offer(columns)
            title.scroll(at: CGPoint(x: anchor.x, y: 0.08), dx: 0, dy: 15)
            title.offer(columns)
            rows.scroll(at: upperAnchor, dx: 0, dy: 15)
            rows.offer(frame(shift: i * 5, column: 0..<192, movingRows: 0..<148, rowGutter: 148, headerRows: 64))
            Thread.sleep(forTimeInterval: 0.07)
        }
        Thread.sleep(forTimeInterval: 0.25)
        precondition(full.settledProposal() == ScrollCalibration.Proposal(cuts: left, anchorX: anchor.x))
        precondition(title.settledProposal() == nil)
        let part = rows.settledProposal()?.upperPane
        precondition(part?.origin == content.origin && part?.width == content.width)
        precondition(abs((part?.height ?? 0) - 444) < 15)

        // A complete selected main column is eligible for rows only.
        // Preserve global origin, drop partial captures and reset on new gesture.
        let parent = CGRect(x: -960, y: 60, width: 910, height: 768)
        precondition(ScrollCalibration(content: content, captured: parent) == nil)
        precondition(ScrollCalibration(content: content, captured: parent.insetBy(dx: 1, dy: 0), parent: parent) == nil)
        let column = ScrollCalibration(content: content, captured: parent, parent: parent)!
        let rowFrames = (0..<8).map { frame(shift: $0 * 5, column: 0..<192, movingRows: 148..<256, rowGutter: 148) }
        for buffer in rowFrames {
            column.scroll(at: CGPoint(x: 0.5, y: 0.85), dx: 0, dy: 15)
            column.offer(buffer)
            Thread.sleep(forTimeInterval: 0.07)
        }
        precondition(column.hasProposal && column.settledProposal() == nil)
        Thread.sleep(forTimeInterval: 0.25)
        let proposal = column.settledProposal()
        precondition(proposal?.cuts.isEmpty == true)
        precondition(proposal?.upperPane?.origin == parent.origin && proposal?.upperPane?.width == parent.width)
        precondition(abs((proposal?.upperPane?.height ?? 0) - 444) < 15)
        column.scroll(at: anchor, dx: 0, dy: 15)
        precondition(!column.hasProposal)
        // Whole-window video can find a console inside the main column even
        // though a populated, stationary sidebar makes a full-width cut unsafe.
        let local = ScrollCalibration(content: content, captured: window, wholeWindow: true)!
        let side = ScrollCalibration.Pane(rect: CGRect(x: -1250, y: 60, width: 300, height: 768),
                                          isMain: false, parentIndex: -1)
        let main = ScrollCalibration.Pane(rect: CGRect(x: -950, y: 60, width: 900, height: 768),
                                          isMain: true, parentIndex: -1)
        let panes = [side, main]
        let bottom = CGPoint(x: 0.625, y: (96 + 0.85 * 768) / 864)
        precondition(!column.beginLocalScroll(at: bottom, panes: panes))
        precondition(!local.beginLocalScroll(at: CGPoint(x: 0.1, y: bottom.y), panes: panes))
        precondition(!local.beginLocalScroll(at: CGPoint(x: 0.255, y: bottom.y), panes: panes))
        precondition(!local.beginLocalScroll(at: CGPoint(x: bottom.x, y: 0.08), panes: panes))
        precondition(!local.beginLocalScroll(at: bottom, panes: panes + [main]))
        let child = ScrollCalibration.Pane(rect: CGRect(x: -950, y: 60, width: 900, height: 410),
                                          isMain: false, parentIndex: 1)
        precondition(!local.beginLocalScroll(at: bottom, panes: panes + [child]))
        let clipped = ScrollCalibration.Pane(rect: main.rect.insetBy(dx: 0, dy: 5), isMain: true, parentIndex: -1)
        precondition(!local.beginLocalScroll(at: bottom, panes: [side, clipped]))
        let overlap = ScrollCalibration.Pane(rect: side.rect.offsetBy(dx: 100, dy: 0), isMain: false, parentIndex: -1)
        precondition(!local.beginLocalScroll(at: bottom, panes: [overlap, main]))
        precondition(ScrollSample(header, columns: 0.25..<0.45) == nil)

        let interrupted = ScrollCalibration(content: content, captured: window, wholeWindow: true)!
        precondition(local.beginLocalScroll(at: bottom, panes: panes))
        precondition(interrupted.beginLocalScroll(at: bottom, panes: panes))
        for i in 0..<8 {
            let buffer = frame(shift: i * 5, column: 48..<192, movingRows: 148..<256,
                               rowGutter: 148, headerRows: 64)
            local.scroll(at: bottom, dx: 0, dy: 15, local: true)
            local.offer(buffer)
            // A different anchor midway through invalidates the entire gesture.
            interrupted.scroll(at: i == 3 ? anchor : bottom, dx: 0, dy: 15, local: true)
            interrupted.offer(buffer)
            Thread.sleep(forTimeInterval: 0.07)
        }
        Thread.sleep(forTimeInterval: 0.25)
        precondition(local.hasProposal && local.settledProposal() == nil)
        local.endLocalScroll(at: bottom)
        let localRow = local.settledProposal()
        precondition(localRow?.cuts.isEmpty == true && localRow?.anchorX == 0.5)
        precondition(localRow?.upperPane?.origin == main.rect.origin && localRow?.upperPane?.width == 900)
        precondition(abs((localRow?.upperPane?.height ?? 0) - 444) < 15)
        precondition(interrupted.settledProposal() == nil)
        precondition(!local.beginLocalScroll(at: CGPoint(x: 0.1, y: bottom.y), panes: panes))
        precondition(!local.hasProposal)
        print("Scroll calibration tests passed")
    }
}
