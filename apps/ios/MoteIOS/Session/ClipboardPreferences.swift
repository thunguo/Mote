import Foundation

/// Automatic sharing is opt-in. An old explicit “on” applied only to foreground
/// uploads, and must not silently grant permission to overwrite the phone.
struct ClipboardPreferences: Equatable {
    var enabled: Bool
    var phoneToMac: Bool
    var macToPhone: Bool

    var uploads: Bool { enabled && phoneToMac }
    var downloads: Bool { enabled && macToPhone }

    init(_ defaults: UserDefaults = .standard) {
        let key = "mote.ios.auto_sync_clipboard"
        enabled = defaults.bool(forKey: key)
        phoneToMac = defaults.object(forKey: key + ".upload") as? Bool ?? true
        macToPhone = defaults.bool(forKey: key + ".download")
    }

    func save(_ defaults: UserDefaults = .standard) {
        let key = "mote.ios.auto_sync_clipboard"
        defaults.set(phoneToMac, forKey: key + ".upload")
        defaults.set(macToPhone, forKey: key + ".download")
        defaults.set(enabled, forKey: key)
    }
}
