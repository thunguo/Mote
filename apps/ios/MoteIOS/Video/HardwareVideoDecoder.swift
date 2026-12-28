import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum MobileVideoCodec: UInt8, Sendable {
    case hevc = 0
    case h264 = 1
}

public struct MobileDecodedFrame: @unchecked Sendable {
    public let frameId: UInt32
    public let captureTimestampUs: UInt64
    public let decodeDoneTimestampUs: UInt64
    public let pixelBuffer: CVPixelBuffer
}

/// Zero-copy iOS VideoToolbox Annex-B hardware decoder (HEVC primary, H.264 fallback).
/// Outputs Metal-compatible NV12 `CVPixelBuffer` directly to `MetalVideoRenderer`.
///
/// The serial worker calls VideoToolbox synchronously. The transport thread never
/// waits on it, and the ingress limit also bounds VideoToolbox work in flight.
public final class HardwareVideoDecoder: @unchecked Sendable {
    private let decodeQueue = DispatchQueue(label: "mote.ios.video.decode", qos: .userInteractive)
    private var codec: MobileVideoCodec = .hevc
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private let lock = NSLock()
    private var admission = DecodeAdmission()
    private var droppedHandler: (@Sendable (UInt32) -> Void)?
    /// Incremental local drops only. Network sequence gaps are measured separately.
    public var onDroppedFrames: (@Sendable (UInt32) -> Void)? {
        get { lock.withLock { droppedHandler } }
        set { lock.withLock { droppedHandler = newValue } }
    }
    private let onDecoded: @Sendable (MobileDecodedFrame) -> Void
    private let onNeedKeyframe: @Sendable () -> Void

    public init(
        onDecoded: @escaping @Sendable (MobileDecodedFrame) -> Void,
        onNeedKeyframe: @escaping @Sendable () -> Void
    ) {
        self.onDecoded = onDecoded
        self.onNeedKeyframe = onNeedKeyframe
    }

    deinit {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
    }

    public func setPaused(_ paused: Bool) {
        let resumed = lock.withLock {
            guard paused != admission.isPaused else { return false }
            resetLocked(paused: paused)
            return !paused
        }
        if resumed { onNeedKeyframe() }
    }

    public func reset() {
        lock.withLock { resetLocked(paused: admission.isPaused) }
    }

    private func resetLocked(paused: Bool) {
        admission.reset(paused: paused)
        decodeQueue.async { [weak self] in self?.invalidateSessionLocked() }
    }

    public func enqueue(
        annexBData: Data, codec: MobileVideoCodec, frameId: UInt32,
        captureTimestampUs: UInt64, isKeyframe: Bool? = nil
    ) {
        let keyframe = isKeyframe ?? Self.startsKeyframe(annexBData, codec: codec)
        let decision = lock.withLock {
            let result = admission.admit(id: frameId, isKeyframe: keyframe, now: ProcessInfo.processInfo.systemUptime)
            if case .admit(let ticket) = result {
                // Dispatch under the admission lock to preserve ordering with resets.
                decodeQueue.async { [weak self] in
                    guard let self else { return }
                    let frame = self.lock.withLock { self.admission.isCurrent(ticket) } ? self.decodeSync(
                        annexBData: annexBData, codec: codec, frameId: frameId, captureTimestampUs: captureTimestampUs
                    ) : nil
                    self.finish(ticket, frame: frame)
                }
            }
            return result
        }
        if case .drop(let requestKeyframe) = decision {
            onDroppedFrames?(1)
            if requestKeyframe { onNeedKeyframe() }
        }
    }

    private func finish(_ ticket: DecodeAdmission.Ticket, frame: MobileDecodedFrame?) {
        let (current, requestKeyframe) = lock.withLock {
            (admission.isCurrent(ticket),
             admission.finish(ticket, succeeded: frame != nil, now: ProcessInfo.processInfo.systemUptime))
        }
        guard current else { return }
        if let frame {
            onDecoded(frame)
        } else {
            invalidateSessionLocked()
            onDroppedFrames?(1)
            if requestKeyframe { onNeedKeyframe() }
        }
    }

    // Mote prepends parameter sets to random access frames. Older callers
    // without the transport flag can use the first Annex-B header.
    private static func startsKeyframe(_ data: Data, codec: MobileVideoCodec) -> Bool {
        let prefix = data.prefix(5).drop(while: { $0 == 0 })
        guard prefix.first == 1, let header = prefix.dropFirst().first else { return false }
        switch codec {
        case .hevc:
            let type = (header >> 1) & 0x3F
            return type == 32 || (16...21).contains(type)
        case .h264:
            let type = header & 0x1F
            return type == 7 || type == 5
        }
    }

