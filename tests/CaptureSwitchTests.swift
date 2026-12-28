// Synthetic NV12 frames only. No capture, window enumeration or networking.
import CoreGraphics
import CoreVideo
import Foundation
import ScreenCaptureKit

@main
enum CaptureSwitchTests {
    static func main() throws {
        checkDisplayIdentity()
        checkWindowIdentity()
        checkFrameAdmission()
        try checkStreamBoundaries()
        print("Capture identity, missing content, display reuse and independent HEVC / H.264 pane switches passed")
    }

    static func checkDisplayIdentity() {
        func display(_ id: UInt32 = 7, x: CGFloat = 0, width: Int = 2880,
                     rotation: Double = 0) -> CaptureDisplayKey {
            CaptureDisplayKey(id: id, bounds: CGRect(x: x, y: 0, width: 1440, height: 900),
                              pixelWidth: width, pixelHeight: 1800, rotation: rotation)
        }
        let cached = display()
        precondition(cached.canReuse(for: display(), age: 1))
        precondition(!cached.canReuse(for: display(), age: 5))
        precondition(!cached.canReuse(for: display(), age: -1))
        for changed in [display(8), display(x: -1440), display(width: 1440), display(rotation: 180)] {
            precondition(!cached.canReuse(for: changed, age: 1))
        }
        precondition(!cached.canReuse(for: CaptureDisplayKey.current(.window(7)), age: 1))
        precondition(!cached.canReuse(for: CaptureDisplayKey.current(
            .carved(display: 7, window: 3, pid: 42, frame: cached.bounds, dialog: nil)), age: 1))
    }

    static func checkWindowIdentity() {
        let frame = CGRect(x: -1200, y: 90, width: 950, height: 750)
        let base = CaptureWindow(id: 10, pid: 23, frame: frame)
        let modal = CGRect(x: -800, y: 120, width: 420, height: 300)
        let dialog = CaptureWindow(id: 11, pid: 23, frame: modal)
        let other = CaptureWindow(id: 12, pid: 23, frame: modal)
        func resolve(_ list: [CaptureWindow], crop: CGRect, dialog: CGRect? = nil) -> CGWindowID? {
            CaptureWindow.select(list, window: base.id, pid: base.pid, frame: frame,
                                 dialog: dialog, crop: crop)
        }
        precondition(resolve([base], crop: frame) == base.id)
        precondition(resolve([base], crop: .null) == nil)
        precondition(resolve([base], crop: frame.offsetBy(dx: 30, dy: 0)) == nil)
        precondition(resolve([.init(id: 10, pid: 21, frame: frame)], crop: frame) == nil)
        precondition(resolve([.init(id: 10, pid: 23, frame: frame.offsetBy(dx: -120, dy: 0))], crop: frame) == nil)
        precondition(resolve([base], crop: modal, dialog: modal) == base.id) // Inline
        precondition(resolve([base, dialog], crop: modal, dialog: modal) == dialog.id)
        precondition(resolve([base, dialog, other], crop: modal, dialog: modal) == nil)
        precondition(resolve([dialog], crop: modal, dialog: modal) == nil)
        precondition(resolve([base, dialog], crop: frame, dialog: modal) == nil)
        let outside = modal.offsetBy(dx: 800, dy: 0)
        let foreign = CaptureWindow(id: 14, pid: 99, frame: outside)
        precondition(resolve([base, foreign], crop: outside, dialog: outside) == nil)
        var info: [String: Any] = [kCGWindowNumber as String: dialog.id, kCGWindowOwnerPID as String: base.pid,
                                   kCGWindowIsOnscreen as String: true, kCGWindowSharingState as String: 1]
        precondition(CaptureWindow.allowsModal(dialog.id, pid: base.pid, record: info))
        precondition(!CaptureWindow.allowsModal(dialog.id, pid: foreign.pid, record: info))
        info[kCGWindowSharingState as String] = 0
        precondition(!CaptureWindow.allowsModal(dialog.id, pid: base.pid, record: info))
        precondition(!CaptureWindow.allowsModal(dialog.id, pid: base.pid, record: nil))
    }

