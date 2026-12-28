import Foundation
import CoreGraphics

/// The left edge is the only navigation gesture on the canvas. Magnification
/// changes how far a finger travels in Mac points, never what a drag means.
enum CanvasDrag {
    case pending, back, scroll

    static func classify(startX: CGFloat, translation: CGPoint) -> Self {
        let x = translation.x, y = abs(translation.y)
        guard hypot(x, y) >= 9 else { return .pending }
        return startX < 24 && x > 1.8 * y ? .back : .scroll
    }

    func shouldNavigate(translation: CGPoint, velocityX: CGFloat) -> Bool {
        let x = translation.x
        guard self == .back, x > 1.8 * abs(translation.y) else { return false }
        return x >= 90 || (x >= 32 && velocityX >= 600)
    }

    /// Clamp the stored center, not just the visible rectangle. Reversing
    /// direction at an edge should start moving the picture immediately.
    static func center(_ point: CGPoint, visible: CGSize) -> CGPoint {
        let x = min(1, visible.width) / 2, y = min(1, visible.height) / 2
        return CGPoint(x: min(1 - x, max(x, point.x)), y: min(1 - y, max(y, point.y)))
    }

    /// Carry the source point under the *old* midpoint to the new midpoint.
    /// Applying a pinch and a pan independently can clamp twice at a boundary.
    static func center(from: CGPoint, to: CGPoint, canvas: CGRect, before: CGRect, after: CGSize) -> CGPoint {
        let x = (from.x - canvas.midX) * before.width - (to.x - canvas.midX) * after.width
        let y = (from.y - canvas.midY) * before.height - (to.y - canvas.midY) * after.height
        return center(CGPoint(x: before.midX + x / max(1, canvas.width),
                              y: before.midY + y / max(1, canvas.height)), visible: after)
    }
}

/// A single sample for both fingers. Reversing the touch order has no effect.
struct CanvasPair {
    private(set) var midpoint: CGPoint
    private(set) var distance: CGFloat
    private var scaling = false

    init(_ a: CGPoint, _ b: CGPoint) {
        midpoint = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        distance = max(16, hypot(a.x - b.x, a.y - b.y))
    }

    /// Small changes in finger spacing during a pan should not zoom the view.
    /// Keep the original spacing until the accumulated change indicates a pinch.
    mutating func move(to next: Self, adjusting: Bool) -> (from: CGPoint, scale: CGFloat)? {
        let from = midpoint
        if abs(next.distance - distance) >= 5 { scaling = true }
        guard adjusting || scaling || hypot(next.midpoint.x - from.x, next.midpoint.y - from.y) >= 5 else {
            return nil
        }
        midpoint = next.midpoint
        guard scaling else { return (from, 1) }
        let scale = next.distance / distance
        distance = next.distance
        return (from, scale)
    }
}

/// A contact is bound to the already presented view, not a frame number.
/// Live video can advance without interrupting a scroll or precision press.
struct CanvasTarget: Equatable {
    let window: UInt32
    let pane: Int
    let stream: UInt64
    let revision: UInt64
    let generation: Int
    let editing: Bool
    let pixels: CGSize
    let coverage: CGRect
    let visible: CGRect
}

/// Keep one owner until all fingers lift. A brief two-finger tap is a right
/// click only if it didn't take over an existing drag, loupe or braking touch.
struct CanvasContact {
    static let holdTolerance: CGFloat = 9
    private enum Single { case pending, drag, hold, interrupted }
    private let braking: Bool
    private var single = Single.pending
    private var preview: (point: CGPoint, bounds: CGRect)?
    private(set) var multiple = false
    private(set) var cancelled = false
    private(set) var adjusting = false

    private let target: CanvasTarget?

    init(braking: Bool = false, target: CanvasTarget? = nil) {
        self.braking = braking
        self.target = target
    }

    /// A press on a pending drawable cannot become a click when it catches up.
    /// Even a temporary mismatch ends this contact permanently.
    mutating func validate(_ current: CanvasTarget?) -> Bool {
        guard !cancelled, let target, target == current else {
            cancel()
            return false
        }
        return true
    }

    var acceptsSingle: Bool { !multiple && !cancelled && single != .interrupted }
    var acceptsDrag: Bool { acceptsSingle && single != .hold }
    var acceptsHold: Bool { acceptsSingle && !braking && single != .drag }
    var acceptsTap: Bool { acceptsHold && single == .pending }
    var acceptsRightTap: Bool { multiple && !braking && single == .pending && !cancelled && !adjusting }

