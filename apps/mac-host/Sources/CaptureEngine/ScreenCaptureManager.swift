import CoreAudio
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

public enum CaptureTarget: Sendable {
    case window(CGWindowID)
    case display(CGDirectDisplayID)
    case carved(display: CGDirectDisplayID, window: CGWindowID, pid: pid_t, frame: CGRect, dialog: CGRect?)
}

/// Only the display descriptor is reusable. Window lists, filters, source
/// rectangles, streams and their callbacks always belong to one capture.
struct CaptureDisplayKey: Equatable {
    let id: CGDirectDisplayID
    let bounds: CGRect
    let pixelWidth: Int
    let pixelHeight: Int
    let rotation: Double

    static func current(_ target: CaptureTarget) -> Self? {
        guard case .display(let id) = target, CGDisplayIsActive(id) != 0,
              let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        return Self(id: id, bounds: CGDisplayBounds(id), pixelWidth: mode.pixelWidth,
                    pixelHeight: mode.pixelHeight, rotation: CGDisplayRotation(id))
    }

    func canReuse(for current: Self?, age: TimeInterval) -> Bool {
        current == self && age >= 0 && age < 5
    }
}

public enum CaptureEngineError: Error, LocalizedError {
    case targetNotFound
    case permissionDenied
    case invalidSourceRect
    case unavailableContent

    public var errorDescription: String? {
        switch self {
        case .targetNotFound: return "Requested window or display could not be found"
        case .permissionDenied: return "Screen Recording permission is required"
        case .invalidSourceRect: return "The selected capture area must be finite and nonempty"
        case .unavailableContent: return "The selected window could not be verified for sharing"
        }
    }
}

/// A new shareable-window snapshot is required even for a same-size pane switch.
/// All geometry here is global, in points. Do not infer ownership from a title.
struct CaptureWindow {
    let id: CGWindowID
    let pid: pid_t
    let frame: CGRect

    func matches(_ expected: CGRect) -> Bool {
        abs(frame.minX - expected.minX) <= 2 && abs(frame.minY - expected.minY) <= 2
            && abs(frame.width - expected.width) <= 2 && abs(frame.height - expected.height) <= 2
    }

    /// The host checks the document's sharing mode. A detached modal can have
    /// a stricter policy of its own, even when listed in SCShareableContent.
    static func allowsModal(_ id: CGWindowID, pid: pid_t, record: [String: Any]?) -> Bool {
        guard let record, record[kCGWindowNumber as String] as? CGWindowID == id,
              record[kCGWindowOwnerPID as String] as? pid_t == pid,
              record[kCGWindowIsOnscreen as String] as? Bool == true,
              let sharing = record[kCGWindowSharingState as String] as? Int else { return false }
        return sharing == 1 || sharing == 2
    }

    static func select(_ candidates: [Self], window: CGWindowID, pid: pid_t,
                       frame: CGRect, dialog: CGRect?, crop: CGRect) -> CGWindowID? {
        guard pid > 0, window != 0, !crop.isEmpty, !crop.isInfinite,
              let owner = candidates.first(where: { $0.id == window && $0.pid == pid }),
              owner.matches(frame) else { return nil }
        if let dialog {
            // The AX modal must have already been bound to this document by
            // the caller. A separate sheet is captured alone, never alongside
            // an arbitrary set of other windows belonging to its application.
            guard dialog.contains(crop) else { return nil }
            let matches = candidates.filter { $0.id != window && $0.pid == pid && $0.matches(dialog) }
            if !matches.isEmpty {
                guard matches.count == 1, !owner.matches(dialog) else { return nil }
                return matches[0].id
            }
        }
        // Inline sheets occupy a subregion of the original window.
        return owner.frame.insetBy(dx: -2, dy: -2).contains(crop) ? window : nil
    }
}

/// NV12 has no alpha plane. Supply a per-stream colored matte and reject
/// frames dominated by that matte, including frames with only a visible cursor.
/// Uniform black, white and static documents are ordinary valid content.
final class CaptureMatte: Sendable {
    let color: CGColor
    let y: Int
    let cb: Int
    let cr: Int

