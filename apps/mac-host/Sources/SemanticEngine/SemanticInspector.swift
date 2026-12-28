import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import OSLog

public struct SemanticWindowInfo: Sendable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let appName: String
    public let bundleID: String
    public let title: String
    public let frame: CGRect
    public let minSize: CGSize
    public let isFocused: Bool
}

/// WindowServer and AX report global points, including negative coordinates
/// on secondary displays. Tolerate rounding across APIs, not user edits.
public struct WindowPlacement: Sendable {
    public let original: CGRect
    public let applied: CGRect

    public init(original: CGRect, applied: CGRect) {
        self.original = original
        self.applied = applied
    }

    static func agrees(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2
            && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }

    public func restoreTarget(currentAXFrame: CGRect) -> CGRect? {
        // Both reads are from the same AX object. Even a one-point move
        // belongs to the user and invalidates our previous adjustment.
        currentAXFrame == applied && original != applied ? original : nil
    }

    /// A matching sample during an animation can still be transient. Count
    /// repeated *pairs*, never reuse a run of samples from a previous size.
    public struct Readback {
        private var lastAX: CGRect?
        private var lastServer: CGRect?
        private var count = 0

        public init() {}

        public mutating func settled(ax: CGRect, server: CGRect, expected: CGRect, staged: Bool = false) -> Bool {
            count = ax == lastAX && server == lastServer ? count + 1 : 1
            lastAX = ax
            lastServer = server
            // A thumbnail already present at disconnect has unrelated global
            // bounds. It cannot be raised just to verify its original frame.
            guard staged || WindowPlacement.agrees(ax, server) else { return false }
            return count >= (WindowPlacement.agrees(ax, expected) ? 2 : 6)
        }
    }

    public static func target(mode: UInt8, current: CGRect, display: CGRect, visible: CGRect,
                              visited: Bool, manualLayout: Bool, original: CGRect?) -> CGRect? {
        guard !current.isEmpty, !visible.isEmpty, display.contains(current),
              display.contains(visible), !agrees(display, current) || original != nil else { return nil }
        let target: CGRect
        switch mode {
        case 0 where !visited && !manualLayout, 251:
            target = visible
        case 252:
            let width = min(visible.width, max(460, (visible.height * 0.56).rounded()))
            target = CGRect(x: (visible.midX - width / 2).rounded(), y: visible.minY,
                            width: width, height: visible.height)
        case 253:
            guard let original, display.contains(original) else { return nil }
            return original
        default:
            return nil // Includes 255 (keep current size).
        }
        return agrees(target, current) ? nil : target
    }
}

public struct SemanticPaneRegion: Sendable {
    public let label: String
    public let boundsNorm: CGRect
    public let isPrimary: Bool
}

public struct SemanticFocusInput: Sendable {
    public let isEditable: Bool
    public let inputRectNorm: CGRect
    public let role: String
    public let isSecure: Bool
    public internal(set) var navigationHit = false
    public internal(set) var caretRectNorm: CGRect?
}

public struct SemanticMenuNode: Sendable {
    public let nodeID: UInt64
    public let title: String
    public let shortcut: String
    public let enabled: Bool
    public let isSeparator: Bool
    public let checked: Bool
    public let children: [SemanticMenuNode]
}

public struct InstalledAppInfo: Sendable {
    public let appName: String
    public let bundleID: String
    public let appPath: String
    public let isRunning: Bool
}

/// Universal macOS Accessibility (`AXUIElement`) engine.
///
/// Key safeguards:
/// - Runs strictly on a dedicated serial background queue (never stalls MainActor or video pipeline).
/// - Sets a 150ms Mach IPC messaging timeout on inspected app elements.
/// - Automatically enables `AXManualAccessibility = true` for Electron / Chromium apps.
/// - Never recursively crawls deep DOM trees; uses targeted depth-bounded queries only.
public final class SemanticInspector: @unchecked Sendable {
    private let axQueue = DispatchQueue(label: "mote.semantic.ax", qos: .userInitiated)
    // Scanning application bundles must not queue in front of an AX raise or tap.
    private let catalogQueue = DispatchQueue(label: "mote.semantic.catalog", qos: .utility)
    // Only touched on axQueue. No selected text or document content is read.
    private enum TapTarget {
        case field(AXUIElement, secure: Bool)
        case opaque(OpaqueInputWitness, paste: AXUIElement)
    }
    private var tappedTarget: (id: UInt64, target: TapTarget)?
    private var tapGeneration: UInt64 = 0

    // Session only, confined to axQueue. Keep the actual AX reference for
    // reversibility even after another document fills the same rectangle.
    private struct Adjustment {
        let element: AXUIElement
        let placement: WindowPlacement
        let displayID: CGDirectDisplayID
        let display: CGRect
    }
    private var visits: [CGWindowID: (pid: pid_t, adjustment: Adjustment?)] = [:]
    private let iconLock = NSLock()
    private var appIconPngCache: [String: Data] = [:]
    private var electronActivatedPids: Set<pid_t> = []
    private let menuBar = MenuBarInspector()

    public init() {}

    /// Extracts and caches a crisp 96x96 Retina PNG icon for any installed/running macOS app by bundle ID.
    /// Cached in memory so subsequent Stage snapshots cost ~0ms.
    public func appIconPNG(bundleID: String, pixelSize: Int = 96) -> Data {
        guard !bundleID.isEmpty else { return Data() }
        iconLock.lock()
        if let cached = appIconPngCache[bundleID] {
            iconLock.unlock()
            return cached
        }
        iconLock.unlock()

        let url: URL? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.bundleURL
        guard let appURL = url else { return Data() }

        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return Data()
        }
        rep.size = NSSize(width: pixelSize, height: pixelSize)
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            icon.draw(in: NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        }
        NSGraphicsContext.restoreGraphicsState()

