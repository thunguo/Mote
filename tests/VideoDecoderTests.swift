// macOS smoke test. Uses synthetic frames, no window capture or network.
// swiftc apps/mac-host/Sources/CaptureEngine/VideoEncoder.swift apps/ios/MoteIOS/Video/{PlaybackPolicy,HardwareVideoDecoder}.swift tests/VideoDecoderTests.swift -o /tmp/mote-decoder && /tmp/mote-decoder
import CoreVideo
import Foundation

@main
struct VideoDecoderTests {
    static func main() throws {
        for codec in [VideoCodecChoice.h264, .hevc] { try check(codec) }
        print("VideoToolbox H.264 and HEVC decode, pause and recovery tests passed")
    }

    static func check(_ codec: VideoCodecChoice) throws {
        let decoded = DispatchSemaphore(value: 0)
        let idr = DispatchSemaphore(value: 0)
        let dropped = DispatchSemaphore(value: 0)
        let decoder = HardwareVideoDecoder(onDecoded: { frame in
            precondition(CVPixelBufferGetWidth(frame.pixelBuffer) == 640)
            precondition(CVPixelBufferGetHeight(frame.pixelBuffer) == 480)
            precondition(frame.captureTimestampUs == (UInt64(frame.frameId) + 1) * 16_667)
            decoded.signal()
        }, onNeedKeyframe: {
            idr.signal()
        })
        decoder.onDroppedFrames = { count in
            precondition(count == 1)
            dropped.signal()
        }
        let mobileCodec: MobileVideoCodec = codec == .h264 ? .h264 : .hevc
        let encoder = try LowLatencyVideoEncoder(width: 640, height: 480, codec: codec) { frame in
            decoder.enqueue(annexBData: frame.annexBData, codec: mobileCodec, frameId: frame.frameId,
                            captureTimestampUs: frame.captureTimestampUs)
        }

        var image: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        precondition(CVPixelBufferCreate(nil, 640, 480, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         attrs, &image) == kCVReturnSuccess)
        guard let image else { fatalError("No synthetic frame") }
        func send(_ index: UInt64) {
            encoder.encode(pixelBuffer: image, captureTimestampUs: (index + 1) * 16_667)
            precondition(decoded.wait(timeout: .now() + 3) == .success, "No decoded frame")
        }
        func recover(_ index: UInt64) {
            precondition(idr.wait(timeout: .now() + 3) == .success, "No keyframe request")
            encoder.updateBitrate(targetKbps: 8_000, maxKbps: 10_400, forceIDR: true)
            send(index)
        }
        send(0)
        send(1)
        decoder.setPaused(true)
        decoder.enqueue(annexBData: Data(), codec: mobileCodec, frameId: 2, captureTimestampUs: 0)
        decoder.setPaused(false)
        recover(2)
        send(3)
        decoder.enqueue(annexBData: Data(), codec: mobileCodec, frameId: 4, captureTimestampUs: 0)
        precondition(dropped.wait(timeout: .now() + 3) == .success)
        recover(4)
        send(5)
        precondition(dropped.wait(timeout: .now()) == .timedOut)
        precondition(idr.wait(timeout: .now()) == .timedOut)
    }
}