    mutating func drag() { single = .drag }
    /// Commit only a point the user could preview. UIKit may deliver a final
    /// jump on lift, a second contact before touchesBegan, or a resized view.
    mutating func hold(at point: CGPoint, in bounds: CGRect, fingers: Int,
                       began: Bool = false, commit: Bool = false) -> Bool {
        guard acceptsHold else { return false }
        guard fingers <= 1, bounds.contains(point),
              began ? preview == nil : preview?.bounds == bounds else {
            interruptSingle()
            return false
        }
        if commit {
            // The next touch sequence will create a fresh owner.
            interruptSingle()
            guard let preview else { return false }
            return hypot(point.x - preview.point.x, point.y - preview.point.y) <= Self.holdTolerance
        }
        single = .hold
        preview = (point, bounds)
        return true
    }
    // A recognizer can be cancelled before touchesBegan delivers the second
    // finger. Only system cancellation or extra fingers disallow the pair.
    mutating func interruptSingle() { single = .interrupted }
    mutating func join() { multiple = true }
    mutating func adjust() { adjusting = true }
    mutating func cancel() { cancelled = true }
}

/// Freeze the target and scale at touch-down. The host rounds each wheel event
/// to whole pixels. Keep fractional travel here, including across the hand-off
/// to momentum. A reference avoids invalidating the SwiftUI canvas each tick.
final class CanvasScroll {
    let anchor: CGPoint
    let window: UInt32
    let pane: Int
    let stream: UInt64
    private let scale: CGSize
    private enum Axis { case horizontal, vertical, both }
    private var axis: Axis
    private var turn: CGFloat = 0
    private var candidate: Axis?
    private var remainder = CGPoint.zero
    private var direction = CGPoint.zero

    init(anchor: CGPoint, window: UInt32, pane: Int, stream: UInt64, initial: CGPoint,
         coverage: CGSize, visible: CGSize, canvas: CGSize) {
        self.anchor = anchor
        self.window = window
        self.pane = pane
        self.stream = stream
        // Suppress small cross-axis jitter on lists. A diagonal drag can
        // still move both axes of a spreadsheet or timeline.
        let x = abs(initial.x), y = abs(initial.y)
        axis = y > 2.5 * x ? .vertical : x > 2.5 * y ? .horizontal : .both
        scale = CGSize(width: coverage.width * visible.width / max(1, canvas.width),
                       height: coverage.height * visible.height / max(1, canvas.height))
    }

    func pixels(for movement: CGPoint) -> CGPoint {
        // A diagonal start can settle into a list, and a table can turn a
        // corner. Accumulate point distances, independent of refresh rate.
        // Small off-axis samples erode evidence without losing a whole turn.
        let dx = abs(movement.x), dy = abs(movement.y)
        let dominant: Axis? = dx > 2.5 * dy ? .horizontal : dy > 2.5 * dx ? .vertical : nil
        if let dominant, dominant != axis {
            let distance = dominant == .horizontal ? movement.x : movement.y
            if candidate != dominant || distance * turn < 0 { turn = 0 }
            candidate = dominant
            turn += distance
            if abs(turn) >= 12 {
                axis = dominant
                candidate = nil
                turn = 0
                // Never replay suppressed drift or fling on the old axis.
                direction = .zero
                remainder = .zero
            }
        } else if turn != 0 {
            let remaining = max(0, abs(turn) - max(dx, dy) * 2)
            turn = turn < 0 ? -remaining : remaining
        }
        let delta = CGPoint(x: axis == .vertical ? 0 : movement.x, y: axis == .horizontal ? 0 : movement.y)
        if delta.x != 0 { direction.x = delta.x }
        if delta.y != 0 { direction.y = delta.y }
        let x = delta.x * scale.width + remainder.x
        let y = delta.y * scale.height + remainder.y
        let pixels = CGPoint(x: x.rounded(.toNearestOrEven), y: y.rounded(.toNearestOrEven))
        remainder = CGPoint(x: x - pixels.x, y: y - pixels.y)
        return pixels
    }

    /// Don't fling on a suppressed axis or in a stale direction after reversal.
    func release(_ speed: CGPoint) -> CGPoint {
        CGPoint(x: axis != .vertical && scale.width > 0 && direction.x * speed.x > 0 ? speed.x : 0,
                y: axis != .horizontal && scale.height > 0 && direction.y * speed.y > 0 ? speed.y : 0)
    }
}

