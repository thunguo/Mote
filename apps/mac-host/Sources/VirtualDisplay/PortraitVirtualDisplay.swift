import AppKit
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

/// Privacy Curtain: blanks physical displays with opaque black shield windows during remote control.
@MainActor
public final class PrivacyCurtainController {
    private var shieldWindows: [NSWindow] = []
    public var shieldIDs: Set<CGWindowID> {
        Set(shieldWindows.compactMap { CGWindowID(exactly: $0.windowNumber) })
    }
    public private(set) var isEnabled = false

    public init() {}

    public func setEnabled(_ enabled: Bool, excludingDisplayID: CGDirectDisplayID? = nil) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if enabled {
            for screen in NSScreen.screens {
                if let screenNum = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                   let excluded = excludingDisplayID,
                   CGDirectDisplayID(screenNum.uint32Value) == excluded {
                    continue
                }
                let win = NSWindow(
                    contentRect: screen.frame,
                    styleMask: .borderless,
                    backing: .buffered,
                    defer: false
                )
                win.backgroundColor = .black
                win.level = .screenSaver
                win.ignoresMouseEvents = true
                win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
                win.orderFrontRegardless()
                shieldWindows.append(win)
            }
        } else {
            for win in shieldWindows {
                win.orderOut(nil)
            }
            shieldWindows.removeAll()
        }
    }
}