    init() {
        let bright = Double.random(in: 0.32...0.52)
        let dim = Double.random(in: 0.02...0.08)
        let (r, g, b) = Bool.random() ? (bright, dim, dim) : (dim, dim, bright)
        color = CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
        // Video-range Rec. 709, matching the configured stream.
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        y = Int((16 + 219 * luma).rounded())
        cb = Int((128 + 112 * (b - luma) / (1 - 0.0722)).rounded())
        cr = Int((128 + 112 * (r - luma) / (1 - 0.2126)).rounded())
    }

    func containsWindow(_ buffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 1)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 1)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        guard width >= 5, height >= 5,
              let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self)
        else { return false }
        var content = 0
        for row in 0..<5 {
            let j = (2 * row + 1) * height / 10
            for col in 0..<5 {
                let i = (2 * col + 1) * width / 10
                let offset = j * uvStride + 2 * i
                if abs(Int(uv[offset]) - cb) > 8 || abs(Int(uv[offset + 1]) - cr) > 8
                    || abs(Int(luma[2 * (j * yStride + i)]) - y) > 8 {
                    content += 1
                    if content >= 13 { return true }
                }
            }
        }
        return false
    }
}

struct CaptureFrameGate {
    enum Decision { case skip, deliver, revoke }
    private(set) var confirmed = false
    private var missing = 0

    mutating func inspect(_ status: SCFrameStatus?, hasImage: Bool, hasContent: Bool) -> Decision {
        switch status {
        case .idle: return .skip // A static display needs no new frame.
        case .blank, .suspended, .stopped: return .revoke
        case .complete, .started:
            if hasImage {
                // Stage Manager may expose the empty backdrop first. Keep
                // input locked until a real frame or the first-frame deadline.
                guard hasContent else { return confirmed ? .revoke : .skip }
                confirmed = true
                return .deliver
            }
        default: break
        }
        // Some starts have an empty leading packet. Once a frame has been
        // published, never leave that picture interactive on malformed input.
        missing += 1
        return confirmed || missing >= 2 ? .revoke : .skip
    }
}