/// Integrate exponential decay in phone points using the monotonic clock.
/// A late callback covers exactly the missing distance, except after a long
/// stall when jumping the document is worse than stopping.
struct CanvasMomentum {
    private static let decay: CGFloat = 6.5
    private let velocity: CGPoint
    private let duration: TimeInterval
    private var last: TimeInterval = 0

    init?(velocity: CGPoint) {
        let speed = hypot(velocity.x, velocity.y)
        guard speed.isFinite, speed >= 156 else { return nil }
        let limited = min(speed, 3_200)
        self.velocity = CGPoint(x: velocity.x * limited / speed, y: velocity.y * limited / speed)
        duration = log(limited / 40) / Self.decay
    }

    mutating func step(elapsed: TimeInterval) -> CGPoint? {
        guard elapsed >= last, elapsed - last <= 0.1, last < duration else { return nil }
        let end = min(duration, elapsed)
        let distance = (exp(-Self.decay * last) - exp(-Self.decay * end)) / Self.decay
        last = end
        return CGPoint(x: velocity.x * distance, y: velocity.y * distance)
    }
}

/// A square in *screen points* usually corresponds to a non-square source crop.
/// Keep the point in the center even near an edge, where the shader pads outside the video.
struct CanvasLoupe {
    let diameter: CGFloat
    let center: CGPoint
    let viewport: CGRect

    init(target: CGPoint, screen: CGPoint, canvas: CGSize, frame: CGSize, visible: CGSize) {
        let d: CGFloat = min(104, max(1, min(canvas.width, canvas.height) - 12))
        let margin = d / 2 + 6
        let fitsAbove = screen.y >= d + 18
        let sideShift = screen.x < canvas.width / 2 ? d : -d
        let x = screen.x + (fitsAbove ? 0 : sideShift)
        let y = fitsAbove ? screen.y - margin - 12 : screen.y
        diameter = d
        center = CGPoint(x: min(canvas.width - margin, max(margin, x)),
                         y: min(canvas.height - margin, max(margin, y)))
        let w: CGFloat = d * visible.width / (2 * max(1, frame.width))
        let h: CGFloat = d * visible.height / (2 * max(1, frame.height))
        let origin = CGPoint(x: target.x - w / 2, y: target.y - h / 2)
        viewport = CGRect(origin: origin, size: CGSize(width: w, height: h))
    }
}

#if os(iOS)
import SwiftUI
import UIKit

/// One hit target receives the entire touch sequence. UIKit cannot redirect
/// the first finger to an overlay once a second finger joins.
struct CanvasGestures: UIViewRepresentable {
    enum Event {
        case tap(CGPoint, right: Bool)
        case hover(CGPoint, commit: Bool, began: Bool = true)
        case pan(CGSize)
        case pinch(CGFloat, at: CGPoint)
        case transform(scale: CGFloat, from: CGPoint, to: CGPoint)
        case back(CGFloat, commit: Bool)
        case scroll(CGPoint, delta: CGPoint, releaseSpeed: CGPoint?)
        case cancel
    }

    var stopMomentum: () -> Bool
    var touching: (Bool) -> Void
    var target: (CGSize) -> CanvasTarget?
    var earlyTouch: () -> Void
    var send: (Event) -> Void

    func makeUIView(context: Context) -> Surface { Surface(actions: self) }
    func updateUIView(_ view: Surface, context: Context) { view.actions = self }

    final class Surface: UIView {
        var actions: CanvasGestures
        private var contact = CanvasContact()
        private var drag: CanvasDrag = .pending
        private var start = CGPoint.zero
        private var previous = CGPoint.zero
        private var pair: CanvasPair?

        init(actions: CanvasGestures) {
            self.actions = actions
            super.init(frame: .zero)
            isMultipleTouchEnabled = true
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
            hold.minimumPressDuration = 0.35
            hold.allowableMovement = CanvasContact.holdTolerance
            tap.require(toFail: hold)

            let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged))
            drag.maximumNumberOfTouches = 1
            let right = UITapGestureRecognizer(target: self, action: #selector(tapped))
            right.numberOfTouchesRequired = 2
            for recognizer in [tap, hold, drag, right] as [UIGestureRecognizer] {
                // Keep receiving the raw pair if a finger joins a recognized
                // one-finger gesture. Never let either recognizer resume it.
                recognizer.cancelsTouchesInView = false
                recognizer.delaysTouchesBegan = false
                addGestureRecognizer(recognizer)
            }
        }

