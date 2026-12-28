import CaptureEngine
import CoreVideo
import Foundation
import HostCore
import MoteFFIBindings
import SemanticEngine
import VirtualDisplay

/// Milestone 0 & HostCore End-to-End Verification & Latency Benchmark:
/// 1. Verifies CGVirtualDisplay portrait virtual display creation/teardown on current macOS.
/// 2. Verifies SemanticInspector live window discovery and AX trust status.
/// 3. Verifies FULL HostSessionCoordinator protocol loop over real iroh 1.7 QUIC:
///    Pairing -> Live StageSnapshot -> Ping/Pong -> SpotlightQuery -> QueryMenu -> Disconnect cleanup.
/// 4. Measures true Steady-State Glass-to-Glass latency across:
///    NV12 Portrait HiDPI (860x1864) -> VideoToolbox HEVC Encode -> iroh QUIC -> HEVC Decode.
@main
struct MoteBenchmark {
    static func main() async {
        print("==================================================")
        if CommandLine.arguments.contains("--pipeline-only") {
            do {
                try await runFullPipelineBenchmark(frameCount: 60, width: 860, height: 1864)
            } catch {
                print("  FAIL (Benchmark): \(error)")
                exit(1)
            }
            return
        }
        print("  Mote Full HostCore & Pipeline Verification")
        print("==================================================")

        // 1. Virtual Display capability test.
        print("\n[1/4] Checking CGVirtualDisplay (Portrait HiDPI 430x932 @2x = 860x1864)...")
        print("  CGVirtualDisplay classes available: \(PortraitVirtualDisplayManager.isSupportedOnCurrentOS)")
        let vd = PortraitVirtualDisplayManager()
        if let displayID = vd.create(spec: VirtualDisplaySpec(logicalWidth: 430, logicalHeight: 932, hiDPI: true, refreshRate: 60.0)) {
            print("  PASS: Created virtual portrait display ID = \(displayID)")
            vd.destroy()
            print("  PASS: Destroyed virtual display cleanly")
        } else {
            print("  WARN: CGVirtualDisplay unavailable in current session; single-window capture fallback active.")
        }

        // 2. Semantic Engine smoke test.
        print("\n[2/4] Checking SemanticEngine (Window Discovery & AX Status)...")
        let inspector = SemanticInspector()
        let axTrusted = SemanticInspector.isAccessibilityTrusted(prompt: false)
        let windows = await inspector.listWindows()
        print("  Accessibility trusted: \(axTrusted)")
        print("  Discovered \(windows.count) standard desktop windows")

        // 3. Full HostSessionCoordinator end-to-end typed protocol integration test.
        print("\n[3/4] Running HostSessionCoordinator live QUIC integration test...")
        do {
            try await runHostCoordinatorIntegrationTest()
        } catch {
            print("  FAIL (HostSessionCoordinator): \(error)")
            exit(1)
        }

        // 4. Full Glass-to-Glass Hardware Encode -> iroh QUIC -> Hardware Decode benchmark.
        print("\n[4/4] Running 60-frame Portrait HiDPI (860x1864) HEVC -> iroh QUIC -> HEVC Decode benchmark...")
        do {
            try await runFullPipelineBenchmark(frameCount: 60, width: 860, height: 1864)
        } catch {
            print("  FAIL (Benchmark): \(error)")
            exit(1)
        }
    }

