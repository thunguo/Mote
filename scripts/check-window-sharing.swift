// Run once on macOS with: swift scripts/check-window-sharing.swift <bundle-id>
// Read WindowServer metadata only. Never activate an app, capture pixels or inspect titles.
import AppKit

guard CommandLine.arguments.count == 2, !CommandLine.arguments[1].isEmpty else {
    print("Usage: swift scripts/check-window-sharing.swift <bundle-id>")
    exit(64)
}

let apps = NSRunningApplication.runningApplications(withBundleIdentifier: CommandLine.arguments[1])
guard apps.count == 1, let app = apps.first else {
    print("Expected one running instance, found \(apps.count). No windows checked.")
    exit(1)
}
guard let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
    as? [[String: Any]] else {
    print("Window list unavailable.")
    exit(1)
}

print("active=\(app.isActive) hidden=\(app.isHidden)")
var count = 0
for row in rows where row[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier
    && row[kCGWindowLayer as String] as? Int == 0 {
    // Stage Manager can shrink a known window below 120pt while keeping it on screen.
    guard let id = row[kCGWindowNumber as String] as? CGWindowID,
          let bounds = row[kCGWindowBounds as String] as? [String: CGFloat],
          let width = bounds["Width"], let height = bounds["Height"],
          width > 0, height > 0 else { continue }
    let onScreen = row[kCGWindowIsOnscreen as String] as? Bool == true
    let state = row[kCGWindowSharingState as String] as? Int
    let sharing = state.map(String.init) ?? "unknown"
    print("#\(id) \(Int(width))x\(Int(height))pt onScreen=\(onScreen) sharing=\(sharing)")
    count += 1
}
if count == 0 {
    print("No nonempty layer-0 windows. Sharing state unknown.")
    exit(1)
}
print("0 = not shared. 1 or 2 = eligible for a frame check. No video was sampled.")
