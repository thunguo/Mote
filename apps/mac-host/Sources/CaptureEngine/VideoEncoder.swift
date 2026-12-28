import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum VideoCodecChoice: UInt8, Sendable {
    case hevc = 0
    case h264 = 1
}

public struct EncodedVideoFrame: Sendable {
    public let frameId: UInt32
    public let gopId: UInt16
    public let isKeyframe: Bool
    public let codec: VideoCodecChoice
    public let captureTimestampUs: UInt64
    public let annexBData: Data
}

public enum VideoEncoderError: Error, LocalizedError {
    case sessionCreationFailed(OSStatus)
    case encodingFailed(OSStatus)
    case invalidDimensions

    public var errorDescription: String? {
        switch self {
        case .sessionCreationFailed(let status):
            return "VTCompressionSession creation failed with OSStatus \(status)"
        case .encodingFailed(let status):
            return "VTCompressionSession encode failed with OSStatus \(status)"
        case .invalidDimensions:
            return "Video encoder requires positive even dimensions"
        }
    }
}

/// Process-wide monotonic GOP sequence generator across encoder lifecycles.
/// Guarantees that recreating `LowLatencyVideoEncoder` when switching panes or apps
/// ALWAYS produces a strictly newer `gopId` than the previous stream (and skips `UInt16.max`
/// sentinel), so `MoteClient`'s per-GOP superseded-stream filter never drops the new stream.
private enum MonotonicGopSequence {
    private static let lock = NSLock()
    private static var current: UInt16 = 0

    static func next() -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        current &+= 1
        if current == UInt16.max {
            current = 0
        }
        return current
    }
}

