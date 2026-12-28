import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

public struct VirtualDisplaySpec: Sendable, Equatable {
    public let logicalWidth: UInt32
    public let logicalHeight: UInt32
    public let hiDPI: Bool
    public let refreshRate: Double

    public init(logicalWidth: UInt32, logicalHeight: UInt32, hiDPI: Bool = true, refreshRate: Double = 60.0) {
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.hiDPI = hiDPI
        self.refreshRate = refreshRate
    }

    public var pixelWidth: UInt32 { hiDPI ? logicalWidth * 2 : logicalWidth }
    public var pixelHeight: UInt32 { hiDPI ? logicalHeight * 2 : logicalHeight }
}

/// Defensive runtime wrapper around macOS private `CGVirtualDisplay` CoreGraphics classes.
///
/// v0.3 improvements:
/// - Registers 3 exact phone-aspect Retina 2x HiDPI portrait tiers (Phone Native / Balanced / Wide Fit)
///   matching the connected phone's exact aspect ratio (e.g. 9:19.5 on iPhone 17 Pro).
/// - Explicitly calls `CGDisplaySetDisplayMode` to activate the true `2.0x` Retina HiDPI `CGDisplayMode`
///   (fixing macOS's default fallback to 1x backing resolution).
/// - Supports instant live mode switching when a wide Mac app requires more logical width while
///   preserving strict portrait proportions (zero horizontal panning, zero squishing).
public final class PortraitVirtualDisplayManager: @unchecked Sendable {
    private var virtualDisplayObject: AnyObject?
    public private(set) var displayID: CGDirectDisplayID?
    public private(set) var currentLogicalSize: CGSize = .zero
    public private(set) var tierSizes: [(width: UInt32, height: UInt32)] = []

    public init() {}

    public static var isSupportedOnCurrentOS: Bool {
        NSClassFromString("CGVirtualDisplay") != nil
            && NSClassFromString("CGVirtualDisplayDescriptor") != nil
            && NSClassFromString("CGVirtualDisplaySettings") != nil
            && NSClassFromString("CGVirtualDisplayMode") != nil
    }

    @discardableResult
    public func create(spec: VirtualDisplaySpec, name: String = "Mote Portrait") -> CGDirectDisplayID? {
        destroy()
        guard Self.isSupportedOnCurrentOS else { return nil }

        guard
            let descClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
            let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
            let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
            let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type
        else {
            return nil
        }

        // Build 3 portrait tiers sharing the phone's exact aspect ratio.
        let aspect = Double(max(480, spec.logicalHeight)) / Double(max(320, spec.logicalWidth))
        let baseW = (max(360, spec.logicalWidth) + 1) & ~1
        let baseH = (UInt32((Double(baseW) * aspect).rounded()) + 1) & ~1

        let midW: UInt32 = 520
        let midH: UInt32 = (UInt32((Double(midW) * aspect).rounded()) + 1) & ~1

        let wideW: UInt32 = 680
        let wideH: UInt32 = (UInt32((Double(wideW) * aspect).rounded()) + 1) & ~1

        let tiers: [(width: UInt32, height: UInt32)] = [
            (baseW, baseH),
            (midW, midH),
            (wideW, wideH),
        ]

        let maxPxW = wideW * 2
        let maxPxH = wideH * 2

        let descriptor = descClass.init()
        descriptor.setValue(name, forKey: "name")
        descriptor.setValue(NSNumber(value: maxPxW), forKey: "maxPixelsWide")
        descriptor.setValue(NSNumber(value: maxPxH), forKey: "maxPixelsHigh")
        descriptor.setValue(NSValue(size: NSSize(width: 71.0, height: 154.0)), forKey: "sizeInMillimeters")
        descriptor.setValue(NSNumber(value: UInt32(0x4D4F)), forKey: "vendorID")
        descriptor.setValue(NSNumber(value: UInt32(0x5445)), forKey: "productID")
        let uniqueSerial = UInt32.random(in: 10_000...9_999_999)
        descriptor.setValue(NSNumber(value: uniqueSerial), forKey: "serialNum")
        descriptor.setValue(NSValue(point: NSPoint(x: 0.64, y: 0.33)), forKey: "redPrimary")
        descriptor.setValue(NSValue(point: NSPoint(x: 0.30, y: 0.60)), forKey: "greenPrimary")
        descriptor.setValue(NSValue(point: NSPoint(x: 0.15, y: 0.06)), forKey: "bluePrimary")
        descriptor.setValue(NSValue(point: NSPoint(x: 0.3127, y: 0.3290)), forKey: "whitePoint")

        let modeSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard modeClass.instancesRespond(to: modeSel) else { return nil }
        typealias ModeInitIMP = @convention(c) (AnyObject, Selector, UInt, UInt, Double) -> AnyObject?
        let modeImp = unsafeBitCast(
            class_getMethodImplementation(modeClass, modeSel),
            to: ModeInitIMP.self
        )

        var cgModes: [AnyObject] = []
        for t in tiers {
            let alloc = modeClass.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
            if let m = modeImp(alloc, modeSel, UInt(t.width), UInt(t.height), spec.refreshRate) {
                cgModes.append(m)
            }
        }
        guard !cgModes.isEmpty else { return nil }

        let settings = settingsClass.init()
        settings.setValue(NSNumber(value: spec.hiDPI ? 1 : 0), forKey: "hiDPI")
        settings.setValue(cgModes, forKey: "modes")

        let initSel = NSSelectorFromString("initWithDescriptor:")
        let applySel = NSSelectorFromString("applySettings:")
        guard displayClass.instancesRespond(to: initSel), displayClass.instancesRespond(to: applySel) else {
            return nil
        }

        typealias DisplayInitIMP = @convention(c) (AnyObject, Selector, AnyObject) -> AnyObject?
        typealias ApplySettingsIMP = @convention(c) (AnyObject, Selector, AnyObject) -> Bool

        let displayAlloc = displayClass.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
        let displayInitImp = unsafeBitCast(
            class_getMethodImplementation(displayClass, initSel),
            to: DisplayInitIMP.self
        )
        guard let displayObj = displayInitImp(displayAlloc, initSel, descriptor) else {
            return nil
        }

        let applyImp = unsafeBitCast(
            class_getMethodImplementation(displayClass, applySel),
            to: ApplySettingsIMP.self
        )
        guard applyImp(displayObj, applySel, settings) else {
            return nil
        }

        guard let idNumber = (displayObj as? NSObject)?.value(forKey: "displayID") as? NSNumber else {
            return nil
        }
        let resolvedID = CGDirectDisplayID(idNumber.uint32Value)
        self.virtualDisplayObject = displayObj
        self.displayID = resolvedID
        self.tierSizes = tiers

        // Give WindowServer a brief beat to enumerate the new display's Retina 2x modes, then select HiDPI!
        Thread.sleep(forTimeInterval: 0.15)
        _ = switchToHiDPIMode(logicalWidth: baseW, logicalHeight: baseH)
        return resolvedID
    }