/// Zero-copy ScreenCaptureKit manager supporting BOTH:
/// 1. GPU-accelerated `sourceRect` live visual column carving
/// 2. Driverless 48 kHz stereo system audio capture (`capturesAudio = true`, excluding Mote itself)
///    including ultra-low-overhead audio-only mode when iOS switches to Terminal / Files / Home.
public final class ScreenCaptureManager: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let sampleQueue = DispatchQueue(label: "mote.sck.samples", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "mote.sck.audio", qos: .userInteractive)
    private var stream: SCStream?
    private var onFrame: (@Sendable (CVPixelBuffer, UInt64) -> Void)?
    private var onAudioPCM: (@Sendable (Data, UInt64) -> Void)?
    private var onUnavailable: (@Sendable () -> Void)?
    private var matte: CaptureMatte?
    private var gate = CaptureFrameGate()
    private let stateLock = NSLock()
    private var videoConfig: SCStreamConfiguration?
    private var cachedDisplay: (key: CaptureDisplayKey, display: SCDisplay, time: TimeInterval)?

    public static func listShareableWindows() async throws -> [SCWindow] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        return content.windows.filter { win in
            win.windowLayer == 0
                && win.frame.width >= 100
                && win.frame.height >= 100
                && win.owningApplication != nil
        }
    }

    /// A missing sourceRect captures the entire display. Even narrow manual
    /// panels must use their exact bounds, or fail before starting capture.
    static func setSourceRect(_ rect: CGRect?, on config: SCStreamConfiguration) throws {
        guard let rect else { return }
        guard !rect.isNull, !rect.isInfinite, !rect.isEmpty,
              rect.origin.x >= 0, rect.origin.y >= 0, rect.size.width > 0, rect.size.height > 0,
              rect.maxX.isFinite, rect.maxY.isFinite else { throw CaptureEngineError.invalidSourceRect }
        config.sourceRect = rect
    }

    public func start(
        target: CaptureTarget,
        sourceRect: CGRect? = nil,
        width: Int,
        height: Int,
        fps: Int = 60,
        capturesAudio: Bool = false,
        onFrame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
        onAudioPCM: (@Sendable (Data, UInt64) -> Void)? = nil,
        onUnavailable: @escaping @Sendable () -> Void = {}
    ) async throws {
        let cfg = SCStreamConfiguration()
        try Self.setSourceRect(sourceRect, on: cfg)
        await stop()

        cfg.width = max(64, (width + 1) & ~1)
        cfg.height = max(64, (height + 1) & ~1)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.showsCursor = true
        // Leave a spare surface while the encoder owns its reference and
        // input frames. This is a capture pool, not a playback buffer.
        cfg.queueDepth = 4

        if capturesAudio {
            cfg.capturesAudio = true
            cfg.sampleRate = 48_000
            cfg.channelCount = 2
            cfg.excludesCurrentProcessAudio = true
        }

        func startVideo(_ filter: SCContentFilter, matte: CaptureMatte? = nil) async throws {
            let newStream = SCStream(filter: filter, configuration: cfg, delegate: self)
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            if capturesAudio {
                try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            }
            stateLock.withLock {
                self.stream = newStream
                self.videoConfig = cfg
                self.onFrame = onFrame
                self.onAudioPCM = capturesAudio ? onAudioPCM : nil
                self.onUnavailable = matte == nil ? nil : onUnavailable
                self.matte = matte
                self.gate = CaptureFrameGate()
            }
            try await begin(newStream)
            if let matte {
                sampleQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, let pending = self.stateLock.withLock({
                        self.matte === matte ? self.stream : nil
                    }) else { return }
                    self.revoke(pending, onlyIfUnconfirmed: true)
                }
            }
        }

        let key = CaptureDisplayKey.current(target)
        let now = ProcessInfo.processInfo.systemUptime
        let cached = stateLock.withLock { cachedDisplay }
        if case .display = target, let cached, cached.key.canReuse(for: key, age: now - cached.time) {
            do {
                try await startVideo(SCContentFilter(display: cached.display, excludingWindows: []))
                return
            } catch {
                // The display may have reconnected. Enumerate once more.
                try Task.checkCancellation()
            }
        }
        stateLock.withLock { cachedDisplay = nil }
        let restricted: Bool
        if case .carved = target { restricted = true } else { restricted = false }
        var content = try await SCShareableContent.excludingDesktopWindows(restricted, onScreenWindowsOnly: restricted)
        switch target {
        case let .carved(displayID, windowID, pid, frame, dialog):
            guard let sourceRect else { throw CaptureEngineError.invalidSourceRect }
            // WindowServer can finish bringing a window forward before the
            // ScreenCaptureKit list reflects it. Retry the same identity only.
            for delay in [80, 160] {
                if content.windows.contains(where: {
                    $0.windowID == windowID && $0.isOnScreen && $0.owningApplication?.processID == pid
                        && CaptureWindow(id: windowID, pid: pid, frame: $0.frame).matches(frame)
                }) { break }
                try await Task.sleep(for: .milliseconds(delay))
                content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw CaptureEngineError.targetNotFound
            }
            let crop = sourceRect.offsetBy(dx: display.frame.minX, dy: display.frame.minY)
            let candidates = content.windows.compactMap { window -> CaptureWindow? in
                guard window.isOnScreen, window.owningApplication?.processID == pid else { return nil }
                return CaptureWindow(id: window.windowID, pid: pid, frame: window.frame)
            }
            guard display.frame.contains(crop),
                  let id = CaptureWindow.select(candidates, window: windowID, pid: pid,
                                                frame: frame, dialog: dialog, crop: crop),
                  let window = content.windows.first(where: { $0.windowID == id }) else {
                throw CaptureEngineError.unavailableContent
            }
            if id != windowID {
                let records = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
                guard CaptureWindow.allowsModal(id, pid: pid, record: records?.first) else {
                    throw CaptureEngineError.unavailableContent
                }
            }
            // Independent-window streams ignore sourceRect. A display inclusion
            // filter keeps the crop but omits the desktop and unrelated windows.
            let filter = SCContentFilter(display: display, including: [window])
            if #available(macOS 14.2, *) {
                filter.includeMenuBar = false
                cfg.includeChildWindows = true
            }
            let matte = CaptureMatte()
            cfg.ignoreShadowsDisplay = true
            cfg.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
            cfg.colorSpaceName = CGColorSpace.sRGB
            cfg.backgroundColor = matte.color
            try await startVideo(filter, matte: matte)
        case .window(let winID):
            guard let window = content.windows.first(where: { $0.windowID == winID }) else {
                throw CaptureEngineError.targetNotFound
            }
            try await startVideo(SCContentFilter(desktopIndependentWindow: window))
        case .display(let displayID):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw CaptureEngineError.targetNotFound
            }
            try await startVideo(SCContentFilter(display: display, excludingWindows: []))
            stateLock.withLock {
                if let key, videoConfig === cfg { cachedDisplay = (key, display, now) }
            }
        }
    }

    /// Starts an ultra-lightweight audio-only stream (minimal 128x128 @ 2fps video filter whose video frames
    /// are ignored) so Mac system audio keeps playing smoothly on iPhone while on Terminal / Files / Lock Screen!
    public func startAudioOnly(
        displayID: CGDirectDisplayID = CGMainDisplayID(),
        onAudioPCM: @escaping @Sendable (Data, UInt64) -> Void
    ) async throws {
        await stop()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw CaptureEngineError.targetNotFound
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = 128
        cfg.height = 128
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 2)
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.showsCursor = false
        cfg.queueDepth = 1
        cfg.capturesAudio = true
        cfg.sampleRate = 48_000
        cfg.channelCount = 2
        cfg.excludesCurrentProcessAudio = true

        let newStream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        stateLock.withLock {
            self.stream = newStream
            self.onAudioPCM = onAudioPCM
        }
        try await begin(newStream)
    }

    private func begin(_ newStream: SCStream) async throws {
        do {
            try await newStream.startCapture()
            if !stateLock.withLock({ stream === newStream }) {
                try? await newStream.stopCapture()
            }
        } catch {
            stateLock.withLock {
                if stream === newStream { detach() }
            }
            throw error
        }
    }

    // Playback state changes arrive in order on the host input stream. Preserve
    // the crop, pixel format and audio settings when switching the capture rate.
    @discardableResult
    public func updateVideoRate(fps: Int) async -> Bool {
        guard let (current, config) = stateLock.withLock({ () -> (SCStream, SCStreamConfiguration)? in
            guard let stream, let videoConfig else { return nil }
            return (stream, videoConfig)
        }) else { return true }
        let interval = CMTime(value: 1, timescale: CMTimeScale(max(1, min(120, fps))))
        let previous = config.minimumFrameInterval
        guard previous != interval else { return true }
        config.minimumFrameInterval = interval
        do {
            try await current.updateConfiguration(config)
            return true
        } catch {
            config.minimumFrameInterval = previous
            return stateLock.withLock { stream !== current }
        }
    }

    private func detach() {
        stream = nil
        videoConfig = nil
        onFrame = nil
        onAudioPCM = nil
        onUnavailable = nil
        matte = nil
    }

    private func revoke(_ source: SCStream, onlyIfUnconfirmed: Bool = false) {
        let notify = stateLock.withLock { () -> (@Sendable () -> Void)? in
            guard stream === source, let onUnavailable, !onlyIfUnconfirmed || !gate.confirmed else { return nil }
            // Keep the stream for the coordinator's ordered stop(). Disable
            // all callbacks before notifying it, and report failure only once.
            self.onUnavailable = nil
            onFrame = nil
            onAudioPCM = nil
            videoConfig = nil
            return onUnavailable
        }
        notify?()
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        revoke(stream)
    }

    public func stop() async {
        let previous = stateLock.withLock {
            let old = stream
            detach()
            return old
        }
        try? await previous?.stopCapture()
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let nowUs = UInt64(Date().timeIntervalSince1970 * 1_000_000)

        switch type {
        case .screen:
            let image = sampleBuffer.isValid ? CMSampleBufferGetImageBuffer(sampleBuffer) : nil
            if let matte = stateLock.withLock({ self.stream === stream ? self.matte : nil }) {
                let attachments = sampleBuffer.isValid
                    ? CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                        as? [[SCStreamFrameInfo: Any]] : nil
                let info = attachments?.first
                let status = (info?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:))
                let hasContent = (status == .complete || status == .started)
                    && Self.hasCaptureArea(info) && image.map(matte.containsWindow) == true
                let decision = stateLock.withLock { () -> CaptureFrameGate.Decision in
                    guard self.stream === stream, self.onFrame != nil else { return .skip }
                    return gate.inspect(status, hasImage: image != nil, hasContent: hasContent)
                }
                switch decision {
                case .skip: return
                case .revoke: revoke(stream); return
                case .deliver: break
                }
            }
            guard let image, let onFrame = stateLock.withLock({ self.stream === stream ? self.onFrame : nil })
            else { return }
            onFrame(image, nowUs)

        case .audio:
            guard sampleBuffer.isValid else { return }
            guard let onAudioPCM = stateLock.withLock({ self.stream === stream ? self.onAudioPCM : nil }) else { return }
            if let interleaved = Self.extractInterleavedFloat32Stereo(from: sampleBuffer), !interleaved.isEmpty {
                onAudioPCM(interleaved, nowUs)
            }

        default:
            break
        }
    }

    /// Honor explicit empty extents. These optional attachments can be
    /// absent on older capture paths; the matte still verifies the image.
    static func hasCaptureArea(_ info: [SCStreamFrameInfo: Any]?) -> Bool {
        for key in [SCStreamFrameInfo.contentRect, .boundingRect] {
            guard let value = info?[key] else { continue }
            let rect: CGRect?
            if let dict = value as? NSDictionary {
                rect = CGRect(dictionaryRepresentation: dict as CFDictionary)
            } else {
                rect = value as? CGRect
            }
            guard let rect, !rect.isEmpty, !rect.isInfinite,
                  rect.maxX.isFinite, rect.maxY.isFinite else { return false }
        }
        return true
    }

    /// Converts ScreenCaptureKit's `CMSampleBuffer` (commonly non-interleaved Float32 planar stereo)
    /// into tightly packed interleaved Float32 stereo (`[L0, R0, L1, R1, ...]`) ready for `rusty-opus`.
    private static func extractInterleavedFloat32Stereo(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return nil }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channels = Int(asbd.mChannelsPerFrame)
        guard isFloat, asbd.mBitsPerChannel == 32, channels >= 1 else { return nil }

        // Query exact AudioBufferList size required
        var listSizeNeeded: Int = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &listSizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard listSizeNeeded > 0 else { return nil }

        let rawMem = UnsafeMutableRawPointer.allocate(
            byteCount: listSizeNeeded,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawMem.deallocate() }
        let ablPtr = rawMem.assumingMemoryBound(to: AudioBufferList.self)

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: listSizeNeeded,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !buffers.isEmpty else { return nil }

        // Fast path: already interleaved 2-channel Float32
        if !isNonInterleaved && channels == 2,
           let mData = buffers[0].mData {
            let expectedBytes = numFrames * 2 * MemoryLayout<Float>.size
            let avail = min(Int(buffers[0].mDataByteSize), expectedBytes)
            guard avail > 0 else { return nil }
            return Data(bytes: mData, count: avail)
        }

        // Planar / Non-interleaved Float32 (SCK standard) -> interleave into stereo [L, R, L, R, ...]
        var interleaved = [Float](repeating: 0, count: numFrames * 2)
        if isNonInterleaved && buffers.count >= 2,
           let leftRaw = buffers[0].mData,
           let rightRaw = buffers[1].mData {
            let leftCount = min(numFrames, Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
            let rightCount = min(numFrames, Int(buffers[1].mDataByteSize) / MemoryLayout<Float>.size)
            let count = min(leftCount, rightCount)
            let lPtr = leftRaw.assumingMemoryBound(to: Float.self)
            let rPtr = rightRaw.assumingMemoryBound(to: Float.self)
            for i in 0..<count {
                interleaved[i * 2] = lPtr[i]
                interleaved[i * 2 + 1] = rPtr[i]
            }
            return interleaved.withUnsafeBufferPointer { Data(buffer: $0) }
        }

        // Mono fallback -> duplicate to stereo
        if let monoRaw = buffers[0].mData {
            let count = min(numFrames, Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
            let mPtr = monoRaw.assumingMemoryBound(to: Float.self)
            for i in 0..<count {
                let s = mPtr[i]
                interleaved[i * 2] = s
                interleaved[i * 2 + 1] = s
            }
            return interleaved.withUnsafeBufferPointer { Data(buffer: $0) }
        }

        return nil
    }
}
