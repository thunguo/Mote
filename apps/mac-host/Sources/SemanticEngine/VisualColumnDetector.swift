import CoreGraphics
import Foundation
import ScreenCaptureKit
import Vision

public struct VisualSeam: Sendable {
    public let xNorm: CGFloat        // Normalized 0..1 within window width
    public let score: Float          // Fraction of vertical rows exhibiting seam/tint transition (0..1)
    public let kind: String          // "hairline" or "tint-shift"
}

public struct VisualHorizontalSplit: Sendable {
    public let columnIndex: Int
    public let yNorm: CGFloat        // Normalized 0..1 within window height
    public let score: Float
    public let kind: String
}

public struct VisualTextBox: Sendable {
    public let rectNorm: CGRect      // Top-left origin normalized 0..1
    public let text: String
}

public struct VisualDecompositionResult: Sendable {
    public let seams: [VisualSeam]
    public let columns: [(x0: CGFloat, x1: CGFloat)] // Normalized 0..1 horizontal intervals
    public let horizontalSplits: [VisualHorizontalSplit]
    public let textBoxes: [VisualTextBox]
    let textGuardSucceeded: Bool
    public let rejectedSeamsCount: Int
    public let captureMs: Double
    public let analyzeMs: Double
    public let ocrMs: Double
}

/// Window Decomposer v2 Visual Engine:
/// - 2D Recursive XY-Cut + VIPS-inspired vertical column & nested horizontal sub-panel detector
/// - Apple Vision (`VNRecognizeTextRequest(.fast)` on ANE) Text-Line Cut Guard that rejects false seams
///   slicing through paragraphs/code lines (eliminates mid-content chops & noise strips!)
/// - Strict physical-point minimum width enforcement (never emits <44pt scrollbar/margin strips!)
public enum VisualColumnDetector {

    /// Captures a single shadow-free frame of `windowID` via `SCScreenshotManager` and runs:
    /// 1. 1D vertical seam analysis (with Vision Text-Line Cut Guard)
    /// 2. 2D nested horizontal sub-split detection inside each major column (e.g. IDE Editor / Bottom Terminal)
    public static func detectLayout2D(
        windowID: CGWindowID,
        windowFrame: CGRect,
        topBarHeight: CGFloat = 38.0,
        enableTextGuard: Bool = true,
        scrollCuts: [CGFloat] = [],
        hasStructuralSplits: Bool = false,
        onVisualSample: (@Sendable (Int) -> Void)? = nil
    ) async -> VisualDecompositionResult? {
        let tCap0 = CFAbsoluteTimeGetCurrent()
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false),
              let scWin = content.windows.first(where: { $0.windowID == windowID }) else {
            return nil
        }

        let targetW = min(840, max(240, Int(windowFrame.width.rounded())))
        let scale = Double(targetW) / max(1.0, Double(windowFrame.width))
        let targetH = max(160, Int((Double(windowFrame.height) * scale).rounded()))

        let filter = SCContentFilter(desktopIndependentWindow: scWin)
        let cfg = SCStreamConfiguration()
        cfg.width = targetW
        cfg.height = targetH
        cfg.ignoreShadowsSingleWindow = true
        cfg.showsCursor = false

        guard let cgImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else {
            return nil
        }
        let captureMs = (CFAbsoluteTimeGetCurrent() - tCap0) * 1000.0

