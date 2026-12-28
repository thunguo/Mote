// swiftc apps/ios/MoteIOS/Views/CanvasGestures.swift tests/CanvasGestureTests.swift -o /tmp/mote-gestures && /tmp/mote-gestures
import Foundation
import CoreGraphics

@main
struct CanvasGestureTests {
    static func main() {
        testOwnership()
        testPresentedTarget()
        testPrecisionRelease()
        testScroll()
        testMomentum()
        testTransform()
        func classify(_ x: CGFloat, _ y: CGFloat, start: CGFloat = 80) -> CanvasDrag {
            CanvasDrag.classify(startX: start, translation: CGPoint(x: x, y: y))
        }
        precondition(classify(5, 5) == .pending)
        precondition(classify(10, 2) == .scroll)
        precondition(classify(12, 2, start: 5) == .back)
        precondition(classify(-18, 2, start: 5) == .scroll)
        precondition(classify(12, 10, start: 5) == .scroll)
        precondition(classify(12, 10) == .scroll)
        precondition(classify(1, -24) == .scroll)
        precondition(classify(120, 1, start: 24) == .scroll)
        precondition(!CanvasDrag.back.shouldNavigate(translation: CGPoint(x: 120, y: 80), velocityX: 800))
        precondition(!CanvasDrag.back.shouldNavigate(translation: CGPoint(x: 15, y: 2), velocityX: 1_000))
        precondition(CanvasDrag.back.shouldNavigate(translation: CGPoint(x: 32, y: 0), velocityX: 650))
        precondition(CanvasDrag.back.shouldNavigate(translation: CGPoint(x: 95, y: 4), velocityX: 0))
        precondition(!CanvasDrag.scroll.shouldNavigate(translation: CGPoint(x: -120, y: 5), velocityX: -900))
        precondition(!CanvasDrag.scroll.shouldNavigate(translation: CGPoint(x: 120, y: 5), velocityX: 900))
        let center = CanvasDrag.center(CGPoint(x: -1, y: 2), visible: CGSize(width: 0.6, height: 1.5))
        precondition(center == CGPoint(x: 0.3, y: 0.5))

        let size = CGSize(width: 390, height: 680)
        let bounds = CGRect(origin: .zero, size: size)
        for target in [CGPoint.zero, CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1, y: 1)] {
            let screen = CGPoint(x: target.x * size.width, y: target.y * size.height)
            let lens = CanvasLoupe(target: target, screen: screen, canvas: size, frame: size,
                                   visible: CGSize(width: 0.6, height: 1))
            let radius = lens.diameter / 2
            precondition(bounds.insetBy(dx: radius, dy: radius).contains(lens.center))
            precondition(abs(lens.viewport.midX - target.x) < 0.00001)
            precondition(abs(lens.viewport.midY - target.y) < 0.00001)
            precondition(abs(lens.viewport.width * size.width / 0.6 - radius) < 0.00001)
            precondition(abs(lens.viewport.height * size.height - radius) < 0.00001)
        }
        print("Canvas ownership, scrolling, inertia, zoom and loupe tests passed")
    }

    static func testPresentedTarget() {
        let display = CGSize(width: 1206, height: 2001)
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        func view(window: UInt32 = 21, stream: UInt64 = 10, pane: Int = 1,
                  revision: UInt64 = 4, generation: Int = 1, keyboard: Bool = false,
                  pixels: CGSize? = nil, visible: CGRect? = nil, coverage: CGRect? = nil) -> CanvasTarget {
            CanvasTarget(window: window, pane: pane, stream: stream, revision: revision,
                         generation: generation, editing: keyboard, pixels: pixels ?? display,
                         coverage: coverage ?? full, visible: visible ?? full)
        }
        var pending = CanvasContact(target: nil)
        precondition(!pending.validate(view()) && !pending.acceptsTap)
        var steady = CanvasContact(target: view())
        for _ in 0..<20 { precondition(steady.validate(view())) }
        precondition(steady.acceptsTap)
        let changed: [CanvasTarget?] = [
            nil, view(window: 22), view(stream: 11), view(pane: 2),
            view(revision: 6), // back to same pane after two quick switches
            view(keyboard: true), view(generation: 3), // keyboard shown and hidden
            view(pixels: CGSize(width: 2001, height: 1206)),
            view(pixels: CGSize(width: 1206, height: 2175)), // missing bottom row
            view(visible: full.insetBy(dx: 0.1, dy: 0.1)), view(coverage: full.offsetBy(dx: 1, dy: 0))
        ]
        for target in changed {
            var press = CanvasContact(target: view())
            precondition(!press.validate(target))
            precondition(!press.validate(view())) // no replay after the original view reappears
            precondition(!press.acceptsTap && !press.acceptsDrag && !press.acceptsHold)
            press.join()
            precondition(!press.acceptsRightTap)
        }
    }

    static func testOwnership() {
        var touch = CanvasContact(braking: true)
        precondition(touch.acceptsSingle && !touch.acceptsTap && !touch.acceptsHold)
        touch.join()
        precondition(!touch.acceptsRightTap)
        touch = CanvasContact()
        precondition(touch.acceptsTap && touch.acceptsHold)
        touch.drag()
        precondition(!touch.acceptsTap && !touch.acceptsHold)
        touch.join()
        precondition(!touch.acceptsSingle && !touch.acceptsRightTap && !touch.acceptsHold)
        // UIKit can cancel a recognizer before the view receives finger two.
        // The pair remains eligible for local transforms, never for a click.
        for holding in [true, false] {
            touch = CanvasContact()
            if holding {
                precondition(touch.hold(at: .zero, in: CGRect(x: 0, y: 0, width: 50, height: 50),
                                        fingers: 1, began: true))
                precondition(!touch.acceptsDrag && touch.acceptsHold)
            } else {
                touch.drag()
                precondition(!touch.acceptsHold && touch.acceptsDrag)
            }
            touch.interruptSingle()
            precondition(!touch.acceptsSingle && !touch.acceptsTap)
            touch.join()
            precondition(!touch.cancelled && !touch.acceptsRightTap && !touch.acceptsSingle)
            touch.cancel()
            precondition(touch.cancelled && !touch.acceptsRightTap)
        }
        touch = CanvasContact()
        touch.join()
        precondition(touch.acceptsRightTap && !touch.acceptsTap)
        touch.adjust()
        precondition(!touch.acceptsRightTap && !touch.acceptsSingle)
        touch = CanvasContact()
        touch.cancel()
        precondition(!touch.acceptsTap && !touch.acceptsSingle && !touch.acceptsHold)
    }

    static func testPrecisionRelease() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 600)
        let start = CGPoint(x: 20, y: 40)
        let aim = CGPoint(x: 112, y: 105)
        func preview() -> CanvasContact {
            var touch = CanvasContact()
            precondition(touch.hold(at: start, in: bounds, fingers: 1, began: true))
            precondition(touch.hold(at: aim, in: bounds, fingers: 1))
            return touch
        }
        var touch = preview()
        precondition(touch.hold(at: CGPoint(x: 115, y: 101), in: bounds, fingers: 0, commit: true))
        precondition(!touch.hold(at: aim, in: bounds, fingers: 0, commit: true))
        precondition(!touch.acceptsTap)
        for (point, frame, fingers, commit) in [
            (CGPoint(x: 120, y: 113), bounds, 0, true),
            (CGPoint(x: -1, y: 100), bounds, 1, false),
            (aim, bounds.insetBy(dx: 0, dy: 10), 1, false),
            (aim, bounds, 2, true)
        ] {
            touch = preview()
            precondition(!touch.hold(at: point, in: frame, fingers: fingers, commit: commit))
            precondition(!touch.hold(at: aim, in: bounds, fingers: 0, commit: true))
            touch.join()
            precondition(!touch.cancelled && !touch.acceptsRightTap)
        }
        touch = preview()
        touch.join()
        precondition(!touch.hold(at: aim, in: bounds, fingers: 1, commit: true))
        precondition(!touch.acceptsRightTap)
    }

    static func testScroll() {
        // A 1200x900 pt window fills the 400 pt width. The remaining height
        // is letterboxed. Scaling the view 3x must divide both deltas by 3.
        func scroll(_ initial: CGPoint, zoom: CGFloat) -> CanvasScroll {
            CanvasScroll(anchor: CGPoint(x: 0.25, y: 0.75), window: 7, pane: 1, stream: 2,
                         initial: initial, coverage: CGSize(width: 1200, height: 900),
                         visible: CGSize(width: 1 / zoom, height: 2 / zoom),
                         canvas: CGSize(width: 400, height: 600))
        }
        let horizontal = CGPoint(x: -12, y: 1)
        let full = scroll(horizontal, zoom: 1)
        precondition(full.pixels(for: horizontal) == CGPoint(x: -36, y: 0))
        precondition(full.release(CGPoint(x: -800, y: 200)) == CGPoint(x: -800, y: 0))
        precondition(full.pixels(for: CGPoint(x: 3, y: 0)) == CGPoint(x: 9, y: 0))
        precondition(full.release(CGPoint(x: -800, y: 0)) == .zero)
        let zoomed = scroll(horizontal, zoom: 3)
        precondition(zoomed.pixels(for: horizontal) == CGPoint(x: -12, y: 0))
        let vertical = CGPoint(x: 1, y: -16)
        precondition(scroll(vertical, zoom: 1).pixels(for: vertical) == CGPoint(x: 0, y: -48))
        precondition(scroll(vertical, zoom: 3).pixels(for: vertical) == CGPoint(x: 0, y: -16))

        let turning = scroll(vertical, zoom: 1)
        for _ in 0..<10 {
            precondition(turning.pixels(for: CGPoint(x: 6, y: 0)) == .zero)
            precondition(turning.pixels(for: CGPoint(x: -6, y: 0)) == .zero)
        }
        precondition(turning.pixels(for: vertical).x == 0)
        precondition(turning.pixels(for: CGPoint(x: 7, y: 1)) == CGPoint(x: 0, y: 3))
        precondition(turning.pixels(for: CGPoint(x: 7, y: 1)) == CGPoint(x: 21, y: 0))
        precondition(turning.release(CGPoint(x: 800, y: -500)) == CGPoint(x: 800, y: 0))
        precondition(turning.pixels(for: vertical) == CGPoint(x: 0, y: -48))
        precondition(turning.release(CGPoint(x: 800, y: -500)) == CGPoint(x: 0, y: -500))

        // A slightly diagonal start should not give a vertical list sideways inertia.
        let list = scroll(CGPoint(x: 7, y: -9), zoom: 3)
        _ = list.pixels(for: CGPoint(x: 1, y: -7))
        _ = list.pixels(for: CGPoint(x: 0.5, y: -0.5))
        precondition(list.pixels(for: CGPoint(x: 2, y: -6)) == CGPoint(x: 0, y: -6))
        precondition(list.release(CGPoint(x: 600, y: -500)) == CGPoint(x: 0, y: -500))
        _ = list.pixels(for: CGPoint(x: 8, y: 0))
        _ = list.pixels(for: CGPoint(x: 0.5, y: 1))
        precondition(list.pixels(for: CGPoint(x: 6, y: 1)) == CGPoint(x: 6, y: 0))
        precondition(list.release(CGPoint(x: 400, y: 900)) == CGPoint(x: 400, y: 0))

        let diagonal = scroll(CGPoint(x: -8, y: 9), zoom: 4)
        var total = CGPoint.zero
        for _ in 0..<100 {
            let delta = diagonal.pixels(for: CGPoint(x: -0.2, y: 0.32))
            total.x += delta.x
            total.y += delta.y
        }
        precondition(total == CGPoint(x: -15, y: 24))
        // If a half pixel is pending, moving along the other axis can't
        // toggle it back and forth.
        let slow = scroll(CGPoint(x: 8, y: 9), zoom: 3)
        _ = slow.pixels(for: CGPoint(x: -0.5, y: 0.5))
        for _ in 0..<10 { precondition(slow.pixels(for: CGPoint(x: 1, y: 0)).y == 0) }
    }

    static func testMomentum() {
        precondition(CanvasMomentum(velocity: CGPoint(x: -90, y: 60)) == nil)
        precondition(CanvasMomentum(velocity: CGPoint(x: CGFloat.infinity, y: 10)) == nil)
        var stalled = CanvasMomentum(velocity: CGPoint(x: 0, y: -2000))!
        precondition(stalled.step(elapsed: 0.2) == nil)

        func distance(_ intervals: [Double], velocity: CGPoint) -> CGPoint {
            var motion = CanvasMomentum(velocity: velocity)!
            var total = CGPoint.zero, time = 0.0
            for i in 0..<200 {
                time += intervals[i % intervals.count]
                guard let d = motion.step(elapsed: time) else { return total }
                total.x += d.x
                total.y += d.y
            }
            preconditionFailure("Inertia did not stop")
        }
        let velocity = CGPoint(x: -900, y: 1200)
        let baseline = distance([1.0 / 60], velocity: velocity)
        precondition(baseline.x < 0 && baseline.y > 0 && abs(baseline.x / baseline.y + 0.75) < 1e-8)
        for intervals in [[1.0 / 120], [1.0 / 30], [0.020, 0.008, 0.045, 0.017]] {
            let actual = distance(intervals, velocity: velocity)
            precondition(hypot(actual.x - baseline.x, actual.y - baseline.y) < 1e-8)
        }
        let fast = distance([0.016], velocity: CGPoint(x: 0, y: -100_000))
        precondition(fast.y < -400 && fast.y > -500 && fast.x == 0)
    }

    static func testTransform() {
        let a = CGPoint(x: 120, y: 180), b = CGPoint(x: 200, y: 180)
        let pair = CanvasPair(a, b)
        var gesture = pair
        precondition(gesture.move(to: CanvasPair(b, a), adjusting: false) == nil)
        precondition(gesture.move(to: CanvasPair(CGPoint(x: 121, y: 182), b), adjusting: false) == nil)
        let next = CanvasPair(CGPoint(x: 150, y: 220), CGPoint(x: 310, y: 220))
        let pinch = gesture.move(to: next, adjusting: false)!
        precondition(pinch.scale == 2 && pinch.from == pair.midpoint)
        // Pan with 2pt of spacing jitter, then pinch without lifting.
        gesture = pair
        let pan = CanvasPair(CGPoint(x: 130, y: 180), CGPoint(x: 212, y: 180))
        precondition(gesture.move(to: pan, adjusting: false)?.scale == 1)
        let combined = gesture.move(to: next, adjusting: true)!
        precondition(combined.scale == 2 && combined.from == pan.midpoint)
        let reverse = CanvasPair(CGPoint(x: 151, y: 220), CGPoint(x: 309, y: 220))
        precondition(gesture.move(to: reverse, adjusting: true)?.scale == 158.0 / 160)
        let canvas = CGRect(x: 0, y: 0, width: 400, height: 600)
        let before = CGRect(x: 0.15, y: 0.1, width: 0.7, height: 0.8)
        let after = CGSize(width: before.width / 2, height: before.height / 2)
        let center = CanvasDrag.center(from: pair.midpoint, to: next.midpoint,
                                       canvas: canvas, before: before, after: after)
        let source = CGPoint(x: before.minX + pair.midpoint.x * before.width / canvas.width,
                             y: before.minY + pair.midpoint.y * before.height / canvas.height)
        precondition(abs(center.x + (next.midpoint.x / canvas.width - 0.5) * after.width - source.x) < 1e-8)
        precondition(abs(center.y + (next.midpoint.y / canvas.height - 0.5) * after.height - source.y) < 1e-8)
        let translated = CanvasDrag.center(from: a, to: b, canvas: canvas, before: before, after: before.size)
        precondition(abs(translated.x - 0.36) < 1e-8 && translated.y == 0.5)
    }
}