    static func checkFrameAdmission() {
        var gate = CaptureFrameGate()
        precondition(gate.inspect(.idle, hasImage: false, hasContent: false) == .skip)
        precondition(gate.inspect(.started, hasImage: false, hasContent: false) == .skip)
        precondition(!gate.confirmed)
        precondition(gate.inspect(.complete, hasImage: true, hasContent: true) == .deliver)
        precondition(gate.confirmed)
        precondition(gate.inspect(.idle, hasImage: false, hasContent: false) == .skip)
        precondition(gate.inspect(.complete, hasImage: false, hasContent: false) == .revoke)
        gate = CaptureFrameGate()
        precondition(gate.inspect(nil, hasImage: true, hasContent: true) == .skip)
        precondition(gate.inspect(nil, hasImage: true, hasContent: true) == .revoke)
        for status: SCFrameStatus in [.blank, .suspended, .stopped] {
            gate = CaptureFrameGate()
            precondition(gate.inspect(status, hasImage: true, hasContent: true) == .revoke)
        }
        gate = CaptureFrameGate()
        precondition(gate.inspect(.started, hasImage: true, hasContent: false) == .skip)
        precondition(gate.inspect(.complete, hasImage: true, hasContent: false) == .skip)
        precondition(!gate.confirmed)
        precondition(gate.inspect(.complete, hasImage: true, hasContent: true) == .deliver)
        precondition(gate.inspect(.complete, hasImage: true, hasContent: false) == .revoke)
        let area = CGRect(x: 0, y: 0, width: 640, height: 480)
        precondition(ScreenCaptureManager.hasCaptureArea([.contentRect: area.dictionaryRepresentation]))
        precondition(!ScreenCaptureManager.hasCaptureArea([.boundingRect: CGRect.zero.dictionaryRepresentation]))
        precondition(!ScreenCaptureManager.hasCaptureArea([.contentRect: "invalid"]))

        let matte = CaptureMatte()
        for y in [16, 128, 235] { precondition(matte.containsWindow(solid(width: 640, luma: y))) }
        let image = solid(width: 640, luma: matte.y)
        CVPixelBufferLockBaseAddress(image, [])
        let uv = CVPixelBufferGetBaseAddressOfPlane(image, 1)!.assumingMemoryBound(to: UInt8.self)
        let rowStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
        for row in 0..<CVPixelBufferGetHeightOfPlane(image, 1) {
            for col in 0..<CVPixelBufferGetWidthOfPlane(image, 1) {
                uv[row * rowStride + 2 * col] = UInt8(matte.cb + 1)
                uv[row * rowStride + 2 * col + 1] = UInt8(matte.cr - 1)
            }
        }
        // A patch the size of a cursor cannot make a matte-only frame valid.
        for row in 110..<130 { memset(uv + row * rowStride + 300, 128, 40) }
        CVPixelBufferUnlockBaseAddress(image, [])
        precondition(!matte.containsWindow(image))
    }

    final class Frames: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [EncodedVideoFrame] = []
        func record(_ frame: EncodedVideoFrame) { lock.withLock { frames.append(frame) } }
        var snapshot: [EncodedVideoFrame] { lock.withLock { frames } }
    }

    static func checkStreamBoundaries() throws {
        var previous: LowLatencyVideoEncoder?
        var outputs: [Frames] = []
        var lastGOP: UInt16?
        let formats: [(VideoCodecChoice, Int, Int32, Bool)] = [
            (.hevc, 640, 60, false), (.hevc, 640, 60, true), (.hevc, 640, 60, true),
            (.hevc, 672, 60, false), (.hevc, 672, 30, false), (.h264, 672, 30, false),
            (.h264, 672, 30, true), (.h264, 672, 30, true)
        ]
        for (index, format) in formats.enumerated() {
            let (codec, width, fps, reuse) = format
            let timestamp = UInt64(index + 1) * 1_000_000
            let output = Frames()
            let encoder = try LowLatencyVideoEncoder(width: Int32(width), height: 480, fps: fps,
                                                     codec: codec, reusing: previous) { output.record($0) }
            precondition(encoder.pendingResume == reuse)
            let luma = index.isMultiple(of: 2) ? 40 : 205
            let image = solid(width: width, luma: luma)
            // A late old callback must not consume the new encoder's IDR.
            previous?.encode(pixelBuffer: image, captureTimestampUs: timestamp - 1)
            previous?.flush()
            encoder.encode(pixelBuffer: image, captureTimestampUs: timestamp)
            encoder.encode(pixelBuffer: image, captureTimestampUs: timestamp + 33_334)
            encoder.flush(retiring: true)
            encoder.encode(pixelBuffer: image, captureTimestampUs: timestamp + 66_667)
            encoder.flush()
            let frames = output.snapshot
            precondition(frames.map(\.captureTimestampUs) == [timestamp, timestamp + 33_334])
            precondition(frames.map(\.frameId) == [0, 1] && frames[0].isKeyframe)
            precondition(frames[0].gopId != UInt16.max)
            if let lastGOP { precondition(frames[0].gopId > lastGOP) }
            lastGOP = frames[1].gopId
            checkFirstFrame(frames[0], luma: luma)
            outputs.append(output)
            previous = encoder
        }
        precondition(outputs.allSatisfy { $0.snapshot.count == 2 })
    }

    static func solid(width: Int, luma: Int) -> CVPixelBuffer {
        var image: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        precondition(CVPixelBufferCreate(nil, width, 480, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         attrs, &image) == kCVReturnSuccess)
        guard let image else { fatalError("No synthetic image") }
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        for plane in 0..<2 {
            let bytes = CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane)
            memset(CVPixelBufferGetBaseAddressOfPlane(image, plane)!, plane == 0 ? Int32(luma) : 128, bytes)
        }
        return image
    }

    static func checkFirstFrame(_ frame: EncodedVideoFrame, luma: Int) {
        // A new decoder has no previous parameter sets or reference pictures.
        let decoded = DispatchSemaphore(value: 0)
        let decoder = LowLatencyVideoDecoder(codec: frame.codec) { result in
            let image = result.pixelBuffer
            CVPixelBufferLockBaseAddress(image, .readOnly)
            let value = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.load(as: UInt8.self)
            CVPixelBufferUnlockBaseAddress(image, .readOnly)
            precondition(abs(Int(value) - luma) < 12, "Wrong crop")
            decoded.signal()
        }
        precondition(decoder.decode(annexBData: frame.annexBData, frameId: frame.frameId,
                                    captureTimestampUs: frame.captureTimestampUs))
        withExtendedLifetime(decoder) {
            precondition(decoded.wait(timeout: .now() + 3) == .success, "First frame depends on old stream")
        }
    }
}