    /// Switches the virtual display to the exact 2x Retina HiDPI mode matching `logicalWidth x logicalHeight`.
    @discardableResult
    public func switchToHiDPIMode(logicalWidth: UInt32, logicalHeight: UInt32) -> Bool {
        guard let did = displayID else { return false }
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(did, opts) as? [CGDisplayMode] else {
            return false
        }

        // Prefer exact 2x Retina HiDPI match (`pixelWidth == logicalWidth * 2`).
        let best = modes.first(where: {
            $0.width == Int(logicalWidth) && $0.height == Int(logicalHeight) && $0.pixelWidth == Int(logicalWidth) * 2
        }) ?? modes.first(where: {
            $0.width == Int(logicalWidth) && $0.pixelWidth > $0.width
        }) ?? modes.first(where: {
            $0.width == Int(logicalWidth) && $0.height == Int(logicalHeight)
        })

        guard let chosen = best else { return false }
        let err = CGDisplaySetDisplayMode(did, chosen, nil)
        if err == .success {
            self.currentLogicalSize = CGSize(width: chosen.width, height: chosen.height)
            return true
        }
        return false
    }

    /// Picks the tightest portrait Retina tier that fits `requiredWidth` cleanly without horizontal clipping.
    @discardableResult
    public func switchToTierIndex(_ index: Int) -> CGSize {
        guard !tierSizes.isEmpty else { return currentLogicalSize }
        let clamped = min(max(0, index), tierSizes.count - 1)
        let target = tierSizes[clamped]
        _ = switchToHiDPIMode(logicalWidth: target.width, logicalHeight: target.height)
        return CGDisplayBounds(displayID ?? CGMainDisplayID()).size
    }

    public func destroy() {
        virtualDisplayObject = nil
        displayID = nil
        currentLogicalSize = .zero
        tierSizes = []
    }
}

/// A request is not confirmation. Require a distinct, on-screen, opaque window
/// covering every display, including any display added while the curtain is up.
struct CurtainCoverage {
    struct Shield {
        let id: CGWindowID
        let frame: CGRect
        let visible: Bool
    }

    static func verified(_ screens: [CGDirectDisplayID: CGRect],
                         shields: [CGDirectDisplayID: Shield]) -> Set<CGWindowID>? {
        guard !screens.isEmpty, screens.count == shields.count else { return nil }
        var ids = Set<CGWindowID>()
        for (display, frame) in screens {
            guard display != 0, !frame.isEmpty, !frame.isInfinite,
                  let shield = shields[display], shield.visible, shield.frame == frame,
                  shield.id > 0, ids.insert(shield.id).inserted else { return nil }
        }
        return ids
    }
}

