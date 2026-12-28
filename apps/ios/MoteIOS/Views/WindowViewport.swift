import CoreGraphics
import Foundation

/// Mac points use a top-left origin. The shader and input protocol share the
/// same normalized video coordinates, including any letterbox outside 0..<1.
struct WindowViewport {
    let coverage: CGRect
    let canvas: CGRect
    let visible: CGRect

    init(coverage: CGRect, canvas: CGRect, center: CGPoint, zoom: CGFloat) {
        self.coverage = coverage
        self.canvas = canvas
        let width = max(1, coverage.width), height = max(1, coverage.height)
        let fit = min(max(1, canvas.width) / width, max(1, canvas.height) / height)
        let scale = fit * min(4.5, max(1, zoom))
        let w = max(1, canvas.width) / (width * scale)
        let h = max(1, canvas.height) / (height * scale)
        func origin(_ center: CGFloat, _ span: CGFloat) -> CGFloat {
            span >= 1 ? (1 - span) / 2 : min(1 - span, max(0, center - span / 2))
        }
        visible = CGRect(x: origin(center.x, w), y: origin(center.y, h), width: w, height: h)
    }

    /// A proportional resize can leave the normalized crop unchanged.
    /// Match the physical drawable as well, using the layer's rounding.
    static func pixels(_ size: CGSize, scale: CGFloat) -> CGSize? {
        let w = (size.width * scale).rounded(), h = (size.height * scale).rounded()
        guard scale > 0, w.isFinite, h.isFinite, w > 1, h > 1 else { return nil }
        return CGSize(width: w, height: h)
    }

    func streamPoint(_ point: CGPoint) -> CGPoint? {
        guard !coverage.isEmpty, canvas.contains(point) else { return nil }
        let x = visible.minX + (point.x - canvas.minX) * visible.width / canvas.width
        let y = visible.minY + (point.y - canvas.minY) * visible.height / canvas.height
        guard (0..<1).contains(x), (0..<1).contains(y) else { return nil }
        return CGPoint(x: x, y: y)
    }

    func precisionPoint(_ finger: CGPoint, lift: CGFloat = 34) -> CGPoint? {
        // The finger itself must land on pixels, even when the reticle
        // would otherwise be lifted from a blank margin onto a real control.
        guard let stream = streamPoint(finger) else { return nil }
        // A fixed lift makes the last 34 screen points unreachable. Taper
        // toward the visible image edge, including cropped and letterboxed views.
        let remaining = min(1, visible.maxY) - stream.y
        let offset = min(max(0, lift) * visible.height / canvas.height, remaining / 2)
        return CGPoint(x: stream.x, y: max(0, visible.minY, stream.y - offset))
    }

    func canvasPoint(_ stream: CGPoint) -> CGPoint {
        CGPoint(x: canvas.minX + (stream.x - visible.minX) * canvas.width / visible.width,
                y: canvas.minY + (stream.y - visible.minY) * canvas.height / visible.height)
    }

    func windowPoint(_ point: CGPoint) -> CGPoint? {
        guard let stream = streamPoint(point) else { return nil }
        return CGPoint(x: coverage.minX + stream.x * coverage.width, y: coverage.minY + stream.y * coverage.height)
    }

    func canvasPoint(forWindowPoint point: CGPoint) -> CGPoint? {
        guard coverage.contains(point) else { return nil }
        let result = canvasPoint(CGPoint(x: (point.x - coverage.minX) / coverage.width,
                                         y: (point.y - coverage.minY) / coverage.height))
        return canvas.contains(result) ? result : nil
    }
}

enum KeyboardCanvas {
    /// Restore as soon as the *known* expanded bounds come back. Ignore
    /// intermediate keyboard heights, including a partially collapsed bar.
    static func restored(available: CGSize, before: CGSize?, typing: CGSize) -> Bool {
        guard available.width == typing.width else { return true } // rotation
        guard let before, before.width == available.width, before.height > typing.height else { return false }
        return abs(available.height - before.height) < 0.5
    }

    static func size(available: CGSize, editing: Bool, previous: CGSize?) -> CGSize {
        guard !editing, let previous, previous.width == available.width,
              previous.height > 1, previous.height < available.height else { return available }
        return previous
    }
}

/// The camera, loupe and gesture recognizers all work in pane coordinates.
/// Only this boundary knows which part of the live video contains the pane.
struct VideoRegion: Equatable, Sendable {
    static let full = VideoRegion(bounds: CGRect(x: 0, y: 0, width: 1, height: 1))!
    let rect: CGRect

    init?(bounds: CGRect) {
        // Allow rounding of normalized Float edges, never a partial pane.
        let epsilon: CGFloat = 0.000001
        guard bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.size.width > epsilon, bounds.size.height > epsilon,
              bounds.minX >= -epsilon, bounds.minY >= -epsilon,
              bounds.maxX <= 1 + epsilon, bounds.maxY <= 1 + epsilon else { return nil }
        rect = bounds.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    func coverage(in video: CGRect) -> CGRect {
        CGRect(x: video.minX + rect.minX * video.width, y: video.minY + rect.minY * video.height,
               width: rect.width * video.width, height: rect.height * video.height)
    }

    func videoPoint(x: Float, y: Float) -> (x: Float, y: Float)? {
        guard (0..<1).contains(x), (0..<1).contains(y) else { return nil }
        let u = Float(rect.minX + CGFloat(x) * rect.width)
        let v = Float(rect.minY + CGFloat(y) * rect.height)
        // Converting back to the wire's Float must not cross the next divider.
        guard u < Float(rect.maxX), v < Float(rect.maxY) else { return nil }
        return (u, v)
    }

    func paneRect(_ video: CGRect) -> CGRect? {
        // Insertion points can have zero width. A caret outside the pane must
        // not move the local camera or expose an adjacent panel.
        guard video.minX.isFinite, video.minY.isFinite, video.width.isFinite, video.height.isFinite,
              video.maxX >= rect.minX, video.maxY >= rect.minY,
              video.minX < rect.maxX, video.minY < rect.maxY else { return nil }
        let clipped = rect.intersection(video)
        guard !clipped.isNull else { return nil }
        return CGRect(x: (clipped.minX - rect.minX) / rect.width, y: (clipped.minY - rect.minY) / rect.height,
                      width: clipped.width / rect.width, height: clipped.height / rect.height)
    }
}

/// Mirrors the host's 2x / 2160 px cap. An explicit detail request is
/// still available in the menu even if the suggestion is suppressed.
enum ReadingDetail {
    static func useful(points: CGSize, sampledPixels: CGSize, zoom: CGFloat) -> Bool {
        guard zoom >= 1.25, min(points.width, points.height) > 0,
              min(sampledPixels.width, sampledPixels.height) > 0 else { return false }
        let scale = min(2, 2160 / max(points.width, points.height))
        return points.width * scale >= sampledPixels.width * 1.15 &&
               points.height * scale >= sampledPixels.height * 1.15
    }
}
