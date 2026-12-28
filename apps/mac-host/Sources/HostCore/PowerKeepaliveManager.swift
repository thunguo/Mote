import Foundation
import IOKit.pwr_mgt

/// Prevents macOS App Nap from throttling Mote's background QUIC host socket AND optionally
/// holds an Apple IOKit power assertion (`PreventUserIdleSystemSleep`) while a mobile client
/// is actively connected — releasing it immediately upon disconnect.
public final class PowerKeepaliveManager: @unchecked Sendable {
    private let lock = NSLock()
    private var appNapActivity: NSObjectProtocol?
    private var sleepAssertionID: IOPMAssertionID = 0
    private var hasSleepAssertion: Bool = false
    private var preventSleepEnabled: Bool = true
    private var isClientConnected: Bool = false

    public init(preventSleepEnabled: Bool = true) {
        self.preventSleepEnabled = preventSleepEnabled
    }

    deinit {
        stopAll()
    }

    /// Disables macOS App Nap for the lifetime of the Host service so QUIC keepalives and
    /// incoming 5G/WAN connections wake instantaneously even when the menu bar popover is closed.
    public func startAppNapGuard() {
        lock.lock()
        defer { lock.unlock() }
        guard appNapActivity == nil else { return }
        appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Mote low-latency remote QUIC host service"
        )
    }

    public func setPreventSleepEnabled(_ enabled: Bool) {
        lock.lock()
        preventSleepEnabled = enabled
        let shouldHold = enabled && isClientConnected
        lock.unlock()
        updateSleepAssertion(hold: shouldHold)
    }

    public func setClientConnected(_ connected: Bool) {
        lock.lock()
        isClientConnected = connected
        let shouldHold = preventSleepEnabled && connected
        lock.unlock()
        updateSleepAssertion(hold: shouldHold)
    }

    public func stopAll() {
        updateSleepAssertion(hold: false)
        lock.lock()
        if let token = appNapActivity {
            ProcessInfo.processInfo.endActivity(token)
            appNapActivity = nil
        }
        lock.unlock()
    }

    private func updateSleepAssertion(hold: Bool) {
        lock.lock()
        defer { lock.unlock() }

        if hold {
            guard !hasSleepAssertion else { return }
            var id: IOPMAssertionID = 0
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Mote active mobile remote control session" as CFString,
                &id
            )
            if status == kIOReturnSuccess {
                sleepAssertionID = id
                hasSleepAssertion = true
            }
        } else {
            guard hasSleepAssertion else { return }
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
            hasSleepAssertion = false
        }
    }
}
