import Foundation

/// Accessed only on the audio queue. AVAudioPlayerNode may complete buffers
/// after stop(), so completions carry the generation in which they were queued.
struct AudioPlaybackState {
    private var requested = false
    private var interrupted = false
    private var generation: UInt64 = 0
    private(set) var queued = 0
    var shouldPlay: Bool { requested && !interrupted }
    var freeSlots: Int { 9 - queued } // 9 × 20 ms

    mutating func requestPlayback() { requested = true }

    mutating func stop() {
        requested = false
        interrupted = false
        flush()
    }

    mutating func beginInterruption() {
        guard requested else { return }
        interrupted = true
        flush()
    }

    mutating func endInterruption(shouldResume: Bool) {
        guard interrupted else { return }
        interrupted = false
        if !shouldResume { requested = false }
    }

    mutating func flush() {
        generation &+= 1
        queued = 0
    }

    mutating func reserve() -> UInt64? {
        guard shouldPlay, freeSlots > 0 else { return nil }
        queued += 1
        return generation
    }

    mutating func complete(_ token: UInt64) {
        guard token == generation, queued > 0 else { return }
        queued -= 1
    }
}

#if os(iOS)
import AVFoundation

/// 48 kHz stereo Opus decoded by Rust and played through AVAudioEngine.
/// Node, decoder and playback state are confined to decodeQueue.
public final class OpusAudioPlayer: @unchecked Sendable {
    private let decodeQueue = DispatchQueue(label: "mote.ios.audio.opus", qos: .userInteractive)
    private let pendingPackets = DispatchSemaphore(value: 3)
    private var decoder: FfiOpusDecoder?
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let outputFormat: AVAudioFormat
    private var state = AudioPlaybackState()
    private var isNodeAttached = false
    private var active = false
    private var lastSeq: UInt32?
    private var observers: [NSObjectProtocol] = []

    public init() {
        outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        )!
        observeAudioSessionNotifications()
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        stopOutput(deactivate: true)
    }

    public func start() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.state.requestPlayback()
            self.startIfNeeded()
        }
    }

    public func stop() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.state.stop()
            self.stopOutput(deactivate: true)
        }
    }

    public func enqueue(seq: UInt32, opusPacket: Data) {
        // Bound compressed packets as well as PCM buffers. Never stall QUIC
        // while AVAudioSession activates or the output device changes.
        let received = DispatchTime.now()
        guard pendingPackets.wait(timeout: .now()) == .success else { return }
        decodeQueue.async { [weak self, pendingPackets] in
            defer { pendingPackets.signal() }
            guard let self, self.state.shouldPlay, self.active,
                  DispatchTime.now() < received + .milliseconds(180),
                  self.engine.isRunning, self.playerNode.isPlaying else { return }
            self.decodeAndSchedule(seq: seq, opusPacket: opusPacket)
        }
    }

    private func startIfNeeded() {
        guard state.shouldPlay else { return }
        if active && engine.isRunning && playerNode.isPlaying { return }
        if active {
            state.flush()
            stopOutput(deactivate: false)
        }
        let session = AVAudioSession.sharedInstance()
        do {
            decoder = try FfiOpusDecoder()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setPreferredSampleRate(48_000)
            try? session.setPreferredIOBufferDuration(0.010)
            try session.setActive(true)
            active = true
            if !isNodeAttached {
                engine.attach(playerNode)
                engine.connect(playerNode, to: engine.mainMixerNode, format: outputFormat)
                isNodeAttached = true
            }
            try engine.start()
            playerNode.play()
        } catch {
            stopOutput(deactivate: true)
        }
    }

    private func stopOutput(deactivate: Bool) {
        if isNodeAttached { playerNode.stop() }
        if engine.isRunning { engine.stop() }
        lastSeq = nil
        decoder = nil
        if active && deactivate {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        active = false
    }

    private func decodeAndSchedule(seq: UInt32, opusPacket: Data) {
        guard let decoder, state.freeSlots > 0, seq != lastSeq else { return }
        // Conceal one lost packet only if the new packet will still fit.
        if let lastSeq, seq == lastSeq &+ 2, state.freeSlots > 1,
           let plc = try? decoder.decodeToPcmF32(opusPacket: Data()) {
            scheduleInterleavedPCM(plc)
        }
        guard let pcm = try? decoder.decodeToPcmF32(opusPacket: opusPacket), !pcm.isEmpty else { return }
        lastSeq = seq

        // Prime one silent 20 ms cushion only on a genuine underrun.
        if state.queued == 0,
           let silence = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 960),
           let channels = silence.floatChannelData {
            silence.frameLength = 960
            for channel in 0..<2 { channels[channel].update(repeating: 0, count: 960) }
            schedule(silence)
        }
        scheduleInterleavedPCM(pcm)
    }

    private func scheduleInterleavedPCM(_ interleavedBytes: Data) {
        let frameCount = interleavedBytes.count / (2 * MemoryLayout<Float>.size)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let channelData = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        interleavedBytes.withUnsafeBytes { raw in
            let floats = raw.bindMemory(to: Float.self)
            for i in 0..<frameCount {
                channelData[0][i] = floats[i * 2]
                channelData[1][i] = floats[i * 2 + 1]
            }
        }
        schedule(buffer)
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        guard let token = state.reserve() else { return }
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataRendered) { [weak self] _ in
            self?.decodeQueue.async { [weak self] in self?.state.complete(token) }
        }
    }

    private func observeAudioSessionNotifications() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let resume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
            self?.decodeQueue.async { [weak self] in
                guard let self else { return }
                switch type {
                case .began:
                    self.state.beginInterruption()
                    self.stopOutput(deactivate: false)
                case .ended:
                    self.state.endInterruption(shouldResume: resume)
                    self.startIfNeeded()
                @unknown default: break
                }
            }
        })

        // The engine may stop after the route-change notification arrives.
        let recover: @Sendable (Notification) -> Void = { [weak self] _ in
            self?.decodeQueue.async { [weak self] in self?.startIfNeeded() }
        }
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil, using: recover
        ))
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil, using: recover
        ))
    }
}
#endif
