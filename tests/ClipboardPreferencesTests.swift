import Foundation

@main
struct ClipboardPreferencesTests {
    static func main() {
        let name = "mote.clipboard.test." + UUID().uuidString
        let store = UserDefaults(suiteName: name)!
        defer { store.removePersistentDomain(forName: name) }
        var policy = ClipboardPreferences(store)
        precondition(!policy.uploads && !policy.downloads)
        for old in [true, false] {
            store.set(old, forKey: "mote.ios.auto_sync_clipboard")
            policy = ClipboardPreferences(store)
            precondition(policy.uploads == old && !policy.downloads)
        }
        for upload in [false, true] {
            for download in [false, true] {
                policy.phoneToMac = upload
                policy.macToPhone = download
                for on in [true, false, true] {
                    policy.enabled = on
                    policy.save(store)
                    let loaded = ClipboardPreferences(store)
                    precondition(loaded == policy)
                    precondition(loaded.uploads == (on && upload))
                    precondition(loaded.downloads == (on && download))
                }
            }
        }
        print("Clipboard opt-in, migration and direction tests passed")
    }
}
