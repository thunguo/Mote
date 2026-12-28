import AudioToolbox
import CoreAudio
import Foundation

public enum AudioTapError: Error, LocalizedError {
    case tapCreationFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .tapCreationFailed(let status):
            return "CoreAudio system tap creation failed (OSStatus \(status))"
        }
    }
}

/// Driverless macOS 14.2+ system audio capture using Apple CoreAudio Process Tap API
/// (`AudioHardwareCreateProcessTap`), removing any need for BlackHole or virtual audio drivers.
public final class SystemAudioTapManager: @unchecked Sendable {
    private var tapID: AudioObjectID = kAudioObjectUnknown

    public init() {}

    deinit {
        stop()
    }

    /// Creates a global stereo mixdown tap excluding our own process to prevent echo loops.
    public func prepareSystemTap() throws -> AudioObjectID {
        stop()
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.name = "Mote System Audio Tap"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        let status = AudioHardwareCreateProcessTap(desc, &createdTapID)
        guard status == noErr else {
            throw AudioTapError.tapCreationFailed(status)
        }
        self.tapID = createdTapID
        return createdTapID
    }

    public func stop() {
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
    }
}