        let png = rep.representation(using: .png, properties: [:]) ?? Data()
        iconLock.lock()
        appIconPngCache[bundleID] = png
        iconLock.unlock()
        return png
    }

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let opts = ["AXTrustedCheckOptionPrompt" as CFString: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    /// Force Chromium/Electron apps to expose their native Accessibility tree on demand.
    private func ensureElectronAccessibility(for pid: pid_t) {
        guard !electronActivatedPids.contains(pid) else { return }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.15)
        let res = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if res == .success {
            electronActivatedPids.insert(pid)
        }
    }

    private static func windowInfo(_ entry: [String: Any], front: pid_t? = nil,
                                   includeThumbnail: Bool = false) -> SemanticWindowInfo? {
        guard entry[kCGWindowLayer as String] as? Int == 0,
              let id = entry[kCGWindowNumber as String] as? CGWindowID,
              let pid = entry[kCGWindowOwnerPID as String] as? pid_t, pid > 0,
              let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat],
              let x = bounds["X"], let y = bounds["Y"], let w = bounds["Width"], let h = bounds["Height"],
              w > 0, h > 0, includeThumbnail || (w >= 120 && h >= 120) else { return nil }
        let app = NSRunningApplication(processIdentifier: pid)
        let name = (entry[kCGWindowOwnerName as String] as? String) ?? app?.localizedName ?? "App"
        let sharing = entry[kCGWindowSharingState as String] as? Int
        let title = sharing == 1 || sharing == 2 ? entry[kCGWindowName as String] as? String : nil
        return SemanticWindowInfo(windowID: id, pid: pid, appName: name, bundleID: app?.bundleIdentifier ?? "",
                                  title: title.flatMap { $0.isEmpty ? nil : $0 } ?? name,
                                  frame: CGRect(x: x, y: y, width: w, height: h),
                                  minSize: CGSize(width: min(w, 420), height: min(h, 420)), isFocused: pid == front)
    }

    // A window can be minimized, hidden or staged between a snapshot and the tap.
    // Only look up the explicitly selected ID, never expose all off-screen documents.
    private static func selectedWindow(_ id: CGWindowID, sharedOnly: Bool = false) -> SemanticWindowInfo? {
        guard id != 0, let entries = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let entry = entries.first, let window = windowInfo(entry, includeThumbnail: true),
              window.windowID == id else { return nil }
        if sharedOnly {
            guard let sharing = entry[kCGWindowSharingState as String] as? Int,
                  sharing == 1 || sharing == 2 else { return nil }
        }
        return window
    }

    /// A foreground check must not queue behind AX traversal or resolve
    /// application metadata for every other document in the desktop list.
    public static func frontDocument(pid: pid_t) -> SemanticWindowInfo? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                        kCGNullWindowID) as? [[String: Any]] else { return nil }
        for entry in entries where entry[kCGWindowOwnerPID as String] as? pid_t == pid {
            if let window = windowInfo(entry, front: pid) { return window }
        }
        return nil
    }

    public func listWindows() async -> [SemanticWindowInfo] {
        await withCheckedContinuation { cont in
            axQueue.async {
                let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
                var front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                var results: [SemanticWindowInfo] = []
                for entry in rawList {
                    guard let window = Self.windowInfo(entry, front: front) else { continue }
                    if window.isFocused { front = nil }
                    results.append(window)
                }
                cont.resume(returning: results)
            }
        }
    }

    /// Detects structural split panes (`AXSplitGroup` / `AXScrollArea`) inside the active window
    /// for universal wide-app Pane Mode snapping (zero per-app hardcoding).
    public func probePaneRegions(pid: pid_t, windowFrame: CGRect) async -> [SemanticPaneRegion] {
        await withCheckedContinuation { cont in
            axQueue.async {
                guard Self.isAccessibilityTrusted(prompt: false), windowFrame.width > 1, windowFrame.height > 1 else {
                    cont.resume(returning: [])
                    return
                }
                self.ensureElectronAccessibility(for: pid)
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.15)
                guard let winEl = Self.focusedWindow(of: appEl) else {
                    cont.resume(returning: [])
                    return
                }

                var candidateRects: [CGRect] = []
                Self.collectSplitPanes(element: winEl, depth: 0, maxDepth: 4, out: &candidateRects)

                let panes: [SemanticPaneRegion] = candidateRects.enumerated().compactMap { idx, rect in
                    let nx = max(0, min(1, (rect.minX - windowFrame.minX) / windowFrame.width))
                    let ny = max(0, min(1, (rect.minY - windowFrame.minY) / windowFrame.height))
                    let nw = max(0, min(1 - nx, rect.width / windowFrame.width))
                    let nh = max(0, min(1 - ny, rect.height / windowFrame.height))
                    guard nw >= 0.15, nh >= 0.35 else { return nil }
                    return SemanticPaneRegion(
                        label: idx == 0 ? "sidebar" : (idx == 1 ? "main" : "pane-\(idx + 1)"),
                        boundsNorm: CGRect(x: nx, y: ny, width: nw, height: nh),
                        isPrimary: false
                    )
                }

                // Mark largest area pane as primary.
                if let maxIdx = panes.indices.max(by: {
                    (panes[$0].boundsNorm.width * panes[$0].boundsNorm.height)
                        < (panes[$1].boundsNorm.width * panes[$1].boundsNorm.height)
                }) {
                    let marked = panes.enumerated().map { i, p in
                        SemanticPaneRegion(label: i == maxIdx ? "main" : p.label, boundsNorm: p.boundsNorm, isPrimary: i == maxIdx)
                    }
                    cont.resume(returning: marked)
                } else {
                    cont.resume(returning: [])
                }
            }
        }
    }

    private struct TapObservation: Sendable {
        var focus = SemanticFocusInput(isEditable: false, inputRectNorm: .zero, role: "", isSecure: false)
        var final = false
        var opaque: OpaqueInputWitness?
    }

    /// One CG mouse-down is posted even for a click with a double-click count.
    public static func expectedClickCount() -> UInt32 { OpaqueInputWitness.clickCount() &+ 1 }

    /// A short, cancellable series after one explicit click. No background polling.
    public func inspectInputAfterTap(pid: pid_t, screenPoint: CGPoint, windowFrame: CGRect,
                                     tapID: UInt64, windowID: CGWindowID, clicks: UInt32) async -> SemanticFocusInput {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(TapInputTiming.deadlineMs) / 1000
        let generation: UInt64 = await withCheckedContinuation { continuation in
            axQueue.async { continuation.resume(returning: self.tapGeneration) }
        }
        var previous: OpaqueInputWitness?
        var last = TapObservation()
        for delay in TapInputTiming.delaysMs {
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { break }
            guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { break }
            let prior = previous
            let result: TapObservation = await withCheckedContinuation { continuation in
                axQueue.async {
                    guard generation == self.tapGeneration else {
                        continuation.resume(returning: TapObservation(final: true))
                        return
                    }
                    continuation.resume(returning: self.observeTap(pid: pid, point: screenPoint, stream: windowFrame,
                        tap: tapID, window: windowID, deadline: deadline))
                }
            }
            guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { break }
            if result.final { return result.focus }
            last = result
            previous = nil
            if let witness = result.opaque, witness.clicks == clicks,
               await OpaqueInputWitness.hasTextPointer(at: screenPoint), !Task.isCancelled {
                if let prior, prior.matches(point: screenPoint, clicks: witness.clicks, windowFrame: witness.windowFrame) {
                    let confirmed = await confirmOpaque(pid: pid, window: windowID, tap: tapID,
                                                        witness: witness, deadline: deadline, generation: generation)
                    if confirmed && !Task.isCancelled && ProcessInfo.processInfo.systemUptime < deadline {
                        return SemanticFocusInput(isEditable: true, inputRectNorm: .zero, role: "opaque",
                                                  isSecure: false)
                    }
                }
                previous = witness
            }
        }
        return last.focus
    }

    private static func owner(_ element: AXUIElement, is pid: pid_t) -> Bool {
        var found: pid_t = 0
        return AXUIElementGetPid(element, &found) == .success && found == pid
    }

    /// Query both sources. Some applications publish the new focus through
    /// the application before the system-wide accessibility object updates.
    private static func focusedElements(_ app: AXUIElement, _ system: AXUIElement,
                                        pid: pid_t, strict: Bool = false) -> (elements: [AXUIElement], absent: Bool) {
        var matches = [AXUIElement]()
        var absent = true
        for source in [app, system] {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(source, kAXFocusedUIElementAttribute as CFString, &value)
            if OpaqueInputWitness.unavailable(status) { continue }
            absent = false
            guard status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID(),
                  owner(value as! AXUIElement, is: pid) else {
                if strict { return ([], false) } // A timeout/foreign PID is not an absent canvas focus.
                continue
            }
            let element = value as! AXUIElement
            if !matches.contains(element) { matches.append(element) }
        }
        return (matches, absent)
    }

    private func observeTap(pid: pid_t, point: CGPoint, stream: CGRect, tap: UInt64, window: CGWindowID,
                            deadline: TimeInterval) -> TapObservation {
        let stop = TapObservation(final: true)
        guard Self.isAccessibilityTrusted(prompt: false), stream.contains(point),
              ProcessInfo.processInfo.systemUptime < deadline, Self.frontWindowMatches(pid: pid, id: window)
        else { return stop }
        ensureElectronAccessibility(for: pid)
        let app = AXUIElementCreateApplication(pid)
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.10)
        AXUIElementSetMessagingTimeout(app, 0.10)
        var raw: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &raw)
        if let raw, !Self.owner(raw, is: pid) { return stop }
        let focus = Self.focusedElements(app, system, pid: pid)
        var path = [AXUIElement]()
        var current = raw
        var navigation = false
        while let item = current, path.count < 8, Self.owner(item, is: pid),
              !path.contains(item), ProcessInfo.processInfo.systemUptime < deadline {
            let role = MenuAX.role(item)
            navigation = navigation || TapInputSignals.navigation.contains(role)
            // A toolbar can contain a real search field.
            if role == "AXToolbar" && !path.isEmpty { break }
            if TapInputSignals.controls.contains(role) {
                var blocked = stop
                blocked.focus.navigationHit = navigation
                return blocked
            }
            if role == "AXWindow" || role == "AXApplication" { break }
            path.append(item)
            current = MenuAX.element(item, kAXParentAttribute)
        }

        // A retained editor outside the tapped field cannot claim clicks in
        // chat history. A focused descendant can also be hit via its parent.
        // If the two sources disagree, let the focus settle. Never bind an
        // editor which validation of the very first keystroke would reject.
        if focus.elements.count > 1 { return TapObservation() }
        for candidate in focus.elements {
            let rect = Self.frameAttr(candidate)
            let direct = path.contains(candidate)
            guard direct || (!navigation && TapInputSignals.contains(point, in: rect)),
                  let field = Self.editableField(candidate, in: stream) else { continue }
            if field.role == "AXWebArea" && !direct { continue }
            var bounds = CGRect.zero
            if let rect, rect.intersects(stream) {
                let r = rect.intersection(stream)
                bounds = CGRect(x: (r.minX - stream.minX) / stream.width, y: (r.minY - stream.minY) / stream.height,
                                width: r.width / stream.width, height: r.height / stream.height)
            }
            var input = SemanticFocusInput(isEditable: true, inputRectNorm: bounds,
                                           role: field.subrole == "AXSearchField" ? field.subrole : field.role,
                                           isSecure: field.secure)
            if !field.secure { input.caretRectNorm = Self.caretBounds(candidate, in: stream) }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return stop }
            tappedTarget = (tap, .field(candidate, secure: field.secure))
            return TapObservation(focus: input, final: true)
        }
        var result = TapObservation()
        result.focus.navigationHit = navigation
        if navigation { result.final = true; return result }

        // Decline to infer an editor in any accessible document. A failed or
        // timed-out AX read is not evidence of an opaque canvas.
        guard window != 0, tap != 0, path.isEmpty, focus.absent, !IsSecureEventInputEnabled(),
              OpaqueInputWitness.unavailable(status) || (status == .success && raw.map(MenuAX.role) == "AXWindow"),
              let frame = Self.opaqueFrame(app), frame.contains(point),
              let cursor = CGEvent(source: nil)?.location, hypot(cursor.x - point.x, cursor.y - point.y) <= 3
        else { return result }
        result.opaque = OpaqueInputWitness(point: point, clicks: OpaqueInputWitness.clickCount(), windowFrame: frame)
        return result
    }

    private static func opaqueFrame(_ app: AXUIElement) -> CGRect? {
        guard let window = MenuAX.element(app, kAXFocusedWindowAttribute) ?? MenuAX.element(app, kAXMainWindowAttribute),
              let frame = frameAttr(window), frame.width >= 120, frame.height >= 120 else { return nil }
        var count = 0
        guard AXUIElementGetAttributeValueCount(window, kAXChildrenAttribute as CFString, &count) == .success,
              count <= 4 else { return nil }
        let children = MenuAX.children(window, limit: 5)
        guard children.count == count, children.allSatisfy({ MenuAX.role($0) == "AXButton" }) else { return nil }
        return frame
    }

    private func confirmOpaque(pid: pid_t, window: CGWindowID, tap: UInt64, witness: OpaqueInputWitness,
                               deadline: TimeInterval, generation: UInt64) async -> Bool {
        await withCheckedContinuation { continuation in
            axQueue.async {
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.1)
                guard generation == self.tapGeneration, ProcessInfo.processInfo.systemUptime < deadline,
                      let paste = Self.editMenuWitness(app, deadline: deadline),
                      ProcessInfo.processInfo.systemUptime < deadline,
                      Self.frontWindowMatches(pid: pid, id: window),
                      Self.stillOpaque(app, pid: pid, witness: witness, paste: paste),
                      ProcessInfo.processInfo.systemUptime < deadline else {
                    continuation.resume(returning: false)
                    return
                }
                self.tappedTarget = (tap, .opaque(witness, paste: paste))
                continuation.resume(returning: true)
            }
        }
    }

    /// Inspect shortcut metadata only. Do not open menus, read labels, perform
    /// actions or access the pasteboard. Require the edit command family.
    private static func editMenuWitness(_ app: AXUIElement, deadline: TimeInterval) -> AXUIElement? {
        guard let bar = MenuAX.element(app, kAXMenuBarAttribute) else { return nil }
        let keys = [kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute, kAXEnabledAttribute]
        for item in MenuAX.children(bar, limit: 9).dropFirst() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            guard let submenu = MenuAX.children(item, limit: 1).first else { continue }
            var signals = EditMenuSignals()
            var paste: AXUIElement?
            for entry in MenuAX.children(submenu, limit: 28) {
                guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                guard let attrs = MenuAX.attributes(entry, keys),
                      let key = attrs[kAXMenuItemCmdCharAttribute] as? String,
                      let mods = attrs[kAXMenuItemCmdModifiersAttribute] as? Int else { continue }
                let enabled = attrs[kAXEnabledAttribute] as? Bool == true
                signals.observe(key: key, modifiers: mods, enabled: enabled)
                if key.lowercased() == "v" && mods == 0 && enabled { paste = entry }
                if signals.supportsEditing { return paste }
            }
        }
        return nil
    }

    private static func stillOpaque(_ app: AXUIElement, pid: pid_t, witness: OpaqueInputWitness,
                                    paste: AXUIElement) -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.1)
        guard !IsSecureEventInputEnabled(), let current = CGEvent(source: nil)?.location,
              let frame = opaqueFrame(app),
              witness.matches(point: current, clicks: OpaqueInputWitness.clickCount(), windowFrame: frame),
              focusedElements(app, system, pid: pid).absent,
              boolAttr(paste, kAXEnabledAttribute) == true else { return false }
        var hit: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(system, Float(current.x), Float(current.y), &hit)
        if status == .success, let hit { return owner(hit, is: pid) && MenuAX.role(hit) == "AXWindow" }
        return OpaqueInputWitness.unavailable(status)
    }

    public func discardTappedTarget() {
        axQueue.async {
            self.tapGeneration &+= 1
            self.tappedTarget = nil
        }
    }

    /// One short-lived identity per multi-event commit. Only accessed on
    /// axQueue. Explicit keyboards can target terminals or an opaque canvas,
    /// so preserve an explicitly absent focus but never switch to a new one.
    public final class TextTarget: @unchecked Sendable {
        private struct Focus: Equatable {
            let element: AXUIElement?
            let clicks: UInt32
            let secure: Bool
        }
        private var initial: Focus?
        private var baseline: Progress?
        public init() {}

        enum Progress: Equatable {
            case selection(Int, Int)
            case count(Int)
            case unavailable

            func advanced(by units: Int) -> Progress? {
                guard units > 0 else { return nil }
                switch self {
                case let .selection(location, _) where location <= Int.max - units:
                    return .selection(location + units, 0)
                case let .count(count) where count <= Int.max - units:
                    return .count(count + units)
                default: return nil
                }
            }
        }

        // Numeric metadata only. Never read values, selected strings or the
        // length of a password. An AX timeout must not permit an unpaced post.
        private func progress() -> Progress? {
            guard let element = initial?.element, initial?.secure == false else { return .unavailable }
            AXUIElementSetMessagingTimeout(element, 0.10)
            var raw: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &raw)
            if status == .success {
                var range = CFRange()
                guard let raw, CFGetTypeID(raw) == AXValueGetTypeID(),
                      AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0
                else { return nil }
                return .selection(range.location, range.length)
            }
            guard OpaqueInputWitness.unavailable(status) else { return nil }
            let countStatus = AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &raw)
            if OpaqueInputWitness.unavailable(countStatus) { return .unavailable }
            guard countStatus == .success, let count = raw as? Int, count >= 0 else { return nil }
            return .count(count)
        }

        fileprivate func prepare() -> Bool {
            guard let live = progress(), baseline == nil || baseline == live else { return false }
            baseline = live
            return true
        }

        enum Receipt { case wait, advanced, unobservable, failed }
        fileprivate func receipt(units: Int) -> Receipt {
            guard let baseline, baseline != .unavailable else { return .unobservable }
            guard let expected = baseline.advanced(by: units), let live = progress() else { return .failed }
            if live == baseline { return .wait }
            guard live == expected else { return .failed }
            self.baseline = live
            return .advanced
        }

        func accepts(elements: [AXUIElement], absent: Bool, clicks: UInt32, secure: Bool) -> Bool {
            guard elements.count == 1 || (elements.isEmpty && absent) else { return false }
            let live = Focus(element: elements.first, clicks: clicks, secure: secure)
            if initial == nil { initial = live }
            return initial == live
        }
    }

    /// CGEvent posting is asynchronous. Never queue another chunk until
    /// the previous one has advanced the original field. Revalidate focus
    /// separately before the next post, even if the original field advanced.
    public func awaitTextReceipt(_ target: TextTarget, units: Int) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.30
        while !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline {
            do { try await Task.sleep(for: .milliseconds(6)) } catch { return false }
            let receipt: TextTarget.Receipt = await withCheckedContinuation { continuation in
                axQueue.async { continuation.resume(returning: target.receipt(units: units)) }
            }
            guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { return false }
            switch receipt {
            case .advanced: return true
            case .wait: continue
            case .failed: return false
            case .unobservable:
                // Secure fields and opaque terminals have no usable position.
                // Pace posts and let the next authorization recheck identity.
                do { try await Task.sleep(for: .milliseconds(24)) } catch { return false }
                return true
            }
        }
        return false
    }

    /// Called only for input or a debounced follow-up to input. No focus polling.
    /// Explicit keyboard commands (tapID 0) may target a canvas or terminal.
    public func checkInputTarget(pid: pid_t, windowID: CGWindowID, tapID: UInt64,
                                 stream: CGRect, includeCaret: Bool,
                                 commit: TextTarget? = nil) async -> (valid: Bool, caret: CGRect?) {
        await withCheckedContinuation { cont in
            axQueue.async {
                guard Self.frontWindowMatches(pid: pid, id: windowID) else {
                    cont.resume(returning: (false, nil))
                    return
                }
                if tapID == 0 && commit == nil {
                    cont.resume(returning: (true, nil))
                    return
                }
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.1)
                func currentFocus() -> (elements: [AXUIElement], absent: Bool) {
                    let system = AXUIElementCreateSystemWide()
                    AXUIElementSetMessagingTimeout(system, 0.1)
                    return Self.focusedElements(app, system, pid: pid, strict: commit != nil)
                }
                if tapID == 0, let commit {
                    let focus = currentFocus()
                    var secure = IsSecureEventInputEnabled()
                    if !secure, let element = focus.elements.first {
                        let attrs = MenuAX.attributes(element, [kAXRoleAttribute, kAXSubroleAttribute])
                        // A missing role must not authorize reading numeric
                        // positions from a potentially secure manual target.
                        secure = (attrs?[kAXRoleAttribute] as? String) == nil
                            || attrs?[kAXRoleAttribute] as? String == "AXSecureTextField"
                            || attrs?[kAXSubroleAttribute] as? String == "AXSecureTextField"
                    }
                    let valid = commit.accepts(elements: focus.elements, absent: focus.absent,
                                               clicks: OpaqueInputWitness.clickCount(), secure: secure)
                    cont.resume(returning: (valid && commit.prepare(), nil))
                    return
                }
                guard let target = self.tappedTarget, target.id == tapID else {
                    cont.resume(returning: (false, nil))
                    return
                }
                switch target.target {
                case let .field(element, secure):
                    let focused = currentFocus()
                    guard focused.elements.count == 1, focused.elements.first == element,
                          commit?.accepts(elements: focused.elements, absent: false, clicks: OpaqueInputWitness.clickCount(),
                                          secure: secure || IsSecureEventInputEnabled()) != false,
                          let field = Self.editableField(element, in: stream), field.secure == secure,
                          commit?.prepare() != false else {
                        cont.resume(returning: (false, nil))
                        return
                    }
                    let caret = includeCaret && !secure ? Self.caretBounds(element, in: stream) : nil
                    cont.resume(returning: (true, caret))
                case let .opaque(witness, paste):
                    let valid = windowID != 0 && Self.stillOpaque(app, pid: pid, witness: witness, paste: paste)
                    cont.resume(returning: (valid, nil))
                }
            }
        }
    }

    public static func frontWindowMatches(pid: pid_t, id: CGWindowID) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        if id == 0 { return true } // A sheet can own a separate CG window in the target process.
        guard let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                        kCGNullWindowID) as? [[String: Any]] else { return false }
        for entry in entries where entry[kCGWindowOwnerPID as String] as? pid_t == pid {
            guard entry[kCGWindowLayer as String] as? Int == 0,
                  let frame = entry[kCGWindowBounds as String] as? [String: CGFloat],
                  (frame["Width"] ?? 0) >= 120, (frame["Height"] ?? 0) >= 120 else { continue }
            return entry[kCGWindowNumber as String] as? CGWindowID == id
        }
        return false
    }

    static func normalizedCaret(_ rect: CGRect, in stream: CGRect) -> CGRect? {
        guard stream.width > 1, stream.height > 1, rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.height.isFinite, rect.height > 0, rect.height <= stream.height else { return nil }
        let box = CGRect(x: rect.origin.x, y: rect.origin.y, width: max(1, rect.width), height: rect.height)
            .intersection(stream)
        guard !box.isNull, !box.isEmpty else { return nil }
        return CGRect(x: (box.minX - stream.minX) / stream.width,
                      y: (box.minY - stream.minY) / stream.height,
                      width: box.width / stream.width, height: box.height / stream.height)
    }

    private static func caretBounds(_ element: AXUIElement, in stream: CGRect) -> CGRect? {
        var raw: CFTypeRef?
        var range = CFRange()
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0, range.length <= Int.max - range.location else { return nil }
        // Prefer the insertion point. Some text views only expose nonempty range bounds.
        let end = range.location + range.length
        for var candidate in [CFRange(location: end, length: 0), CFRange(location: max(0, end - 1), length: 1)] {
            var value: CFTypeRef?
            var rect = CGRect.zero
            guard let argument = AXValueCreate(.cfRange, &candidate),
                  AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                             argument, &value) == .success,
                  let value, CFGetTypeID(value) == AXValueGetTypeID(),
                  AXValueGetValue(value as! AXValue, .cgRect, &rect),
                  let normalized = normalizedCaret(rect, in: stream) else { continue }
            return normalized
        }
        return nil
    }

    private static func editableField(_ el: AXUIElement, in stream: CGRect) -> TapInputSignals? {
        func writable(_ key: String) -> Bool {
            var yes: DarwinBoolean = false
            return AXUIElementIsAttributeSettable(el, key as CFString, &yes) == .success && yes.boolValue
        }
        var signals = TapInputSignals(role: MenuAX.role(el), subrole: stringAttr(el, kAXSubroleAttribute) ?? "",
                                      enabled: boolAttr(el, kAXEnabledAttribute),
                                      editable: boolAttr(el, "AXEditable") ?? boolAttr(el, "AXIsEditable"))
        if signals.acceptsInput { return signals }
        guard !signals.secure, signals.enabled != false, signals.editable != false else { return nil }
        signals.writableValue = writable(kAXValueAttribute)
        if signals.acceptsInput { return signals }
        var raw: CFTypeRef?
        var range = CFRange()
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        signals.validRange = true
        if !signals.writableValue {
            signals.writableSelectionText = writable(kAXSelectedTextAttribute)
            signals.hasCaret = signals.writableSelectionText && caretBounds(el, in: stream) != nil
        }
        return signals.acceptsInput ? signals : nil
    }

    /// Inspects the OS-wide focused UI element to drive Mote's non-occluding native Input Bar.
    public func inspectFocusedInput(windowFrame: CGRect) async -> SemanticFocusInput {
        await withCheckedContinuation { cont in
            axQueue.async {
                guard Self.isAccessibilityTrusted(prompt: false), windowFrame.width > 1, windowFrame.height > 1 else {
                    cont.resume(returning: SemanticFocusInput(isEditable: false, inputRectNorm: .zero, role: "", isSecure: false))
                    return
                }
                let sysWide = AXUIElementCreateSystemWide()
                AXUIElementSetMessagingTimeout(sysWide, 0.15)
                var focusedObj: CFTypeRef?
                guard AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
                      let focusedEl = focusedObj else {
                    cont.resume(returning: SemanticFocusInput(isEditable: false, inputRectNorm: .zero, role: "", isSecure: false))
                    return
                }
                let el = focusedEl as! AXUIElement
                let role = Self.stringAttr(el, kAXRoleAttribute) ?? ""
                let subrole = Self.stringAttr(el, kAXSubroleAttribute) ?? ""
                let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
                let isEditable = editableRoles.contains(role) || subrole == "AXSearchField" || subrole == "AXSecureTextField"
                let isSecure = subrole == "AXSecureTextField"
                var rectNorm = CGRect.zero
                if let r = Self.frameAttr(el) {
                    rectNorm = CGRect(
                        x: max(0, min(1, (r.minX - windowFrame.minX) / windowFrame.width)),
                        y: max(0, min(1, (r.minY - windowFrame.minY) / windowFrame.height)),
                        width: max(0, min(1, r.width / windowFrame.width)),
                        height: max(0, min(1, r.height / windowFrame.height))
                    )
                }
                cont.resume(returning: SemanticFocusInput(
                    isEditable: isEditable,
                    inputRectNorm: rectNorm,
                    role: role,
                    isSecure: isSecure
                ))
            }
        }
    }

    /// Magnetic Touch hit-test: snaps slightly off-center thumb taps onto nearby interactive AX controls.
    public func magneticSnapPoint(screenPoint: CGPoint, maxRadiusPt: CGFloat = 14.0) async -> CGPoint {
        await withCheckedContinuation { cont in
            axQueue.async {
                guard Self.isAccessibilityTrusted(prompt: false) else {
                    cont.resume(returning: screenPoint)
                    return
                }
                let sysWide = AXUIElementCreateSystemWide()
                AXUIElementSetMessagingTimeout(sysWide, 0.10)
                var hit: AXUIElement?
                if AXUIElementCopyElementAtPosition(sysWide, Float(screenPoint.x), Float(screenPoint.y), &hit) == .success,
                   let el = hit {
                    let role = Self.stringAttr(el, kAXRoleAttribute) ?? ""
                    let interactiveRoles: Set<String> = [
                        "AXButton", "AXLink", "AXCheckBox", "AXRadioButton",
                        "AXPopUpButton", "AXTab", "AXMenuButton", "AXMenuItem",
                    ]
                    if interactiveRoles.contains(role), let rect = Self.frameAttr(el) {
                        let center = CGPoint(x: rect.midX, y: rect.midY)
                        let dist = hypot(center.x - screenPoint.x, center.y - screenPoint.y)
                        if dist <= maxRadiusPt && rect.width <= 120 && rect.height <= 64 {
                            cont.resume(returning: center)
                            return
                        }
                    }
                }
                cont.resume(returning: screenPoint)
            }
        }
    }

    /// Keep expensive menu reads off the AX queue used by taps and text input.
    public func fetchMenuBarTree(pid: pid_t, windowID: CGWindowID = 0) async -> [SemanticMenuNode] {
        await menuBar.read(pid: pid, windowID: windowID)
    }

    public func invokeMenuItem(nodeID: UInt64, windowID: CGWindowID = 0,
                               authorized: @escaping @Sendable () -> Bool = { true }) async -> CommandDispatch {
        await menuBar.invoke(nodeID: nodeID, windowID: windowID, authorized: authorized)
    }

    public func invalidateMenu() { menuBar.invalidate() }

    public static func isMenuAction(_ nodeID: UInt64) -> Bool { MenuNamespace.bar.contains(nodeID) }

    /// Public AX APIs don't provide a dependable CGWindowID. Resolve each target
    /// independently and decline ambiguous matches, including during restoration.
    public static func matchingIndex(frame: CGRect, title: String, candidates: [(CGRect, String)]) -> Int? {
        let indices = candidates.indices.filter { WindowPlacement.agrees(candidates[$0].0, frame) }
        if indices.count == 1 { return indices[0] }
        let named = indices.filter { !title.isEmpty && candidates[$0].1 == title }
        return named.count == 1 ? named[0] : nil
    }

    static func matchWindow(id: CGWindowID, pid: pid_t, frame: CGRect, in app: AXUIElement) -> AXUIElement? {
        guard let latest = selectedWindow(id, sharedOnly: true), latest.pid == pid,
              latest.frame == frame else { return nil }
        return matchWindow(latest, in: app)
    }

    private static func matchWindow(_ window: SemanticWindowInfo, in app: AXUIElement) -> AXUIElement? {
        guard let windows = MenuAX.value(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        let frames = windows.map { frameAttr($0) ?? .zero }
        let aligned = frames.indices.filter { WindowPlacement.agrees(frames[$0], window.frame) }
        if aligned.count == 1 { return windows[aligned[0]] }
        // windowInfo substitutes the app name when no WindowServer title
        // exists. That placeholder cannot disambiguate overlapping documents.
        guard !aligned.isEmpty, window.title != window.appName else { return nil }
        let candidates = aligned.map { (frames[$0], stringAttr(windows[$0], kAXTitleAttribute) ?? "") }
        guard let i = matchingIndex(frame: window.frame, title: window.title, candidates: candidates) else { return nil }
        return windows[aligned[i]]
    }

    /// Stage Manager can shrink a window to a thumbnail with AXMinimized
    /// still false. Only raise a unique or explicitly focused/main document.
    public static func restorationIndex(count: Int, focused: Int?, main: Int?) -> Int? {
        guard count > 0 else { return nil }
        if count == 1 { return 0 }
        guard let index = focused ?? main, (0..<count).contains(index) else { return nil }
        return index
    }

    /// Only for an explicit app selection. Let the OS launch/reopen an app
    /// without windows once. Never replay an open event for every poll.
    @MainActor
    public func requestApplication(bundleID: String, authorized: @escaping @Sendable () -> Bool) async -> pid_t? {
        guard !bundleID.isEmpty, authorized() else { return nil }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
        let existing = running.first(where: \.isActive) ?? (running.count == 1 ? running.first : nil)
        if let existing {
            let pid = existing.processIdentifier
            guard pid > 0, authorized() else { return nil }
            activateApp(pid: pid, authorized: authorized)
            guard existing.isFinishedLaunching else { return pid }
            if await listWindows().contains(where: { $0.pid == pid && $0.bundleID == bundleID && $0.isFocused }) {
                return pid
            }
            if await restoreMainWindow(pid: pid, authorized: authorized) { return pid }
            guard authorized() else { return nil }
            if await listWindows().contains(where: { $0.pid == pid && $0.bundleID == bundleID }) { return pid }
        }
        guard authorized(), let url = existing?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        else { return nil }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        guard let launched = try? await NSWorkspace.shared.openApplication(at: url, configuration: config),
              authorized(), launched.bundleIdentifier == bundleID, launched.processIdentifier > 0 else { return nil }
        return launched.processIdentifier
    }

    // Activation can be deferred while Stage Manager rearranges windows.
    // The caller still has to verify foreground ownership after this request.
    private static func activationTarget(_ pid: pid_t, authorized: @Sendable () -> Bool) -> AXUIElement? {
        guard authorized(), isAccessibilityTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid, authorized() {
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        return app
    }

    /// Return whether this app already owns a document. AX windows and their
    /// focus references never leave the serial AX queue.
    private func restoreMainWindow(pid: pid_t, authorized: @escaping @Sendable () -> Bool) async -> Bool {
        await withCheckedContinuation { cont in
            axQueue.async {
                guard let app = Self.activationTarget(pid, authorized: authorized),
                      let windows = MenuAX.value(app, kAXWindowsAttribute) as? [AXUIElement],
                      !windows.isEmpty else { cont.resume(returning: false); return }
                defer { cont.resume(returning: true) }
                func index(_ key: String) -> Int? {
                    guard windows.count > 1, authorized(), let ref = MenuAX.element(app, key) else { return nil }
                    return windows.firstIndex { CFEqual($0, ref) }
                }
                guard let i = Self.restorationIndex(count: windows.count, focused: index(kAXFocusedWindowAttribute),
                                                    main: index(kAXMainWindowAttribute)) else { return }
                Self.bringForward(windows[i], authorized: authorized)
            }
        }
    }

    private static func bringForward(_ window: AXUIElement, authorized: @Sendable () -> Bool) {
        if boolAttr(window, kAXMinimizedAttribute) == true, authorized() {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        guard authorized() else { return }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        guard authorized() else { return }
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    /// A stale row may refer to a now-minimized window. Never substitute a
    /// different window or reopen the app if the selected window has closed.
    public func restoreWindow(id: CGWindowID, authorized: @escaping @Sendable () -> Bool) async -> pid_t? {
        guard authorized(), let window = Self.selectedWindow(id) else { return nil }
        await raiseWindow(window, authorized: authorized)
        return authorized() ? window.pid : nil
    }

    /// Never activate an app on retry. If the user changed focus, the
    /// request expired or a different document moved in front, stop here.
    public func retryDocumentRaise(id: CGWindowID, pid: pid_t, frame: CGRect, from sibling: CGWindowID,
                                   authorized: @escaping @Sendable () -> Bool) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            axQueue.async {
                defer { continuation.resume() }
                guard id != sibling, authorized(), Self.frontWindowMatches(pid: pid, id: sibling) else { return }
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.15)
                guard let target = Self.matchWindow(id: id, pid: pid, frame: frame, in: app),
                      authorized(), Self.frontWindowMatches(pid: pid, id: sibling) else { return }
                AXUIElementPerformAction(target, kAXRaiseAction as CFString)
            }
        }
    }

    public func raiseWindow(_ window: SemanticWindowInfo, authorized: @escaping @Sendable () -> Bool = { true }) async {
        guard authorized(), let live = Self.selectedWindow(window.windowID),
              live.pid == window.pid, live.bundleID == window.bundleID else { return }
        await activateApp(pid: window.pid, authorized: authorized)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            axQueue.async {
                defer { continuation.resume() }
                guard let app = Self.activationTarget(window.pid, authorized: authorized),
                      let latest = Self.selectedWindow(window.windowID), latest.pid == window.pid else { return }
                if Self.frontWindowMatches(pid: latest.pid, id: latest.windowID) { return }
                guard authorized() else { return }
                self.ensureElectronAccessibility(for: latest.pid)
                if let target = Self.matchWindow(latest, in: app) {
                    Self.bringForward(target, authorized: authorized)
                } else if min(latest.frame.width, latest.frame.height) < 120,
                          let windows = MenuAX.value(app, kAXWindowsAttribute) as? [AXUIElement], windows.count == 1 {
                    // AX reports normal bounds for a staged thumbnail. The
                    // coordinator still requires the original ID after raising.
                    Self.bringForward(windows[0], authorized: authorized)
                }
            }
        }
    }

    /// Only standard, independently resizable documents qualify. In particular,
    /// never move a fixed panel to the display corner before checking its size.
    private static func canAdjust(_ element: AXUIElement) -> Bool {
        func writable(_ key: String) -> Bool {
            var settable = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(element, key as CFString, &settable) == .success && settable.boolValue
        }
        return stringAttr(element, kAXSubroleAttribute) == kAXStandardWindowSubrole
            && boolAttr(element, kAXModalAttribute) != true && boolAttr(element, "AXFullScreen") != true
            && writable(kAXSizeAttribute) && writable(kAXPositionAttribute)
    }

    private static let placementLog = Logger(subsystem: "Mote", category: "WindowPlacement")

    /// Record only result codes, sample counts and relative errors. No window
    /// names, application identifiers, absolute positions or document data.
    private static func readAfterWrite(_ element: AXUIElement, id: CGWindowID, pid: pid_t,
                                       expected: CGRect, staged: Bool, result: AXError, sizing: Bool) -> CGRect? {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.45
        var check = WindowPlacement.Readback()
        var samples = 0
        while ProcessInfo.processInfo.systemUptime < deadline,
              let actual = frameAttr(element), let live = selectedWindow(id, sharedOnly: true), live.pid == pid {
            samples += 1
            if check.settled(ax: actual, server: live.frame, expected: expected, staged: staged) {
                let dx = Double(actual.minX - expected.minX), dy = Double(actual.minY - expected.minY)
                let dw = Double(actual.width - expected.width), dh = Double(actual.height - expected.height)
                let aligned = WindowPlacement.agrees(actual, live.frame)
                placementLog.debug("sizeWrite=\(sizing) result=\(result.rawValue) samples=\(samples) aligned=\(aligned) dx=\(dx) dy=\(dy) dw=\(dw) dh=\(dh)")
                return actual
            }
            Thread.sleep(forTimeInterval: 0.016)
        }
        placementLog.debug("unstable sizeWrite=\(sizing) result=\(result.rawValue) samples=\(samples)")
        return nil
    }

    private static func applyFrame(_ target: CGRect, to element: AXUIElement, id: CGWindowID, pid: pid_t,
                                   from before: CGRect, portrait: Bool, restoring: Bool, staged: Bool = false,
                                   authorized: () -> Bool) -> CGRect? {
        func canWrite(_ current: CGRect) -> Bool {
            guard let live = selectedWindow(id, sharedOnly: true), live.pid == pid,
                  staged || WindowPlacement.agrees(current, live.frame),
                  frameAttr(element) == current, authorized() else {
                placementLog.debug("placement cancelled or frame changed")
                return false
            }
            return true
        }
        func move(from current: CGRect, to position: CGPoint, final: Bool = false) -> CGRect? {
            var origin = position
            guard current.origin != origin else { return current }
            guard let value = AXValueCreate(.cgPoint, &origin) else { return nil }
            let expected = CGRect(origin: origin, size: current.size)
            // One retry only for a completely ignored final restore move,
            // after fresh verification. Never chase a window moved by hand.
            for attempt in 0...1 {
                // Keep the last verified frame for disconnect undo if the
                // selection was cancelled between resize and final position.
                guard canWrite(current) else { return current }
                let result = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
                guard let actual = readAfterWrite(element, id: id, pid: pid, expected: expected,
                                                  staged: staged, result: result, sizing: false) else { return nil }
                if actual == expected { return actual }
                guard actual == current else { return nil }
                if !restoring || !final || staged || attempt > 0 || result != .success { return current }
            }
            return nil
        }

        // AppKit clamps an expanding window at the right/bottom of the
        // display. Make room first, but only on the axes that need it.
        let start = CGPoint(x: target.width > before.width ? min(before.minX, target.minX) : before.minX,
                            y: target.height > before.height ? min(before.minY, target.minY) : before.minY)
        guard var current = move(from: before, to: start) else { return nil }
        guard current.origin == start else { return current }
        if target.size != before.size {
            var size = target.size
            guard let value = AXValueCreate(.cgSize, &size), current.size == before.size,
                  canWrite(current) else { return current }
            let result = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
            let expected = CGRect(origin: current.origin, size: size)
            guard let actual = readAfterWrite(element, id: id, pid: pid, expected: expected,
                                              staged: staged, result: result, sizing: true),
                  actual.origin == current.origin else { return nil }
            // Some fixed windows claim AXSize is settable but ignore writes.
            if actual == current { return move(from: actual, to: before.origin) }
            guard result == .success || actual == expected else { return nil }
            current = actual
        }
        var origin = target.origin
        if portrait && current.width != target.width {
            origin.x = (target.midX - current.width / 2).rounded()
        }
        return move(from: current, to: origin, final: true)
    }

    /// True means the caller must wait for a fresh, stable WindowServer frame.
    /// Remember a keep-size decision or a failed auto attempt for this session.
    public func adjustWindow(_ window: SemanticWindowInfo, mode: UInt8, displayID: CGDirectDisplayID,
                             visible: CGRect, manualLayout: Bool,
                             authorized: @escaping @Sendable () -> Bool) async -> Bool {
        await withCheckedContinuation { cont in
            axQueue.async {
                var attempted = false
                defer { cont.resume(returning: attempted) }
                guard authorized() else { return }
                let id = window.windowID
                let previous = self.visits[id]
                let visited = previous?.pid == window.pid
                let display = CGDisplayBounds(displayID)
                var undo = visited ? previous?.adjustment : nil
                // A staged CG thumbnail alone does not mean the user moved
                // the document. Only the retained AX object can tell us that.
                if let prior = undo, let actual = Self.frameAttr(prior.element),
                   actual != prior.placement.applied || prior.displayID != displayID || prior.display != display {
                    undo = nil
                }
                self.visits[id] = (window.pid, undo)
                guard let target = WindowPlacement.target(mode: mode, current: window.frame, display: display,
                        visible: visible, visited: visited, manualLayout: manualLayout, original: undo?.placement.original),
                      Self.isAccessibilityTrusted(), authorized() else { return }
                self.ensureElectronAccessibility(for: window.pid)
                let app = AXUIElementCreateApplication(window.pid)
                AXUIElementSetMessagingTimeout(app, 0.15)
                guard let element = undo?.element ?? Self.matchWindow(id: id, pid: window.pid, frame: window.frame, in: app),
                      Self.owner(element, is: window.pid), Self.canAdjust(element),
                      let before = Self.frameAttr(element), WindowPlacement.agrees(before, window.frame),
                      let live = Self.selectedWindow(id, sharedOnly: true), live.pid == window.pid,
                      live.frame == window.frame, Self.frontWindowMatches(pid: window.pid, id: id),
                      authorized() else { return }
                let original = undo?.placement.restoreTarget(currentAXFrame: before)
                if mode == 253 && original == nil { return }
                attempted = true
                guard let actual = Self.applyFrame(target, to: element, id: id, pid: window.pid, from: before,
                                                    portrait: mode == 252, restoring: mode == 253,
                                                    authorized: authorized), actual != before else { return }
                let placement = WindowPlacement(original: original ?? before, applied: actual)
                let adjustment = Adjustment(element: element, placement: placement, displayID: displayID, display: display)
                self.visits[id] = (window.pid, actual == placement.original ? nil : adjustment)
            }
        }
    }

    /// Do not unhide or raise a minimized/staged window. Its CG thumbnail may
    /// bear no resemblance to its unscaled AX frame. A retained, live AX object
    /// that still has our last applied geometry is the only safe undo target.
    public func restoreAdjustedWindows() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            axQueue.async {
                defer { self.visits.removeAll(); cont.resume() }
                for (id, visit) in self.visits {
                    guard let undo = visit.adjustment, CGDisplayIsActive(undo.displayID) != 0,
                          CGDisplayBounds(undo.displayID) == undo.display,
                          let live = Self.selectedWindow(id, sharedOnly: true), live.pid == visit.pid,
                          Self.owner(undo.element, is: visit.pid), Self.canAdjust(undo.element),
                          let current = Self.frameAttr(undo.element),
                          let original = undo.placement.restoreTarget(currentAXFrame: current) else { continue }
                    let staged = min(live.frame.width, live.frame.height) < 120
                        || Self.boolAttr(undo.element, kAXMinimizedAttribute) == true
                    _ = Self.applyFrame(original, to: undo.element, id: id, pid: visit.pid, from: current,
                                        portrait: false, restoring: true, staged: staged,
                                        authorized: { true })
                }
            }
        }
    }

    /// Presses the target window's native close button via Accessibility API.
    @discardableResult
    public func closeWindow(window: SemanticWindowInfo) async -> Bool {
        await withCheckedContinuation { cont in
            axQueue.async {
                guard Self.isAccessibilityTrusted(prompt: false) else {
                    cont.resume(returning: false)
                    return
                }
                let appEl = AXUIElementCreateApplication(window.pid)
                AXUIElementSetMessagingTimeout(appEl, 0.15)
                guard let winEl = Self.matchWindow(window, in: appEl) else {
                    cont.resume(returning: false)
                    return
                }
                var closeBtnObj: CFTypeRef?
                guard AXUIElementCopyAttributeValue(winEl, kAXCloseButtonAttribute as CFString, &closeBtnObj) == .success,
                      let btn = closeBtnObj else {
                    cont.resume(returning: false)
                    return
                }
                let res = AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
                cont.resume(returning: res == .success)
            }
        }
    }

    @MainActor
    public func activateApp(pid: pid_t, authorized: @Sendable () -> Bool = { true }) {
        guard authorized(), let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
        if app.isHidden { app.unhide() }
        if !app.isActive, authorized() { app.activate(options: []) }
    }

    public func listRunningAndInstalledApps(limit: Int = .max) async -> [InstalledAppInfo] {
        guard limit > 0 else { return [] }
        return await withCheckedContinuation { cont in
            catalogQueue.async {
                let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
                let runningBundles = Set(running.compactMap(\.bundleIdentifier))
                var seen = Set<String>()
                var out: [InstalledAppInfo] = []
                defer { cont.resume(returning: out) }

                for app in running {
                    guard let bid = app.bundleIdentifier, !seen.contains(bid) else { continue }
                    seen.insert(bid)
                    out.append(InstalledAppInfo(
                        appName: app.localizedName ?? bid,
                        bundleID: bid,
                        appPath: app.bundleURL?.path ?? "",
                        isRunning: true
                    ))
                    if out.count == limit { return }
                }

                let appDirs = ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"]
                let fm = FileManager.default
                for dir in appDirs {
                    guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                    for item in items where item.hasSuffix(".app") {
                        let fullPath = (dir as NSString).appendingPathComponent(item)
                        let bundle = Bundle(path: fullPath)
                        let bid = bundle?.bundleIdentifier ?? fullPath
                        guard !seen.contains(bid) else { continue }
                        seen.insert(bid)
                        let name = (item as NSString).deletingPathExtension
                        out.append(InstalledAppInfo(
                            appName: name,
                            bundleID: bid,
                            appPath: fullPath,
                            isRunning: runningBundles.contains(bid)
                        ))
                        if out.count == limit { return }
                    }
                }
            }
        }
    }

    // MARK: - Low-level AX Helpers

    private static func focusedWindow(of appEl: AXUIElement) -> AXUIElement? {
        var obj: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &obj) == .success, let obj {
            return (obj as! AXUIElement)
        }
        return nil
    }

    private static func collectSplitPanes(element: AXUIElement, depth: Int, maxDepth: Int, out: inout [CGRect]) {
        guard depth <= maxDepth, out.count < 4 else { return }
        let role = stringAttr(element, kAXRoleAttribute) ?? ""
        if role == "AXSplitGroup" {
            for child in childrenAttr(element) {
                if let rect = frameAttr(child), rect.width >= 140, rect.height >= 200 {
                    out.append(rect)
                }
            }
            if !out.isEmpty { return }
        }
        for child in childrenAttr(element).prefix(12) {
            collectSplitPanes(element: child, depth: depth + 1, maxDepth: maxDepth, out: &out)
        }
    }

    private static func childrenAttr(_ el: AXUIElement) -> [AXUIElement] {
        var obj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &obj) == .success,
              let arr = obj as? [AXUIElement] else {
            return []
        }
        return arr
    }

    private static func stringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var obj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &obj) == .success else { return nil }
        return obj as? String
    }

    private static func boolAttr(_ el: AXUIElement, _ attr: String) -> Bool? {
        var obj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &obj) == .success else { return nil }
        return (obj as? NSNumber)?.boolValue
    }

    private static func frameAttr(_ el: AXUIElement) -> CGRect? {
        var posObj: CFTypeRef?
        var sizeObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posObj) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeObj) == .success,
              let posVal = posObj, let sizeVal = sizeObj else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }
}
