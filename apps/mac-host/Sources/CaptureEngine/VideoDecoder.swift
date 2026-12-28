import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public struct DecodedVideoFrame: @unchecked Sendable {
    public let frameId: UInt32
    public let captureTimestampUs: UInt64
    public let decodeDoneTimestampUs: UInt64
    public let pixelBuffer: CVPixelBuffer
}

/// Hardware-accelerated low-latency VideoToolbox Annex-B decoder (HEVC / H.264).
/// Used both in Milestone 0 end-to-end loopback benchmarks and as the Apple client decode core.
public final class LowLatencyVideoDecoder: @unchecked Sendable {
    private let codec: VideoCodecChoice
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private let onDecoded: @Sendable (DecodedVideoFrame) -> Void

    public init(
        codec: VideoCodecChoice = .hevc,
        onDecoded: @escaping @Sendable (DecodedVideoFrame) -> Void
    ) {
        self.codec = codec
        self.onDecoded = onDecoded
    }

    deinit {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
    }

    public func decode(annexBData: Data, frameId: UInt32, captureTimestampUs: UInt64) -> Bool {
        let nalus = Self.splitAnnexBNALUs(annexBData)
        guard !nalus.isEmpty else { return false }

        var vps: Data?
        var sps: Data?
        var pps: Data?
        var sliceNalus: [Data] = []

        for nalu in nalus {
            guard !nalu.isEmpty else { continue }
            if codec == .hevc {
                let naluType = (nalu[0] >> 1) & 0x3F
                switch naluType {
                case 32: vps = nalu
                case 33: sps = nalu
                case 34: pps = nalu
                default: sliceNalus.append(nalu)
                }
            } else {
                let naluType = nalu[0] & 0x1F
                switch naluType {
                case 7: sps = nalu
                case 8: pps = nalu
                default: sliceNalus.append(nalu)
                }
            }
        }

        if codec == .hevc, let vps, let sps, let pps {
            if !configureHEVCSession(vps: vps, sps: sps, pps: pps) { return false }
        } else if codec == .h264, let sps, let pps {
            if !configureH264Session(sps: sps, pps: pps) { return false }
        }

        guard let session, let formatDescription, !sliceNalus.isEmpty else { return false }

        // Pack slice NALUs into 4-byte length-prefixed AVCC/HVCC block buffer.
        var avcc = Data()
        for nalu in sliceNalus {
            var bigLen = CFSwapInt32HostToBig(UInt32(nalu.count))
            withUnsafeBytes(of: &bigLen) { avcc.append(contentsOf: $0) }
            avcc.append(nalu)
        }

        var blockBuffer: CMBlockBuffer?
        let count = avcc.count
        let statusCreate = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard statusCreate == kCMBlockBufferNoErr, let blockBuffer else { return false }
        let statusReplace = avcc.withUnsafeBytes { rawBuf -> OSStatus in
            guard let ptr = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: ptr,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: count
            )
        }
        guard statusReplace == kCMBlockBufferNoErr else { return false }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = count
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(captureTimestampUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return false }

        let cb = onDecoded
        let decStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: nil
        ) { status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer else { return }
            let nowUs = UInt64(Date().timeIntervalSince1970 * 1_000_000)
            cb(DecodedVideoFrame(
                frameId: frameId,
                captureTimestampUs: captureTimestampUs,
                decodeDoneTimestampUs: nowUs,
                pixelBuffer: imageBuffer
            ))
        }
        return decStatus == noErr
    }

    private func configureHEVCSession(vps: Data, sps: Data, pps: Data) -> Bool {
        var newDesc: CMVideoFormatDescription?
        let status = vps.withUnsafeBytes { vpsBuf in
            sps.withUnsafeBytes { spsBuf in
                pps.withUnsafeBytes { ppsBuf in
                    let pointers: [UnsafePointer<UInt8>] = [
                        vpsBuf.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        spsBuf.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        ppsBuf.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    ]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: pointers,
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

    private func configureH264Session(sps: Data, pps: Data) -> Bool {
        var newDesc: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsBuf in
            pps.withUnsafeBytes { ppsBuf in
                let pointers: [UnsafePointer<UInt8>] = [
                    spsBuf.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    ppsBuf.baseAddress!.assumingMemoryBound(to: UInt8.self),
                ]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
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
        if let existing = formatDescription, CMFormatDescriptionEqual(existing, otherFormatDescription: newDesc) {
            return session != nil
        }
        if let session {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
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
        var naluStart: Int? = nil

        while i < n {
            let is4Byte = (i + 3 < n && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1)
            let is3Byte = (!is4Byte && i + 2 < n && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1)
            if is4Byte || is3Byte {
                if let start = naluStart, i > start {
                    result.append(Data(bytes[start..<i]))
                }
                i += is4Byte ? 4 : 3
                naluStart = i
            } else {
                i += 1
            }
        }
        if let start = naluStart, start < n {
            result.append(Data(bytes[start..<n]))
        }
        return result
    }
}