        required init?(coder: NSCoder) { nil }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            let active = event?.touches(for: self) ?? touches
            if active.count == touches.count {
                actions.touching(true)
                contact = CanvasContact(braking: actions.stopMomentum(), target: currentTarget)
                drag = .pending
                previous = .zero
                pair = nil
                start = touches.first?.location(in: self) ?? .zero
            }
            guard active.count > 1 else { return }
            actions.send(.cancel)
            guard active.count == 2, !contact.multiple else {
                contact.cancel()
                pair = nil
                return
            }
            contact.join()
            let points = active.map { $0.location(in: self) }
            pair = CanvasPair(points[0], points[1])
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard !contact.cancelled, pair != nil,
                  let active = event?.touches(for: self), active.count == 2 else { return }
            let points = active.map { $0.location(in: self) }
            let next = CanvasPair(points[0], points[1])
            guard let movement = pair?.move(to: next, adjusting: contact.adjusting) else { return }
            contact.adjust()
            actions.send(.transform(scale: movement.scale, from: movement.from, to: next.midpoint))
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if (event?.touches(for: self)?.count ?? 0) <= touches.count { actions.touching(false) }
            pair = nil
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            actions.touching(false)
            contact.cancel()
            pair = nil
            actions.send(.cancel)
        }

        private var currentTarget: CanvasTarget? {
            // Auto Layout can already describe the end of a keyboard or
            // rotation animation while the pixels still move on screen.
            guard let window, let shown = layer.presentation(),
                  let screen = window.layer.presentation() else { return nil }
            let final = layer.convert(bounds, to: window.layer)
            let presented = shown.convert(shown.bounds, to: screen)
            let epsilon = 1 / window.screen.scale
            guard abs(final.minX - presented.minX) <= epsilon, abs(final.minY - presented.minY) <= epsilon,
                  abs(final.width - presented.width) <= epsilon, abs(final.height - presented.height) <= epsilon
            else { return nil }
            return actions.target(bounds.size)
        }

        private func validateTarget() -> Bool {
            let current = currentTarget
            guard contact.validate(current) else {
                actions.send(.cancel)
                return false
            }
            return true
        }

        @objc private func tapped(_ gr: UITapGestureRecognizer) {
            let right = gr.numberOfTouchesRequired == 2
            guard right ? contact.acceptsRightTap : contact.acceptsTap else { return }
            guard validateTarget() else { actions.earlyTouch(); return }
            actions.send(.tap(gr.location(in: self), right: right))
        }

        @objc private func held(_ gr: UILongPressGestureRecognizer) {
            guard contact.acceptsHold, validateTarget() else { return }
            switch gr.state {
            case .began, .changed, .ended:
                let point = gr.location(in: self)
                let began = gr.state == .began, commit = gr.state == .ended
                guard contact.hold(at: point, in: bounds, fingers: gr.numberOfTouches,
                                   began: began, commit: commit) else {
                    actions.send(.cancel)
                    return
                }
                actions.send(.hover(point, commit: commit, began: began))
            default:
                contact.interruptSingle()
                actions.send(.cancel)
            }
        }

        @objc private func dragged(_ gr: UIPanGestureRecognizer) {
            guard contact.acceptsDrag else { return }
            guard gr.state != .cancelled && gr.state != .failed else {
                contact.interruptSingle()
                actions.send(.cancel)
                return
            }
            contact.drag()
            // Use window coordinates while the workspace follows an edge swipe.
            let translation = gr.translation(in: window)
            if drag == .pending {
                drag = CanvasDrag.classify(startX: start.x, translation: translation)
            }
            let released = gr.state == .ended
            switch drag {
            case .pending: break
            case .back:
                let commit = released && drag.shouldNavigate(translation: translation, velocityX: gr.velocity(in: window).x)
                actions.send(.back(released ? 0 : max(0, translation.x), commit: commit))
            case .scroll:
                guard validateTarget() else { return }
                let delta = CGPoint(x: translation.x - previous.x, y: translation.y - previous.y)
                previous = translation
                actions.send(.scroll(start, delta: delta, releaseSpeed: released ? gr.velocity(in: window) : nil))
            }
        }
    }
}
#endif