/// Hardware-accelerated low-latency VideoToolbox encoder (HEVC primary, H.264 fallback).
///
/// Enforces:
/// - `EnableLowLatencyRateControl = true`
/// - `RealTime = true`, `AllowFrameReordering = false` (zero B-frames)
/// - Strict `DataRateLimits` hard ceiling to tame `hevc_videotoolbox` transient bitrate spikes
/// - Annex-B NAL unit output with inline VPS/SPS/PPS prepended to every IDR keyframe
public final class LowLatencyVideoEncoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "mote.video.encoder", qos: .userInteractive)
    private var session: VTCompressionSession?
    private var retired = false
    private(set) var pendingResume = false
    private let width: Int32
    private let height: Int32
    private let codec: VideoCodecChoice
    private let fps: Int32

    private var frameCounter: UInt32 = 0
    private var gopCounter: UInt16 = MonotonicGopSequence.next()
    private var forceNextIDR = true
    private var targetBitrateKbps: UInt32
    private var maxBitrateKbps: UInt32

    private let onEncodedFrame: @Sendable (EncodedVideoFrame) -> Void

    public init(
        width: Int32,
        height: Int32,
        fps: Int32 = 60,
        codec: VideoCodecChoice = .hevc,
        initialBitrateKbps: UInt32 = 8_000,
        maxBitrateKbps: UInt32 = 10_400,
        reusing previous: LowLatencyVideoEncoder? = nil,
        onEncodedFrame: @escaping @Sendable (EncodedVideoFrame) -> Void
    ) throws {
        guard width > 0, height > 0 else {
            throw VideoEncoderError.invalidDimensions
        }
        // Round to even dimensions required by 4:2:0 hardware encoders.
        self.width = (width + 1) & ~1
        self.height = (height + 1) & ~1
        self.fps = max(1, fps)
        self.codec = codec
        self.targetBitrateKbps = initialBitrateKbps
        self.maxBitrateKbps = max(initialBitrateKbps, maxBitrateKbps)
        self.onEncodedFrame = onEncodedFrame

        if let session = previous?.takeRetiredSession(width: self.width, height: self.height,
                                                      fps: self.fps, codec: codec) {
            self.session = session
            pendingResume = true
            applyBitrateProperties(to: session, targetKbps: targetBitrateKbps, maxKbps: maxBitrateKbps)
        } else {
            try setupSession()
        }
    }

    deinit {
        if let session {
            VTCompressionSessionInvalidate(session)
        }
    }

    // Only the drained hardware session crosses the stream boundary. A late
    // capture callback still targets the old, permanently retired wrapper.
    private func takeRetiredSession(width: Int32, height: Int32, fps: Int32,
                                    codec: VideoCodecChoice) -> VTCompressionSession? {
        queue.sync {
            guard retired, let session else { return nil }
            self.session = nil
            guard self.width == width, self.height == height, self.fps == fps, self.codec == codec else {
                VTCompressionSessionInvalidate(session)
                return nil
            }
            return session
        }
    }

    private func setupSession() throws {
        let cmCodec: CMVideoCodecType = (codec == .hevc) ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ]
        let sourceAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]

        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: cmCodec,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: sourceAttrs as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &newSession
        )
        guard status == noErr, let session = newSession else {
            throw VideoEncoderError.sessionCreationFailed(status)
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2.0))

        if codec == .hevc {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }

        applyBitrateProperties(to: session, targetKbps: targetBitrateKbps, maxKbps: maxBitrateKbps)
        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
    }

    private func applyBitrateProperties(to session: VTCompressionSession, targetKbps: UInt32, maxKbps: UInt32) {
        let avgBps = Int(targetKbps) * 1000
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: avgBps))
        // Enforce tight 1-second byte ceiling to curb Apple hevc_videotoolbox scroll spikes.
        let maxBytesPerSec = Int(maxKbps) * 1000 / 8
        let limits: [NSNumber] = [NSNumber(value: maxBytesPerSec), NSNumber(value: 1.0)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    public func updateBitrate(targetKbps: UInt32, maxKbps: UInt32, forceIDR: Bool) {
        queue.async { [weak self] in
            guard let self, !self.retired, let session = self.session else { return }
            self.targetBitrateKbps = targetKbps
            self.maxBitrateKbps = max(targetKbps, maxKbps)
            self.applyBitrateProperties(to: session, targetKbps: self.targetBitrateKbps, maxKbps: self.maxBitrateKbps)
            if forceIDR {
                self.forceNextIDR = true
            }
        }
    }

    public func encode(pixelBuffer: CVPixelBuffer, captureTimestampUs: UInt64) {
        queue.async { [weak self] in
            guard let self, !self.retired, let session = self.session else { return }
            if self.pendingResume {
                self.pendingResume = false
                // Check the first output before submitting dependent frames.
                let status = self.submit(session, pixelBuffer, captureTimestampUs, requireIDR: true)
                if status == noErr,
                   VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) == noErr,
                   self.frameCounter > 0 { return }

                // A transferred encoder that didn't produce a clean IDR gets
                // one retry with the very same image on a fresh session.
                self.forceNextIDR = true
                VTCompressionSessionInvalidate(session)
                self.session = nil
                try? self.setupSession()
            }
            guard let active = self.session else { return }
            if self.submit(active, pixelBuffer, captureTimestampUs, requireIDR: false) != noErr {
                self.forceNextIDR = true
            }
        }
    }

    private func submit(_ session: VTCompressionSession, _ pixelBuffer: CVPixelBuffer,
                        _ captureTimestampUs: UInt64, requireIDR: Bool) -> OSStatus {
        let pts = CMTime(value: Int64(captureTimestampUs), timescale: 1_000_000)
        let duration = CMTime(value: 1, timescale: self.fps)

        var frameProps: [CFString: Any]? = nil
        if self.forceNextIDR {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true]
            self.forceNextIDR = false
        }

        let capturedCodec = self.codec
        let callback = self.onEncodedFrame

        return VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProps as CFDictionary?,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            // ForceKeyFrame is a request. A dropped first frame or a
            // non-sync reply must never open a GOP referencing an old pane.
            guard status == noErr, let sampleBuffer,
                  let (annexB, isKey) = Self.extractAnnexB(from: sampleBuffer, codec: capturedCodec, requireIDR: requireIDR),
                  self.frameCounter != 0 || isKey else {
                if !requireIDR { self.queue.async { [weak self] in self?.forceNextIDR = true } }
                return
            }
            if isKey && self.frameCounter > 0 {
                self.gopCounter = MonotonicGopSequence.next()
            }
            let frame = EncodedVideoFrame(
                frameId: self.frameCounter,
                gopId: self.gopCounter,
                isKeyframe: isKey,
                codec: capturedCodec,
                captureTimestampUs: captureTimestampUs,
                annexBData: annexB
            )
            self.frameCounter &+= 1
            callback(frame)
        }
    }

    /// Retire before measuring the next stream's timestamp floor. On failure
    /// discard the session so that the next stream always starts cleanly.
    public func flush(retiring: Bool = false) {
        queue.sync {
            guard !retired, let session else { return }
            retired = retiring
            let status = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            if retiring && status != noErr {
                self.session = nil
                VTCompressionSessionInvalidate(session)
            }
        }
    }

    /// Converts AVCC/HVCC length-prefixed CMSampleBuffer into Annex-B (`00 00 00 01`) bitstream,
    /// prepending parameter sets (VPS/SPS/PPS) ahead of every IDR keyframe.
    private static func extractAnnexB(from sampleBuffer: CMSampleBuffer, codec: VideoCodecChoice,
                                      requireIDR: Bool) -> (Data, Bool)? {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        let isKeyframe = !notSync

        var out = Data()
        var parameterSets = 0
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            if codec == .hevc {
                var paramCount = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &paramCount, nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    let st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        formatDesc, parameterSetIndex: idx, parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                    )
                    if st == noErr, let ptr, size > 0 {
                        parameterSets += 1
                        out.append(contentsOf: startCode)
                        out.append(ptr, count: size)
                    }
                }
            } else {
                var paramCount = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &paramCount, nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    let st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        formatDesc, parameterSetIndex: idx, parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                    )
                    if st == noErr, let ptr, size > 0 {
                        parameterSets += 1
                        out.append(contentsOf: startCode)
                        out.append(ptr, count: size)
                    }
                }
            }
        }

        guard !requireIDR || parameterSets >= (codec == .hevc ? 3 : 2),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength, dataPointerOut: &dataPointer
        ) == kCMBlockBufferNoErr, let basePtr = dataPointer else {
            return nil
        }

        var offset = 0
        var foundIDR = false
        let headerLength = 4
        while offset + headerLength <= totalLength {
            var naluLenBig: UInt32 = 0
            memcpy(&naluLenBig, basePtr.advanced(by: offset), headerLength)
            let naluLen = Int(CFSwapInt32BigToHost(naluLenBig))
            offset += headerLength
            guard naluLen > 0, offset + naluLen <= totalLength else { return nil }
            if requireIDR && !foundIDR {
                let header = UInt8(bitPattern: basePtr[offset])
                let type = codec == .hevc ? (header >> 1) & 0x3F : header & 0x1F
                foundIDR = codec == .hevc ? type == 19 || type == 20 : type == 5
            }
            out.append(contentsOf: startCode)
            out.append(UnsafeRawPointer(basePtr.advanced(by: offset)).assumingMemoryBound(to: UInt8.self), count: naluLen)
            offset += naluLen
        }

        guard !requireIDR || foundIDR else { return nil }
        return out.isEmpty ? nil : (out, isKeyframe)
    }
}