    private func invalidateSessionLocked() {
        if let session = self.session {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        self.formatDescription = nil
    }

    // Without asynchronous or temporal processing flags, VideoToolbox calls
    // the output handler before returning. The encoder disables B-frames.
    private final class Output: @unchecked Sendable {
        var image: CVPixelBuffer?
    }

    private func decodeSync(
        annexBData: Data, codec: MobileVideoCodec, frameId: UInt32, captureTimestampUs: UInt64
    ) -> MobileDecodedFrame? {
        guard captureTimestampUs <= Int64.max else { return nil }
        if codec != self.codec {
            self.codec = codec
            invalidateSessionLocked()
        }

        let nalus = Self.splitAnnexBNALUs(annexBData)
        guard !nalus.isEmpty else { return nil }

        var vps: Data?
        var sps: Data?
        var pps: Data?
        var sliceNalus: [Data] = []

        for nalu in nalus where !nalu.isEmpty {
            if codec == .hevc {
                switch (nalu[0] >> 1) & 0x3F {
                case 32: vps = nalu
                case 33: sps = nalu
                case 34: pps = nalu
                default: sliceNalus.append(nalu)
                }
            } else {
                switch nalu[0] & 0x1F {
                case 7: sps = nalu
                case 8: pps = nalu
                default: sliceNalus.append(nalu)
                }
            }
        }

        if vps != nil || sps != nil || pps != nil {
            guard let sps, let pps else { return nil }
            if codec == .hevc {
                guard let vps, configureHEVC(vps: vps, sps: sps, pps: pps) else { return nil }
            } else {
                guard configureH264(sps: sps, pps: pps) else { return nil }
            }
        }
        guard let session, let formatDescription, !sliceNalus.isEmpty else { return nil }

        var avcc = Data()
        for nalu in sliceNalus {
            var bigLen = CFSwapInt32HostToBig(UInt32(nalu.count))
            withUnsafeBytes(of: &bigLen) { avcc.append(contentsOf: $0) }
            avcc.append(nalu)
        }

        var blockBuffer: CMBlockBuffer?
        let count = avcc.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: count,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copied = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let ptr = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: ptr, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: count)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = count
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(captureTimestampUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else { return nil }

        let output = Output()
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: nil
        ) { cbStatus, flags, imageBuffer, _, _ in
            if cbStatus == noErr, !flags.contains(.frameDropped) {
                output.image = imageBuffer
            }
        }
        guard status == noErr, let image = output.image else { return nil }
        return MobileDecodedFrame(
            frameId: frameId,
            captureTimestampUs: captureTimestampUs,
            decodeDoneTimestampUs: UInt64(Date().timeIntervalSince1970 * 1_000_000),
            pixelBuffer: image
        )
    }

    private func configureHEVC(vps: Data, sps: Data, pps: Data) -> Bool {
        var newDesc: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { (v: UnsafeRawBufferPointer) -> OSStatus in
            sps.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> OSStatus in
                pps.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> OSStatus in
                    let ptrs: [UnsafePointer<UInt8>] = [
                        v.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        s.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        p.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    ]
                    let sizes = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &newDesc
                    )
                }
            }
        }
        guard status == noErr, let newDesc else { return false }
        return recreateSessionIfNeeded(newDesc)
    }

    private func configureH264(sps: Data, pps: Data) -> Bool {
        var newDesc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> OSStatus in
            pps.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> OSStatus in
                let ptrs: [UnsafePointer<UInt8>] = [
                    s.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    p.baseAddress!.assumingMemoryBound(to: UInt8.self),
                ]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newDesc
                )
            }
        }
        guard status == noErr, let newDesc else { return false }
        return recreateSessionIfNeeded(newDesc)
    }

    private func recreateSessionIfNeeded(_ newDesc: CMVideoFormatDescription) -> Bool {
        if let existing = formatDescription,
           session != nil,
           CMFormatDescriptionEqual(existing, otherFormatDescription: newDesc) {
            return true
        }
        invalidateSessionLocked()
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newDesc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard status == noErr, let newSession else { return false }
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        self.formatDescription = newDesc
        self.session = newSession
        return true
    }

    private static func splitAnnexBNALUs(_ data: Data) -> [Data] {
        var result: [Data] = []
        let bytes = [UInt8](data)
        let n = bytes.count
        var i = 0
        var start: Int? = nil

        while i < n {
            let is4 = i + 3 < n && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1
            let is3 = !is4 && i + 2 < n && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1
            if is4 || is3 {
                if let s = start, i > s {
                    result.append(Data(bytes[s..<i]))
                }
                i += is4 ? 4 : 3
                start = i
            } else {
                i += 1
            }
        }
        if let s = start, s < n {
            result.append(Data(bytes[s..<n]))
        }
        return result
    }
}