    final class SignalBox: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        private var session: UInt64 = 0
        var sessionID: UInt64 { lock.withLock { session } }
        private var cont: CheckedContinuation<Void, Never>?
        func signal(sessionID: UInt64 = 0) {
            lock.lock()
            session = sessionID
            fired = true
            let c = cont
            cont = nil
            lock.unlock()
            c?.resume()
        }
        func wait() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if fired {
                    lock.unlock()
                    c.resume()
                } else {
                    cont = c
                    lock.unlock()
                }
            }
        }
    }

    static func runHostCoordinatorIntegrationTest() async throws {
        let coordinator = HostSessionCoordinator()
        _ = try coordinator.start(config: FfiHostConfig(
            hostName: "MoteCoordinatorTest",
            storageDir: nil,
            enableMdns: false,
            enableRelay: false,
            customRelayUrl: nil
        ))
        let ticket = try coordinator.createPairingTicketJSON(ttlSecs: 60)

        let gotStage = SignalBox()
        let gotPong = SignalBox()
        let gotSpotlight = SignalBox()
        let gotMenu = SignalBox()

        final class IntegrationClientCb: ClientEventCallback, @unchecked Sendable {
            let gotStage: SignalBox
            let gotPong: SignalBox
            let gotSpotlight: SignalBox
            let gotMenu: SignalBox
            let lock = NSLock()
            var stageWindowCount = 0
            var stageDockCount = 0
            var spotlightCount = 0
            var menuItemsCount = 0
            var rttUs: UInt64 = 0

            init(gotStage: SignalBox, gotPong: SignalBox, gotSpotlight: SignalBox, gotMenu: SignalBox) {
                self.gotStage = gotStage
                self.gotPong = gotPong
                self.gotSpotlight = gotSpotlight
                self.gotMenu = gotMenu
            }

            func onConnected(hostName: String, ackProto: Data) {}
            func onDisconnected(reason: String) {}
            func onRelayInterruption() {}
            func onControlEvent(event: FfiControlEvent) {
                if case let .pong(sentTsUs, _) = event {
                    let nowUs = UInt64(Date().timeIntervalSince1970 * 1_000_000)
                    lock.lock()
                    rttUs = nowUs >= sentTsUs ? (nowUs - sentTsUs) : 0
                    lock.unlock()
                    gotPong.signal()
                }
            }
            func onSemanticEvent(event: FfiSemanticEvent) {
                switch event {
                case let .stageSnapshot(windows, dockApps, _):
                    lock.lock()
                    stageWindowCount = windows.count
                    stageDockCount = dockApps.count
                    lock.unlock()
                    gotStage.signal()
                case let .spotlightResults(_, entries):
                    lock.lock()
                    spotlightCount = entries.count
                    lock.unlock()
                    gotSpotlight.signal()
                case let .menuTreeResponse(_, _, items, _, _):
                    lock.lock()
                    menuItemsCount = items.count
                    lock.unlock()
                    gotMenu.signal()
                default:
                    break
                }
            }
            func onVideoFrame(frame: FfiVideoFrame) {}
            func onAudioFrame(frame: FfiAudioFrame) {}
        }

        let cb = IntegrationClientCb(gotStage: gotStage, gotPong: gotPong, gotSpotlight: gotSpotlight, gotMenu: gotMenu)
        let client = try FfiMoteClient.start(config: FfiClientConfig(
            deviceName: "iPhone-Integration-Sim",
            platform: 2,
            storageDir: nil,
            enableMdns: false,
            enableRelay: false,
            customRelayUrl: nil,
            maxWidth: 1206,
            maxHeight: 2622,
            maxFps: 60
        ))
        try client.connectWithTicketJson(ticketJson: ticket, callback: cb)

        // 1. Coordinator automatically pushes StageSnapshot upon connection.
        await gotStage.wait()

        // 2. Ping/Pong RTT roundtrip.
        try client.sendControlEvent(event: .ping(sentTsUs: UInt64(Date().timeIntervalSince1970 * 1_000_000)))
        await gotPong.wait()

        // 3. Universal Spotlight launcher search.
        try client.sendSemanticEvent(event: .spotlightQuery(query: "Safari", maxResults: 10))
        await gotSpotlight.wait()

        // 4. Lazy AXMenuBar query.
        try client.sendSemanticEvent(event: .queryMenu(windowId: 0, source: 0, xNorm: 0, yNorm: 0, streamId: 0, requestId: 1))
        await gotMenu.wait()

        let peers = coordinator.listTrustedPeers()
        guard peers.count == 1 else {
            throw NSError(domain: "MoteBenchmark", code: 10, userInfo: [NSLocalizedDescriptionKey: "Expected 1 trusted peer, got \(peers.count)"])
        }

        client.shutdown()
        coordinator.shutdown()

        print("  PASS: StageSnapshot delivered (\(cb.stageWindowCount) windows, \(cb.stageDockCount) dock/apps)")
        print(String(format: "  PASS: Control Ping/Pong RTT = %.2fms", Double(cb.rttUs) / 1000.0))
        print("  PASS: SpotlightQuery(\"Safari\") returned \(cb.spotlightCount) live macOS entries")
        print("  PASS: QueryMenu responded cleanly (\(cb.menuItemsCount) top-level menus; grant Accessibility for full tree)")
        print("  PASS: TrustedPeerStore persisted paired device \"\(peers[0].deviceName)\"")
    }

    static func runFullPipelineBenchmark(frameCount: Int, width: Int32, height: Int32) async throws {
        let hostReady = SignalBox()
        final class BenchHostCb: HostEventCallback, @unchecked Sendable {
            let box: SignalBox
            init(_ box: SignalBox) { self.box = box }
            func onClientPaired(peerId: String, deviceName: String) {}
            func onClientConnected(peerId: String, deviceName: String, sessionId: UInt64) { box.signal(sessionID: sessionId) }
            func onClientDisconnected(peerId: String, reason: String) {}
            func onControlEvent(event: FfiControlEvent) {}
            func onSemanticEvent(event: FfiSemanticEvent) {}
            func onBitrateUpdated(decision: FfiBitrateDecision) {}
        }

        let host = try FfiMoteHost.start(
            config: FfiHostConfig(hostName: "BenchMac", storageDir: nil, enableMdns: false, enableRelay: false, customRelayUrl: nil),
            callback: BenchHostCb(hostReady)
        )
        let ticket = try host.createPairingTicketJson(ttlSecs: 60)

        let client = try FfiMoteClient.start(
            config: FfiClientConfig(
                deviceName: "BenchPhone",
                platform: 2,
                storageDir: nil,
                enableMdns: false,
                enableRelay: false,
                customRelayUrl: nil,
                maxWidth: UInt32(width),
                maxHeight: UInt32(height),
                maxFps: 60
            )
        )

        final class BenchMetrics: @unchecked Sendable {
            private let lock = NSLock()
            private var latenciesByFrame: [(UInt32, UInt64)] = []
            private var totalEncodedBytes: Int = 0
            let done = SignalBox()
            let targetFrames: Int
            init(targetFrames: Int) { self.targetFrames = targetFrames }

            func addBytes(_ n: Int) {
                lock.lock()
                totalEncodedBytes += n
                lock.unlock()
            }

            func record(frameId: UInt32, latencyUs: UInt64) {
                lock.lock()
                latenciesByFrame.append((frameId, latencyUs))
                let reached = latenciesByFrame.count >= targetFrames
                lock.unlock()
                if reached { done.signal() }
            }

            func snapshot() -> ([(UInt32, UInt64)], Int) {
                lock.lock()
                defer { lock.unlock() }
                return (latenciesByFrame, totalEncodedBytes)
            }
        }

        let metrics = BenchMetrics(targetFrames: frameCount)
        let decoder = LowLatencyVideoDecoder(codec: .hevc) { decoded in
            let elapsedUs = decoded.decodeDoneTimestampUs >= decoded.captureTimestampUs
                ? (decoded.decodeDoneTimestampUs - decoded.captureTimestampUs)
                : 0
            metrics.record(frameId: decoded.frameId, latencyUs: elapsedUs)
        }

        final class BenchClientCb: ClientEventCallback, @unchecked Sendable {
            let decoder: LowLatencyVideoDecoder
            let metrics: BenchMetrics
            init(decoder: LowLatencyVideoDecoder, metrics: BenchMetrics) {
                self.decoder = decoder
                self.metrics = metrics
            }
            func onConnected(hostName: String, ackProto: Data) {}
            func onDisconnected(reason: String) {}
            func onRelayInterruption() {}
            func onControlEvent(event: FfiControlEvent) {}
            func onSemanticEvent(event: FfiSemanticEvent) {}
            func onVideoFrame(frame: FfiVideoFrame) {
                metrics.addBytes(frame.payload.count)
                _ = decoder.decode(
                    annexBData: frame.payload,
                    frameId: frame.frameId,
                    captureTimestampUs: frame.captureTsUs
                )
            }
            func onAudioFrame(frame: FfiAudioFrame) {}
        }

        try client.connectWithTicketJson(ticketJson: ticket, callback: BenchClientCb(decoder: decoder, metrics: metrics))
        await hostReady.wait()
        let mediaSessionID = hostReady.sessionID

        let encoder = try LowLatencyVideoEncoder(
            width: width,
            height: height,
            fps: 60,
            codec: .hevc,
            initialBitrateKbps: 8_000,
            maxBitrateKbps: 10_400
        ) { encoded in
            let ffiFrame = FfiVideoFrame(
                frameId: encoded.frameId,
                gopId: encoded.gopId,
                isKeyframe: encoded.isKeyframe,
                codec: encoded.codec.rawValue,
                colorSpace: 1,
                streamKind: 0,
                captureTsUs: encoded.captureTimestampUs,
                payload: encoded.annexBData
            )
            try? host.sendVideoFrame(frame: ffiFrame, sessionId: mediaSessionID)
        }

        let bufferRing = try (0..<3).map { _ in try makeNV12Buffer(width: Int(width), height: Int(height)) }
        fillMovingPattern(pixelBuffer: bufferRing[0], frameIndex: 0)
        encoder.encode(
            pixelBuffer: bufferRing[0],
            captureTimestampUs: UInt64(Date().timeIntervalSince1970 * 1_000_000)
        )
        try await Task.sleep(nanoseconds: 300_000_000)

        for i in 1..<frameCount {
            let pb = bufferRing[i % bufferRing.count]
            fillMovingPattern(pixelBuffer: pb, frameIndex: i)
            let captureUs = UInt64(Date().timeIntervalSince1970 * 1_000_000)
            encoder.encode(pixelBuffer: pb, captureTimestampUs: captureUs)
            try await Task.sleep(nanoseconds: 16_666_667)
        }
        encoder.flush()

        await metrics.done.wait()
        let (allPairs, totalBytes) = metrics.snapshot()

        client.shutdown()
        host.shutdown()

        let coldFrame0Ms = Double(allPairs.first(where: { $0.0 == 0 })?.1 ?? 0) / 1000.0
        let steady = allPairs.filter { $0.0 >= 5 }.map(\.1).sorted()
        guard !steady.isEmpty else {
            throw NSError(domain: "MoteBenchmark", code: 2, userInfo: [NSLocalizedDescriptionKey: "Insufficient steady-state frames"])
        }

        let p50 = Double(steady[steady.count / 2]) / 1000.0
        let p95 = Double(steady[(steady.count * 95) / 100]) / 1000.0
        let p99 = Double(steady[(steady.count * 99) / 100]) / 1000.0
        let avgKB = Double(totalBytes) / Double(allPairs.count) / 1024.0
        let estMbps = (Double(totalBytes) * 8.0) / (Double(allPairs.count) / 60.0) / 1_000_000.0

        print("  PASS: Decoded \(allPairs.count)/\(frameCount) portrait HiDPI HEVC frames end-to-end!")
        print(String(format: "  Cold-Start Frame 0 (Media Engine Init): %.2fms", coldFrame0Ms))
        print(String(format: "  Steady-State Glass-to-Glass (Encode + iroh QUIC + Decode): p50=%.2fms | p95=%.2fms | p99=%.2fms", p50, p95, p99))
        print(String(format: "  Avg Frame Size: %.1f KB (Effective Bitrate: %.2f Mbps @ 60fps)", avgKB, estMbps))
    }

    static func makeNV12Buffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let pb else {
            throw NSError(domain: "MoteBenchmark", code: 3, userInfo: [NSLocalizedDescriptionKey: "CVPixelBufferCreate failed: \(status)"])
        }
        return pb
    }

    static func fillMovingPattern(pixelBuffer: CVPixelBuffer, frameIndex: Int) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let h = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let w = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let ptr = yBase.assumingMemoryBound(to: UInt8.self)
            let shift = (frameIndex * 12) % max(1, h)
            for row in 0..<h {
                let band = ((row + shift) / 32) % 2 == 0 ? UInt8(36) : UInt8(210)
                memset(ptr.advanced(by: row * yStride), Int32(band), w)
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            let h = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            memset(uvBase, 128, uvStride * h)
        }
    }
}