        return analyzeImage(cgImage, windowFrame: windowFrame, topBarHeight: topBarHeight,
                            enableTextGuard: enableTextGuard, scrollCuts: scrollCuts,
                            hasStructuralSplits: hasStructuralSplits, captureMs: captureMs,
                            onVisualSample: onVisualSample)
    }

    /// The same analysis can be replayed on a fixture without capturing a live window.
    static func analyzeImage(
        _ cgImage: CGImage,
        windowFrame: CGRect,
        topBarHeight: CGFloat,
        enableTextGuard: Bool = true,
        scrollCuts: [CGFloat] = [],
        hasStructuralSplits: Bool = false,
        captureMs: Double = 0,
        onVisualSample: (@Sendable (Int) -> Void)? = nil
    ) -> VisualDecompositionResult? {
        let tAna0 = CFAbsoluteTimeGetCurrent()
        let w = cgImage.width
        let h = cgImage.height
        guard w >= 120, h >= 120 else { return nil }

        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * h)
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        if let onVisualSample {
            // Reuse only the buffer already needed for layout. One ephemeral
            // process-local comparison value, never logged, saved or sent.
            var token = Hasher()
            for y in stride(from: 0, to: h, by: max(1, h / 48)) {
                for x in stride(from: 0, to: w, by: max(1, w / 64)) {
                    let i = y * bytesPerRow + x * 4
                    token.combine(UInt16(rgba[i] >> 3) << 10
                                  | UInt16(rgba[i + 1] >> 3) << 5 | UInt16(rgba[i + 2] >> 3))
                }
            }
            onVisualSample(token.finalize())
        }
        let topNorm = min(0.22, max(0.04, topBarHeight / max(1.0, windowFrame.height)))
        let rawSeams = analyzeVerticalSeams(rgba: rgba, width: w, height: h, yStartNorm: topNorm + 0.04, yEndNorm: 0.94)

        // Share one Vision pass between axes. Defer it if the only evidence
        // will come from the horizontal scan below.
        let tOcr0 = CFAbsoluteTimeGetCurrent()
        let needsGuard = enableTextGuard && (!rawSeams.isEmpty || !scrollCuts.isEmpty || hasStructuralSplits)
        var detected = needsGuard ? textBoxesIfAvailable(in: cgImage) : nil
        var textBoxes = detected ?? []
        var ocrMs = (CFAbsoluteTimeGetCurrent() - tOcr0) * 1000.0

        // Filter vertical seams using Vision Text-Line Cut Guard & physical-width constraints (>= 44pt!)
        var validSeams: [VisualSeam] = []
        var rejectedCount = 0
        let minWidthNorm = min(0.25, 44.0 / max(1.0, windowFrame.width))

        for seam in rawSeams {
            // Never slice straight through >= 2 readable text lines!
            if crossesTextLinesVertically(xNorm: seam.xNorm, y0: topNorm, y1: 0.95, textBoxes: textBoxes) {
                rejectedCount += 1
                continue
            }
            validSeams.append(seam)
        }

        // Weak scroll evidence only fills a gap left by structural and static
        // analysis. Reuse this very window image. Even one intersecting line
        // vetoes the whole proposal, as does failure to run the text guard.
        if validSeams.isEmpty, !scrollCuts.isEmpty, let detected,
           acceptsScrollCuts(scrollCuts, boxes: detected, top: topNorm, rgba: rgba, width: w, height: h) {
            validSeams = scrollCuts.map { VisualSeam(xNorm: $0, score: 0, kind: "scroll") }
        }

        // Build contiguous columns while enforcing strict >= 44pt minimum physical width
        var cuts: [CGFloat] = [0.0]
        for s in validSeams.sorted(by: { $0.xNorm < $1.xNorm }) {
            if let prev = cuts.last, s.xNorm - prev >= minWidthNorm, 1.0 - s.xNorm >= minWidthNorm {
                cuts.append(s.xNorm)
            } else {
                rejectedCount += 1
            }
        }
        cuts.append(1.0)

        var cols: [(CGFloat, CGFloat)] = []
        if cuts.count >= 2 {
            for i in 0..<(cuts.count - 1) {
                cols.append((cuts[i], cuts[i + 1]))
            }
        }

        // Scan each major column independently. The parent remains selectable.
        var hSplits: [VisualHorizontalSplit] = []
        let contentH = max(1.0, windowFrame.height - topBarHeight)
        if contentH >= 360 {
            for (idx, col) in cols.enumerated() {
                let colW = (col.1 - col.0) * windowFrame.width
                guard colW >= 280 else { continue }
                if let hSplit = analyzeHorizontalSplit(
                    rgba: rgba,
                    width: w,
                    height: h,
                    x0Norm: col.0,
                    x1Norm: col.1,
                    yStartNorm: topNorm,
                    windowHeightPt: windowFrame.height
                ) {
                    hSplits.append(VisualHorizontalSplit(
                        columnIndex: idx,
                        yNorm: hSplit.yNorm,
                        score: hSplit.score,
                        kind: hSplit.kind
                    ))
                }
            }
        }

        // A single-column image can have a horizontal divider but no vertical
        // seam. Only run text recognition for it when the scan found evidence.
        if enableTextGuard, !hSplits.isEmpty {
            if !needsGuard {
                let start = CFAbsoluteTimeGetCurrent()
                detected = textBoxesIfAvailable(in: cgImage)
                ocrMs += (CFAbsoluteTimeGetCurrent() - start) * 1_000.0
                textBoxes = detected ?? []
            }
            hSplits.removeAll { split in
                let col = cols[split.columnIndex]
                return detected == nil || crossesTextLinesHorizontally(yNorm: split.yNorm, x0: col.0,
                                                                      x1: col.1, textBoxes: textBoxes)
            }
        }

        let analyzeMs = (CFAbsoluteTimeGetCurrent() - tAna0) * 1000.0
        return VisualDecompositionResult(
            seams: validSeams,
            columns: cols,
            horizontalSplits: hSplits,
            textBoxes: textBoxes,
            textGuardSucceeded: detected != nil,
            rejectedSeamsCount: rejectedCount,
            captureMs: captureMs,
            analyzeMs: analyzeMs,
            ocrMs: ocrMs
        )
    }

    /// Backwards-compatible wrapper used by live fast re-checks.
    public static func detectColumns(windowID: CGWindowID, windowFrame: CGRect) async -> VisualDecompositionResult? {
        await detectLayout2D(windowID: windowID, windowFrame: windowFrame, topBarHeight: 38.0, enableTextGuard: true)
    }

    /// Revalidate the stationary side on every normal recheck. A sidebar can
    /// disappear without producing another scroll or leaving a separator.
    static func acceptsScrollCuts(
        _ cuts: [CGFloat], boxes: [VisualTextBox], top: CGFloat, rgba: [UInt8], width: Int, height: Int
    ) -> Bool {
        guard (0...1).contains(top), (1...2).contains(cuts.count), cuts.allSatisfy({ (0.13...0.87).contains($0) }),
              width >= 120, height >= 120, rgba.count == width * height * 4 else { return false }
        for box in boxes where box.rectNorm.midY >= top {
            if cuts.contains(where: { $0 > box.rectNorm.minX && $0 < box.rectNorm.maxX }) { return false }
        }
        let edges = [0] + cuts.map { Int($0 * CGFloat(width)) } + [width]
        for (left, right) in zip(edges, edges.dropFirst()) {
            guard right - left >= 12 else { return false }
            var texturedRows = 0
            for y in stride(from: Int(top * CGFloat(height)) + 3, to: height - 3, by: 4) {
                let row = y * width * 4
                for x in stride(from: left + 4, to: right - 4, by: 3) {
                    let green = row + x * 4 + 1
                    if abs(Int(rgba[green]) - Int(rgba[green - 8])) > 24 {
                        texturedRows += 1
                        break
                    }
                }
                if texturedRows >= 4 { break }
            }
            if texturedRows < 4 { return false }
        }
        return true
    }

    /// Fast on-device Apple Silicon ANE text bounding box detection (~8-14ms) used for Cut-Guard & header naming.
    public static func detectTextBoxesFast(in image: CGImage) -> [VisualTextBox] {
        textBoxesIfAvailable(in: image) ?? []
    }

    private static func textBoxesIfAvailable(in image: CGImage) -> [VisualTextBox]? {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = false
        req.minimumTextHeight = 0.012
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([req])) != nil,
              let obs = req.results else {
            return nil
        }
        return obs.compactMap { item in
            let bb = item.boundingBox
            guard bb.width > 0.005, bb.height > 0.005 else { return nil }
            // Convert Vision bottom-left normalized coords -> Quartz top-left normalized coords
            let topLeftRect = CGRect(x: bb.minX, y: max(0, 1.0 - bb.maxY), width: bb.width, height: bb.height)
            let text = item.topCandidates(1).first?.string ?? ""
            return VisualTextBox(rectNorm: topLeftRect, text: text)
        }
    }

    /// Extracts the clean top heading text inside a region (used as semantic naming fallback when AX has no title).
    public static func inferHeadingLabel(in normRect: CGRect, textBoxes: [VisualTextBox]) -> String? {
        let topBandMaxY = normRect.minY + min(0.11, normRect.height * 0.16)
        let candidates = textBoxes.filter { box in
            box.rectNorm.midX >= normRect.minX && box.rectNorm.midX <= normRect.maxX
                && box.rectNorm.minY >= normRect.minY && box.rectNorm.maxY <= topBandMaxY
                && !box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard let topMost = candidates.min(by: { $0.rectNorm.minY < $1.rectNorm.minY }) else {
            return nil
        }
        let cleaned = topMost.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 2 && cleaned.count <= 16 else { return nil }
        // Reject raw timestamps, URLs, or OCR noise containing punctuation/symbol artifacts (e.g. "•Jc#")
        if cleaned.contains("http") || cleaned.contains("://") { return nil }
        let validChars = cleaned.unicodeScalars.filter { s in
            CharacterSet.letters.contains(s) || CharacterSet.whitespaces.contains(s) || (s.value >= 0x4E00 && s.value <= 0x9FFF)
        }
        guard Double(validChars.count) / Double(max(1, cleaned.unicodeScalars.count)) >= 0.85 else { return nil }
        return cleaned
    }

    /// Checks whether a candidate vertical seam slices through the middle of >= 2 text lines.
    private static func crossesTextLinesVertically(
        xNorm: CGFloat,
        y0: CGFloat,
        y1: CGFloat,
        textBoxes: [VisualTextBox]
    ) -> Bool {
        guard !textBoxes.isEmpty else { return false }
        var crossed = 0
        for box in textBoxes {
            guard box.rectNorm.midY >= y0 && box.rectNorm.midY <= y1 else { continue }
            guard box.rectNorm.width >= 0.035 else { continue }
            // Seam slices strictly through interior of a text line (not merely grazing edge)
            if xNorm > box.rectNorm.minX + 0.009 && xNorm < box.rectNorm.maxX - 0.009 {
                crossed += 1
                if crossed >= 2 { return true }
            }
        }
        return false
    }

    /// Motion alone can also describe a sticky header or a chat composer.
    /// Require distinct lines on both sides, near the cut, using the same
    /// full-window Vision pass as the static detector. A single clipped line vetoes it.
    static func acceptsScrollRow(upper: CGRect, parent: CGRect, window: CGRect, boxes: [VisualTextBox]) -> Bool {
        var above = [CGFloat](), below = [CGFloat]()
        for box in boxes {
            let rect = box.rectNorm
            guard window.minX + rect.maxX * window.width > parent.minX,
                  window.minX + rect.minX * window.width < parent.maxX else { continue }
            let top = window.minY + rect.minY * window.height
            let bottom = window.minY + rect.maxY * window.height
            if top < upper.maxY + 1 && bottom > upper.maxY - 1 { return false }
            guard top >= parent.minY, bottom <= parent.maxY else { continue }
            if bottom < upper.maxY { above.append(upper.maxY - bottom) }
            else { below.append(top - upper.maxY) }
        }
        return [above, below].allSatisfy {
            guard let first = $0.min(), let last = $0.max() else { return false }
            return first <= 80 && last - first >= 38
        }
    }

    /// A single line crossing the cut is enough, including lines overlapping
    /// only part of the targeted column. Allow for OCR's soft bounding edges.
    static func crossesTextLinesHorizontally(
        yNorm: CGFloat,
        x0: CGFloat,
        x1: CGFloat,
        textBoxes: [VisualTextBox]
    ) -> Bool {
        textBoxes.contains { box in
            let rect = box.rectNorm
            let inset = min(0.004, rect.height * 0.2)
            return rect.maxX > x0 && rect.minX < x1
                && yNorm > rect.minY + inset && yNorm < rect.maxY - inset
        }
    }

    /// 1D vertical seam & background-tint transition detector across RGBA buffer.
    private static func analyzeVerticalSeams(
        rgba: [UInt8],
        width w: Int,
        height h: Int,
        yStartNorm: CGFloat,
        yEndNorm: CGFloat
    ) -> [VisualSeam] {
        let bytesPerRow = w * 4
        let yStart = max(8, Int(Double(h) * Double(yStartNorm)))
        let yEnd = min(h - 4, Int(Double(h) * Double(yEndNorm)))
        let yStride = 2
        let sampledRows = max(1, (yEnd - yStart) / yStride)

        // Ignore outer 3% margins (rounded window corners / scrollbar edges)
        let xMin = max(4, Int(Double(w) * 0.03))
        let xMax = min(w - 5, Int(Double(w) * 0.97))

        var scores = [Float](repeating: 0, count: w)
        var kinds = [String](repeating: "tint-shift", count: w)

        for x in xMin..<xMax {
            var posStepRows = 0
            var negStepRows = 0
            var hairlineRows = 0
            var prevR = -1
            var prevG = -1
            var prevB = -1
            var verticalUniformRows = 0

            var y = yStart
            while y < yEnd {
                let rowOff = y * bytesPerRow
                let cOff = rowOff + x * 4
                let lOff = rowOff + (x - 2) * 4
                let rOff = rowOff + (x + 2) * 4

                let cR = Int(rgba[cOff]); let cG = Int(rgba[cOff + 1]); let cB = Int(rgba[cOff + 2])
                let lR = Int(rgba[lOff]); let lG = Int(rgba[lOff + 1]); let lB = Int(rgba[lOff + 2])
                let rR = Int(rgba[rOff]); let rG = Int(rgba[rOff + 1]); let rB = Int(rgba[rOff + 2])

                let dl = (rR - lR) + (rG - lG) + (rB - lB)
                let maxChDiff = max(abs(rR - lR), max(abs(rG - lG), abs(rB - lB)))
                if maxChDiff >= 5 {
                    if dl >= 10 { posStepRows += 1 }
                    else if dl <= -10 { negStepRows += 1 }
                }

                let diffL = max(abs(cR - lR), max(abs(cG - lG), abs(cB - lB)))
                let diffR = max(abs(cR - rR), max(abs(cG - rG), abs(cB - rB)))
                if diffL >= 6 && diffR >= 6 {
                    hairlineRows += 1
                }
                if prevR >= 0 && abs(cR - prevR) <= 4 && abs(cG - prevG) <= 4 && abs(cB - prevB) <= 4 {
                    verticalUniformRows += 1
                }
                prevR = cR; prevG = cG; prevB = cB
                y += yStride
            }

            let stepScore = Float(max(posStepRows, negStepRows)) / Float(sampledRows)
            let hairlineScore = Float(hairlineRows) / Float(sampledRows)
            let uniformScore = Float(verticalUniformRows) / Float(sampledRows)

            let combinedHairline = min(hairlineScore, uniformScore)
            if combinedHairline >= stepScore {
                scores[x] = combinedHairline
                kinds[x] = "hairline"
            } else {
                scores[x] = stepScore
                kinds[x] = "tint-shift"
            }
        }

        let minSep = max(24, Int(Double(w) * 0.035))
        let threshold: Float = 0.58

        var candidates: [(x: Int, score: Float, kind: String)] = []
        for x in xMin..<xMax where scores[x] >= threshold {
            let lo = max(xMin, x - 6)
            let hi = min(xMax - 1, x + 6)
            var isPeak = true
            for nx in lo...hi where scores[nx] > scores[x] {
                isPeak = false
                break
            }
            if isPeak {
                candidates.append((x, scores[x], kinds[x]))
            }
        }

        candidates.sort { $0.score > $1.score }
        var picked: [(x: Int, score: Float, kind: String)] = []
        for cand in candidates {
            if picked.allSatisfy({ abs($0.x - cand.x) >= minSep }) {
                picked.append(cand)
                if picked.count >= 3 { break }
            }
        }

        return picked
            .sorted { $0.x < $1.x }
            .map { VisualSeam(xNorm: CGFloat($0.x) / CGFloat(w), score: $0.score, kind: $0.kind) }
    }

    /// A horizontal crease can also be the edge of a row, card or chat bubble.
    /// Keep the extent, contrast and surrounding texture before choosing a cut.
    private struct Divider {
        let y: Int
        let coverage: Float
        let left: Float
        let right: Float
        var fullWidth: Bool { left <= 0.02 && right >= 0.98 && coverage >= 0.84 }
    }

    static func analyzeHorizontalSplit(
        rgba: [UInt8], width w: Int, height h: Int,
        x0Norm: CGFloat, x1Norm: CGFloat, yStartNorm: CGFloat,
        windowHeightPt: CGFloat
    ) -> (yNorm: CGFloat, score: Float, kind: String)? {
        let start = max(2, Int(CGFloat(w) * x0Norm) + 3)
        let end = min(w - 3, Int(CGFloat(w) * x1Norm) - 3)
        guard end - start >= 96, windowHeightPt > 0 else { return nil }
        let scale = CGFloat(h) / windowHeightPt
        func px(_ points: CGFloat) -> Int { max(1, Int((points * scale).rounded())) }
        let first = max(3, Int(yStartNorm * CGFloat(h)) + px(180))
        let last = min(h - 4, h - px(128))
        guard first < last else { return nil }

        // Sample a bounded number of vertical tracks in this column.
        let step = max(1, (end - start) / 144)
        let xs = Array(stride(from: start, to: end, by: step))
        let count = Float(xs.count)
        @inline(__always) func light(_ x: Int, _ y: Int) -> Int {
            let off = (y * w + x) * 4
            return (Int(rgba[off]) + Int(rgba[off + 1]) * 2 + Int(rgba[off + 2])) >> 2
        }
        var texture = [Int](repeating: 0, count: h)
        var firstInk = [Int](repeating: -1, count: h)
        var lines: [Divider] = []
        // Include the surrounding rows so repeated table dividers can be
        // distinguished from a single seam even near a height limit.
        for y in max(3, first - px(146))..<(h - 3) {
            var positive = 0, negative = 0, narrow = 0
            var left = xs.count, right = 0
            var prev = light(start, y)
            for (i, x) in xs.enumerated() {
                let above = light(x, y - 2), below = light(x, y + 2), here = light(x, y)
                if abs(here - prev) >= 14 {
                    if texture[y] == 0 { firstInk[y] = i }
                    texture[y] += 1
                }
                prev = here
                if below - above >= 6 { positive += 1 }
                else if above - below >= 6 { negative += 1 }
                else if abs(here - above) >= 7 && abs(here - below) >= 7 { narrow += 1 }
                else { continue }
                left = min(i, left)
                right = i + 1
            }
            let strength = max(positive, negative, narrow)
            guard Float(strength) >= count * 0.59 else { continue }
            let row = Divider(y: y, coverage: Float(strength) / count, left: Float(left) / count,
                              right: Float(right) / count)
            if let previous = lines.last, y - previous.y <= max(4, px(5)) {
                if row.coverage > previous.coverage { lines[lines.count - 1] = row }
            } else { lines.append(row) }
        }
        guard !lines.isEmpty else { return nil }

        func occupied(_ from: Int, _ to: Int, atLeast: Int = 3) -> Bool {
            guard to - from > px(40) else { return false }
            // Require detail on at least two separated rows. Empty margins
            // and a single toolbar should not become panes.
            guard let a = (from..<to).first(where: { texture[$0] >= atLeast }),
                  let b = (from..<to).last(where: { texture[$0] >= atLeast }) else { return false }
            return b - a >= px(27)
        }
        func textInset(_ rows: Range<Int>) -> Int? {
            let margins = rows.filter { texture[$0] >= 3 }.map { firstInk[$0] }.sorted()
            return margins.count >= px(8) ? margins[margins.count / 2] : nil
        }
        func sustainedShift(_ line: Divider) -> Bool {
            // Two samples on either side must retain the same sign. The lip
            // of a horizontal rule alone cannot pass this test.
            var brighter = 0, darker = 0
            for x in xs {
                let a = light(x, line.y + px(14)) - light(x, line.y - px(14))
                let b = light(x, line.y + px(51)) - light(x, line.y - px(51))
                if min(a, b) >= 6 { brighter += 1 }
                if max(a, b) <= -6 { darker += 1 }
            }
            return Float(max(brighter, darker)) >= count * 0.64
        }

        var best: (yNorm: CGFloat, score: Float, kind: String)?
        for (i, line) in lines.enumerated() where line.y >= first && line.y <= last {
            let y = line.y
            let above = max(0, y - px(140))..<(y - px(8))
            let below = (y + px(10))..<min(h - px(24), y + px(162))

            // A table above a preview or console often ends before the
            // column edge. Look for a short title strip between two panels
            // and a tall uninterrupted lower surface with a matching edge.
            if i + 2 < lines.count, line.left <= 0.07 {
                let next = lines[i + 1]
                let gap = next.y - y
                // A bevel can yield a second edge a few pixels away.
                if gap >= max(6, px(15)), gap <= px(54), next.coverage >= 0.86,
                   next.left <= 0.07, next.right >= 0.93,
                   next.coverage - line.coverage >= 0.08, abs(next.left - line.left) < 0.045,
                   let foot = lines.dropFirst(i + 2).first(where: { $0.y - next.y > px(10) }),
                   foot.y - next.y >= px(120), h - foot.y <= px(125),
                   abs(foot.coverage - next.coverage) < 0.07,
                   occupied(above.lowerBound, above.upperBound, atLeast: 2),
                   (y + 3..<next.y - 2).contains(where: { texture[$0] >= 4 }) {
                    return (CGFloat(y) / CGFloat(h), next.coverage, "inset-panels")
                }
            }

            guard line.coverage >= 0.87, line.left <= 0.06, line.right >= 0.94,
                  texture[y] <= 7,
                  occupied(above.lowerBound, above.upperBound),
                  occupied(below.lowerBound, below.upperBound) else { continue }
            // Suppress repeated zebra stripes and section separators.
            let neighbors = lines.filter { abs($0.y - y) <= px(135) }
            guard neighbors.count <= 2 else { continue }
            let shift = sustainedShift(line)
            if !shift {
                // A lone rule with the same text inset on either side is more
                // likely to be a paragraph break than an independent pane.
                guard line.fullWidth, neighbors.count == 1,
                      let a = textInset(above), let b = textInset(below),
                      abs(a - b) >= max(3, xs.count / 40) else { continue }
            } else if !line.fullWidth && neighbors.count > 1 { continue }
            let score = line.coverage * (shift ? 1 : 0.8)
            if score > (best?.score ?? 0) {
                best = (CGFloat(y) / CGFloat(h), score, shift ? "tint-shift" : "hairline")
            }
        }
        return best
    }
}