@MainActor
public final class PrivacyCurtainController {
    public enum Result: String, Sendable {
        case on = "curtain_on", off = "curtain_off"
        case failed = "curtain_failed", emergency = "curtain_emergency"
    }

    public static let shared = PrivacyCurtainController()
    private var owner: UUID?
    private var report: ((Result, Set<CGWindowID>) -> Void)?
    private var windows: [CGDirectDisplayID: NSWindow] = [:]
    private var screenObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var retry: Task<Void, Never>?
    private var shortcut: EventHotKeyRef?
    private var handler: EventHandlerRef?

    private init() {}

    public func setEnabled(_ enabled: Bool, owner: UUID,
                           report: @escaping (Result, Set<CGWindowID>) -> Void) {
        guard self.owner == nil || self.owner == owner else {
            report(.failed, [])
            return
        }
        self.owner = owner
        self.report = report
        guard enabled else { finish(.off); return }
        if screenObserver == nil {
            // No blanket keyboard monitor or new Accessibility prompt. If this
            // shortcut is in use the Mac must remain accessible.
            guard installShortcut() else { finish(.failed); return }
            let changed: @Sendable (Notification) -> Void = { [weak self] _ in
                Task { @MainActor in self?.reconcile() }
            }
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main, using: changed)
            spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil, queue: .main, using: changed)
        }
        reconcile()
    }

    /// A late teardown from a previous host must never remove another host's shields.
    public func release(owner: UUID) {
        if self.owner == owner { finish(.off, notify: false) }
    }

    private func finish(_ result: Result, notify: Bool = true) {
        let callback = report
        report = nil
        owner = nil
        retry?.cancel()
        retry = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        screenObserver = nil
        spaceObserver = nil
        for win in windows.values { win.orderOut(nil) }
        windows.removeAll()
        if let shortcut { UnregisterEventHotKey(shortcut) }
        if let handler { RemoveEventHandler(handler) }
        shortcut = nil
        handler = nil
        if notify { callback?(result, []) }
    }

    private func reconcile(canRetry: Bool = true) {
        guard owner != nil else { return }
        retry?.cancel()
        var screens: [CGDirectDisplayID: CGRect] = [:]
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  screens.updateValue(screen.frame, forKey: id.uint32Value) == nil else {
                finish(.failed)
                return
            }
        }
        for (display, frame) in screens {
            let win = windows[display] ?? Self.makeShield(frame: frame)
            windows[display] = win
            win.setFrame(frame, display: true)
            win.orderFrontRegardless()
        }
        for display in windows.keys.filter({ screens[$0] == nil }) {
            windows.removeValue(forKey: display)?.orderOut(nil)
        }
        let shields = windows.mapValues { win in
            let id = CGWindowID(exactly: win.windowNumber) ?? 0
            // Query just our own shield's WindowServer metadata. No pixels,
            // window names or other applications' windows are enumerated.
            let metadata = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
            let onScreen = metadata?.first?[kCGWindowIsOnscreen as String] as? Bool == true
            return CurtainCoverage.Shield(id: id, frame: win.frame,
                visible: onScreen && win.isVisible && win.isOpaque && win.alphaValue == 1 && win.level == .screenSaver)
        }
        if let ids = CurtainCoverage.verified(screens, shields: shields) {
            report?(.on, ids)
        } else if canRetry {
            // AppKit and WindowServer can briefly disagree during a display change.
            retry = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                self?.reconcile(canRetry: false)
            }
        } else {
            finish(.failed)
        }
    }

    private static func makeShield(frame: CGRect) -> NSWindow {
        let win = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        win.backgroundColor = .black
        win.isOpaque = true
        win.canHide = false
        win.level = .screenSaver
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        if let view = win.contentView {
            let hint = NSTextField(labelWithString: "Mote   ·   ⌃⌥⌘ Esc")
            hint.textColor = NSColor(white: 0.55, alpha: 1)
            hint.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(hint)
            NSLayoutConstraint.activate([
                hint.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                hint.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -32)
            ])
        }
        return win
    }

    private func installShortcut() -> Bool {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let target = GetApplicationEventTarget()
        guard InstallEventHandler(target, { _, event, _ in
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                                    nil, &id) == noErr, id.signature == 0x4D6F7465, id.id == 1 else {
                return OSStatus(eventNotHandledErr)
            }
            // The application event target runs on AppKit's main event loop.
            MainActor.assumeIsolated { PrivacyCurtainController.shared.finish(.emergency) }
            return noErr
        }, 1, &type, nil, &handler) == noErr else { return false }
        let id = EventHotKeyID(signature: 0x4D6F7465, id: 1)
        return RegisterEventHotKey(UInt32(kVK_Escape), UInt32(controlKey | optionKey | cmdKey),
                                   id, target, 0, &shortcut) == noErr
    }
}
