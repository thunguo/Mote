import CoreGraphics
import Foundation

@main
enum WindowViewportTests {
    static func main() {
        let first = CGSize(width: 402, height: 667)
        precondition(WindowViewport.pixels(first, scale: 3) == CGSize(width: 1206, height: 2001))
        precondition(WindowViewport.pixels(CGSize(width: 402, height: 667.333), scale: 3)
                     == CGSize(width: 1206, height: 2002))
        precondition(WindowViewport.pixels(.zero, scale: 3) == nil)
        precondition(WindowViewport.pixels(first, scale: .infinity) == nil)
        // Equal normalized transforms can still represent different drawables.
        let smaller = CGSize(width: first.width / 2, height: first.height / 2)
        precondition(WindowViewport.pixels(smaller, scale: 3) != WindowViewport.pixels(first, scale: 3))

        let reading = CGSize(width: 600, height: 750)
        let downsampled = CGSize(width: 870, height: 1088)
        precondition(ReadingDetail.useful(points: reading, sampledPixels: downsampled, zoom: 1.4))
        precondition(!ReadingDetail.useful(points: reading, sampledPixels: downsampled, zoom: 1))
        precondition(!ReadingDetail.useful(points: reading, sampledPixels: .init(width: 1200, height: 1500), zoom: 2))
        precondition(!ReadingDetail.useful(points: .init(width: 700, height: 1500),
                                           sampledPixels: .init(width: 1008, height: 2160), zoom: 2))
        precondition(!ReadingDetail.useful(points: reading, sampledPixels: .zero, zoom: 2))
        let typing = CGSize(width: 402, height: 354)
        let expanded = CGSize(width: 402, height: 722)
        precondition(KeyboardCanvas.size(available: expanded, editing: false, previous: typing) == typing)
        precondition(KeyboardCanvas.size(available: expanded, editing: true, previous: typing) == expanded)
        precondition(KeyboardCanvas.size(available: expanded, editing: false, previous: nil) == expanded)
        let rotated = CGSize(width: 722, height: 402)
        precondition(KeyboardCanvas.size(available: rotated, editing: false, previous: typing) == rotated)
        precondition(KeyboardCanvas.restored(available: expanded, before: expanded, typing: typing))
        precondition(KeyboardCanvas.restored(available: rotated, before: expanded, typing: typing))
        precondition(!KeyboardCanvas.restored(available: expanded, before: nil, typing: typing))
        precondition(!KeyboardCanvas.restored(available: CGSize(width: 402, height: 500), before: expanded, typing: typing))
        let full = CGRect(x: 0, y: 0, width: 1512, height: 876)
        let content = CGRect(x: 0, y: 38, width: 1512, height: 838)
        let side = CGRect(x: 0, y: 38, width: 504, height: 838)
        let body = CGRect(x: 504, y: 38, width: 1008, height: 838)
        let terminal = CGRect(x: 504, y: 566, width: 1008, height: 310)
        let portrait = CGRect(x: 0, y: 106, width: 393, height: 699)
        let landscape = CGRect(x: 48, y: 58, width: 780, height: 308)
        let keyboard = CGRect(x: 0, y: 106, width: 393, height: 366)
        let center = CGPoint(x: 0.5, y: 0.5)
        let header = CGPoint(x: 756, y: 15)
        // The new region bar, keyboard accessory, and header live outside the
        // drawable. A pinch cannot turn those controls into remote targets.
        for available in [CGRect(x: 0, y: 106, width: 402, height: 676),
                          CGRect(x: 0, y: 106, width: 402, height: 351),
                          CGRect(x: 0, y: 106, width: 402, height: 734)] {
            let view = WindowViewport(coverage: body, canvas: available, center: center, zoom: 4)
            let mid = CGPoint(x: available.midX, y: available.midY)
            precondition(view.windowPoint(mid) == CGPoint(x: body.midX, y: body.midY))
            for y in [available.minY - 1, available.maxY, available.maxY + 22] {
                let point = CGPoint(x: mid.x, y: y)
                precondition(view.windowPoint(point) == nil && view.precisionPoint(point) == nil)
            }
        }
        let fullView = WindowViewport(coverage: full, canvas: portrait, center: center, zoom: 1)
        precondition(fullView.canvasPoint(forWindowPoint: header) != nil)
        precondition(fullView.streamPoint(CGPoint(x: 200, y: 111)) == nil)
        precondition(fullView.streamPoint(CGPoint(x: -1, y: 400)) == nil)
        precondition(fullView.streamPoint(CGPoint(x: 392, y: 801)) == nil)
        let edge = fullView.canvasPoint(CGPoint(x: 0.5, y: 1))
        precondition(fullView.precisionPoint(CGPoint(x: edge.x, y: edge.y + 8)) == nil)
        let nearTop = fullView.canvasPoint(CGPoint(x: 0.5, y: 0.01))
        precondition(fullView.precisionPoint(nearTop)?.y == 0)
        let middle = CGPoint(x: portrait.midX, y: portrait.midY)
        precondition(abs(fullView.canvasPoint(fullView.precisionPoint(middle)!).y - middle.y + 34) < 0.001)
        let global = full.offsetBy(dx: -1512, dy: 33)
        for canvas in [portrait, landscape, keyboard] {
            for coverage in [full, content, side, body, terminal] {
                let view = WindowViewport(coverage: coverage, canvas: canvas, center: center, zoom: 1)
                checkPrecision(view)
                precondition((view.canvasPoint(forWindowPoint: header) != nil) == (coverage == full))
                for x in [coverage.minX + 0.001, coverage.midX, coverage.maxX - 0.001] {
                    for y in [coverage.minY + 0.001, coverage.midY, coverage.maxY - 0.001] {
                        let mac = CGPoint(x: x, y: y)
                        guard let pt = view.canvasPoint(forWindowPoint: mac),
                              let norm = view.streamPoint(pt),
                              let screen = WindowView.point(x: Float(norm.x), y: Float(norm.y),
                                  in: coverage.offsetBy(dx: global.minX, dy: global.minY)) else {
                            fatalError("Unreachable corner \(mac) \(coverage) \(canvas)")
                        }
                        precondition(abs(screen.x - x - global.minX) < 0.001 && abs(screen.y - y - global.minY) < 0.001)
                    }
                }
                for zoom in [1.01, 1.4, 2.5, 4.5] as [CGFloat] {
                    let enlarged = WindowViewport(coverage: coverage, canvas: canvas,
                                                  center: CGPoint(x: 0.2, y: 0.73), zoom: zoom)
                    checkPrecision(enlarged)
                    let mid = CGPoint(x: canvas.midX, y: canvas.midY)
                    let back = enlarged.canvasPoint(forWindowPoint: enlarged.windowPoint(mid)!)!
                    precondition(hypot(back.x - mid.x, back.y - mid.y) < 0.001)
                }
            }
        }
        // Crop the same full frame on the phone, including the title bar
        // offset. Pointer, scroll, caret and loupe agree on the same source.
        for source in [full, content, side, body, terminal] {
            let norm = CGRect(x: source.minX / full.width, y: source.minY / full.height,
                              width: source.width / full.width, height: source.height / full.height)
            let region = VideoRegion(bounds: norm)!
            let actual = region.coverage(in: full)
            precondition(abs(actual.midX - source.midX) < 0.001 && abs(actual.midY - source.midY) < 0.001)
            for fraction in [0.0001, 0.1, 0.45, 0.5, 0.92, 0.9999] as [Float] {
                let pt = region.videoPoint(x: fraction, y: 1 - fraction)!
                let onMac = WindowView.point(x: pt.x, y: pt.y, in: global)!
                precondition(abs(onMac.x - global.minX - source.minX - CGFloat(fraction) * source.width) < 0.001)
                precondition(abs(onMac.y - global.minY - source.minY - CGFloat(1 - fraction) * source.height) < 0.001)
                let caret = region.paneRect(CGRect(x: CGFloat(pt.x), y: CGFloat(pt.y), width: 0, height: 0.025))!
                precondition(abs(caret.minX - CGFloat(fraction)) < 0.00001 && caret.maxY <= 1.00001)
            }
            precondition(region.videoPoint(x: -0.1, y: 0.5) == nil)
            precondition(region.videoPoint(x: 0.5, y: 1) == nil)
            precondition(region.videoPoint(x: .nan, y: 0.5) == nil)
        }
        let right = VideoRegion(bounds: CGRect(x: 0.4, y: 0.1, width: 0.60000005, height: 0.9))!
        precondition(right.rect.maxX == 1)
        precondition(right.paneRect(CGRect(x: 0.1, y: 0.2, width: 0.05, height: 0.04)) == nil)
        precondition(right.paneRect(CGRect(x: 0.3, y: 0.5, width: 0.2, height: 0.1))?.minX == 0)
        for bounds in [CGRect.zero, .null, .infinite,
                       CGRect(x: 0, y: 0, width: -1, height: 1),
                       CGRect(x: -0.01, y: 0, width: 1, height: 1),
                       CGRect(x: 0.4, y: 0.7, width: 0.6, height: 0.31),
                       CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1)] {
            precondition(VideoRegion(bounds: bounds) == nil)
        }
        print("WindowViewportTests passed")
    }

    static func checkPrecision(_ view: WindowViewport) {
        let bottom = min(view.canvas.maxY, view.canvasPoint(CGPoint(x: 0.5, y: 1)).y)
        let x = view.canvas.midX
        var previous = -CGFloat.infinity
        for distance in stride(from: 70.0, through: 0.5, by: -0.5) {
            let finger = CGPoint(x: x, y: bottom - distance)
            guard let aim = view.precisionPoint(finger) else { preconditionFailure("Lost visible edge") }
            let actual = view.canvasPoint(aim)
            precondition(actual.y >= previous && actual.y <= finger.y)
            precondition(abs(actual.x - x) < 0.001)
            previous = actual.y
        }
        precondition(bottom - previous < 1)
        precondition(view.precisionPoint(CGPoint(x: x, y: bottom + 0.5)) == nil)
    }
}
