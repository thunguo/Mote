import AppKit
import ApplicationServices
import Foundation

public enum DecomposedRegionRole: String, Sendable {
    case topBar = "top_bar"
    case navRail = "nav_rail"
    case railDrawer = "rail_drawer"
    case sidebar = "sidebar"
    case main = "main"
    case inspector = "inspector"
    case subTop = "sub_top"
    case subBottom = "sub_bottom"
    case inputArea = "input_area"
}

public struct DecomposedRegion: Sendable {
    public let role: DecomposedRegionRole
    public let label: String
    public let rect: CGRect          // Global screen coordinates (points)
    public let normRect: CGRect      // Normalized 0..1 within the window frame
    public let axRole: String
    public let axSubrole: String
    public let parentIndex: Int      // -1 = top-level column; >= 0 = nested 2D sub-pane of columns[parentIndex]

    public init(
        role: DecomposedRegionRole,
        label: String,
        rect: CGRect,
        normRect: CGRect,
        axRole: String,
        axSubrole: String,
        parentIndex: Int = -1
    ) {
        self.role = role
        self.label = label
        self.rect = rect
        self.normRect = normRect
        self.axRole = axRole
        self.axSubrole = axSubrole
        self.parentIndex = parentIndex
    }
}

public struct DecomposedRailAction: Sendable {
    public let actionID: UInt64
    public let title: String
    public let iconHint: String
    public let isSelected: Bool
    public let group: String // "rail" or "tab"
    public let centerPoint: CGPoint
}

public struct DecomposedTab: Sendable {
    public let title: String
    public let isSelected: Bool
    public let rect: CGRect
}

public struct DecomposedWindowReport: Sendable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let appName: String
    public let bundleID: String
    public let title: String
    public let windowFrame: CGRect
    public let axTrusted: Bool
    public let axTreeNodeCount: Int
    public let electronActivated: Bool
    public let topBarHeight: CGFloat
    public let regions: [DecomposedRegion]
    public let railActions: [DecomposedRailAction]
    public let tabs: [DecomposedTab]
    public let menuBarTitles: [String]
    public let strategyUsed: String
    public let rejectedNoiseCount: Int
    public let elapsedMs: Double
    public fileprivate(set) var completedVision = false
}

/// Screen-space geometry collected during the existing AX traversal. This
/// contains no titles, text or additional AX references.
struct HorizontalPaneHints {
    private var dividers: [CGRect] = []
    private var scrollAreas: [CGRect] = []
    private var inputs: [CGRect] = []

    mutating func observe(role: String, rect: CGRect) {
        guard rect.width >= 100, rect.height >= 0, rect.minY.isFinite, rect.maxY.isFinite,
              rect.minX.isFinite, rect.maxX.isFinite else { return }
        switch role {
        case "AXSplitter" where rect.width >= 220 && rect.height <= 18:
            dividers.append(rect)
        case "AXScrollArea", "AXOutline", "AXTable", "AXList":
            if rect.width >= 220 && rect.height >= 110 && scrollAreas.count < 24 {
                scrollAreas.append(rect)
            }
        case "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField":
            if rect.height >= 18 { inputs.append(rect) }
        default: break
        }
    }

    private func aligned(_ a: CGRect, _ b: CGRect) -> Bool {
        let overlap = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        return overlap >= max(a.width, b.width) * 0.80
    }

    /// Two unrelated lists on a page should not create a split. Require a
    /// pair with nearly identical X extents occupying most of one column.
    func boundaries(in window: CGRect) -> [CGRect] {
        var result = dividers
        for lower in scrollAreas where lower.maxY >= window.maxY - 86 {
            guard let upper = scrollAreas.first(where: { other in
                let gap = lower.minY - other.maxY
                return other.minY <= window.minY + 140 && other.height >= 155 && gap >= 0 && gap <= 48
                    && abs(other.minX - lower.minX) <= 18 && abs(other.maxX - lower.maxX) <= 18
            }) else { continue }
            result.append(CGRect(x: lower.minX, y: upper.maxY, width: lower.width, height: 0))
        }
        return result
    }

    func isComposer(in parent: CGRect, cut: CGFloat, motionOnly: Bool = false) -> Bool {
        inputs.contains { input in
            guard min(parent.maxX, input.maxX) - max(parent.minX, input.minX) >= parent.width * 0.48 else { return false }
            if input.minY + 2 < cut && cut < input.maxY - 2 { return true }
            // Don't detach a low, wide editor and its send controls.
            return input.minY >= cut - 2 && input.minY <= cut + 58
                && parent.maxY - input.maxY <= 68 && (motionOnly || parent.maxY - cut <= 230)
        }
    }

    func boundary(in parent: CGRect, candidates: [CGRect]) -> CGFloat? {
        let eligible = candidates.filter { aligned(parent, $0) && $0.midY >= parent.minY + 180 && $0.midY <= parent.maxY - 120 }
        guard let first = eligible.first, eligible.allSatisfy({ abs($0.midY - first.midY) <= 24 }) else { return nil }
        return first.midY
    }
}

/// Window Decomposer v2 — Multi-Signal Universal macOS Layout Engine:
/// 1. Native `AXSplitGroup` / `AXSplitter` + `AXUIElementsForSearchPredicate` bulk search
/// 2. Deep Electron/WebKit Sparse-Grid Bottom-Up `AXScrollArea` Container Discovery
/// 3. 2D Recursive Visual Split Engine (VIPS + XY-Cut) + Apple Vision Text-Line Cut Guard
/// 4. Strict Strip Governance:
///    - Noise strips `< 44pt` are ALWAYS absorbed cleanly (never emitted!)
///    - Narrow Icon Rails `44pt..110pt` -> Option B (Native AX Button Rebuild) with Option A fallback
///      (merge with adjacent Sidebar, or compact `rail_drawer` button if standalone!)
///    - Nested 2D horizontal splits inside major columns -> Option B (`sub_top` / `sub_bottom` sub-switch!)
public final class WindowDecomposer: @unchecked Sendable {
    private let lock = NSLock()
    private var activatedElectronPids: Set<pid_t> = []
    private var railActionCache: [UInt64: (element: AXUIElement?, point: CGPoint)] = [:]
    private var nextRailActionID: UInt64 = 200_000

    public init() {}

    /// Only an unsupported action permits coordinate fallback. A timeout
    /// may mean the app already performed the command.
    public func invokeRailAction(actionID: UInt64) -> (status: AXError, fallbackPoint: CGPoint?) {
        guard let entry = lock.withLock({ railActionCache[actionID] }) else { return (.invalidUIElement, nil) }
        guard let el = entry.element else { return (.actionUnsupported, entry.point) }
        let status = AXUIElementPerformAction(el, kAXPressAction as CFString)
        guard status == .actionUnsupported else { return (status, nil) }
        guard Self.frameAttr(el)?.contains(entry.point) == true else { return (.invalidUIElement, nil) }
        return (status, entry.point)
    }

    /// Ultra-fast live layout re-check (~10-20ms) used after taps/shortcuts to adapt dynamically
    /// when conversations switch, sidebars toggle, or bottom terminals open/close!
    public func recheckColumnsFast(
        windowID: CGWindowID,
        pid: pid_t,
        appName: String,
        bundleID: String,
        title: String,
        windowFrame: CGRect,
        previousStrategy: String,
        topBarHeight: CGFloat,
        scrollCuts: [CGFloat] = [],
        scrollUpperPane: CGRect? = nil,
        onVisualSample: (@Sendable (Int) -> Void)? = nil
    ) async -> (regions: [DecomposedRegion], railActions: [DecomposedRailAction], usedScrollCuts: Bool) {
        let report = await decomposeWindowHybrid(
            windowID: windowID,
            pid: pid,
            appName: appName,
            bundleID: bundleID,
            title: title,
            windowFrame: windowFrame,
            scrollCuts: scrollCuts,
            scrollUpperPane: scrollUpperPane, onVisualSample: onVisualSample
        )
        let panes = report.regions.filter { $0.role != .inputArea && $0.role != .topBar }
        if !panes.isEmpty {
            return (panes, report.railActions, report.strategyUsed.hasPrefix("visual-scroll"))
        }
        let contentTop = windowFrame.minY + topBarHeight
        let contentH = max(100, windowFrame.height - topBarHeight)
        let fallback = DecomposedRegion(
            role: .main,
            label: "Main",
            rect: CGRect(x: windowFrame.minX, y: contentTop, width: windowFrame.width, height: contentH),
            normRect: CGRect(
                x: 0,
                y: topBarHeight / max(1, windowFrame.height),
                width: 1,
                height: contentH / max(1, windowFrame.height)
            ),
            axRole: "Window",
            axSubrole: ""
        )
        return ([fallback], report.railActions, false)
    }

    /// Full Window Decomposer v2 Hybrid Pipeline for a single live window.
    public func decomposeWindowHybrid(
        windowID: CGWindowID,
        pid: pid_t,
        appName: String,
        bundleID: String,
        title: String,
        windowFrame: CGRect,
        scrollCuts: [CGFloat] = [],
        scrollUpperPane: CGRect? = nil,
        deferSingleWindowVision: Bool = false,
        onVisualSample: (@Sendable (Int) -> Void)? = nil
    ) async -> DecomposedWindowReport {
        let t0 = CFAbsoluteTimeGetCurrent()
        let axTrusted = AXIsProcessTrusted()

        // Stage 1: Structural AX extraction (AXSplitGroup / AXSplitter / SearchPredicate / Bottom-Up ScrollAreas)
        var horizontalHints = HorizontalPaneHints()
        let base = decomposeWindowAX(
            windowID: windowID,
            pid: pid,
            appName: appName,
            bundleID: bundleID,
            title: title,
            windowFrame: windowFrame,
            axTrusted: axTrusted,
            horizontalHints: &horizontalHints
        )

        guard !Task.isCancelled else { return base }
        let axCuts = horizontalHints.boundaries(in: windowFrame)
        let baseCols = base.regions.filter { $0.role != .inputArea && $0.role != .topBar }
        // The first frame of a recently confirmed single-pane document can
        // use its fresh AX geometry. The host follows with a full recheck.
        if deferSingleWindowVision, baseCols.count <= 1, axCuts.isEmpty, base.railActions.isEmpty,
           baseCols.first?.role == .main || baseCols.isEmpty { return base }
        let needVisualCols = baseCols.count < 2

        // Stage 2: Run 2D Visual Split Engine + Vision Text-Line Cut Guard
        // (Needed either to discover columns for Electron/CEF apps OR to discover 2D horizontal sub-splits!)
        let vis = await VisualColumnDetector.detectLayout2D(
            windowID: windowID,
            windowFrame: windowFrame,
            topBarHeight: base.topBarHeight,
            enableTextGuard: true,
            scrollCuts: needVisualCols ? scrollCuts : [],
            hasStructuralSplits: !axCuts.isEmpty || scrollUpperPane != nil,
            onVisualSample: onVisualSample
        )

        guard !Task.isCancelled else { return base }
        var strategy = base.strategyUsed
        var rawColumns: [DecomposedRegion] = baseCols
        var rejectedNoise = vis?.rejectedSeamsCount ?? 0

        if needVisualCols, let vis, vis.columns.count >= 2 {
            strategy = vis.seams.first?.kind == "scroll" ? "visual-scroll" : "visual-2d-guarded"
            rawColumns = Self.buildVisualRegions(
                columns: vis.columns,
                windowFrame: windowFrame,
                topBarHeight: base.topBarHeight,
                textBoxes: vis.textBoxes
            )
        } else if rawColumns.isEmpty {
            let contentTop = windowFrame.minY + base.topBarHeight
            let contentH = max(100, windowFrame.height - base.topBarHeight)
            rawColumns = [
                DecomposedRegion(
                    role: .main,
                    label: "Main",
                    rect: CGRect(x: windowFrame.minX, y: contentTop, width: windowFrame.width, height: contentH),
                    normRect: CGRect(
                        x: 0,
                        y: base.topBarHeight / max(1, windowFrame.height),
                        width: 1,
                        height: contentH / max(1, windowFrame.height)
                    ),
                    axRole: "Window",
                    axSubrole: ""
                )
            ]
        }

        // Stage 3: Strict Strip Governance (Noise < 44pt absorbed; Narrow Rails 44..110pt -> Option B -> Option A fallback)
        var railActions = base.railActions
        let (governedColumns, extractedRailActions, extraRejected) = governStripsAndRails(
            columns: rawColumns,
            pid: pid,
            windowID: windowID,
            windowFrame: windowFrame,
            axTrusted: axTrusted && base.axTreeNodeCount > 0
        )
        railActions.append(contentsOf: extractedRailActions)
        rejectedNoise += extraRejected

        // Stage 4: Attach 2D Nested Horizontal Sub-Panes (Option B — e.g. Editor + Bottom Terminal inside Main!)
        var finalRegions = governedColumns
        if let vis, vis.textGuardSucceeded, !vis.horizontalSplits.isEmpty || !axCuts.isEmpty || scrollUpperPane != nil {
            let subPanes = Self.attachHorizontalSubPanes(
                to: governedColumns,
                visualSplits: vis.horizontalSplits,
                visualCols: vis.columns,
                hints: horizontalHints,
                axCuts: axCuts,
                windowFrame: windowFrame,
                textBoxes: vis.textBoxes,
                scrollUpperPane: scrollUpperPane
            )
            if !subPanes.isEmpty {
                strategy += "+2d-sub"
                finalRegions.append(contentsOf: subPanes)
            }
        }

        // Preserve any AX-detected input area
        finalRegions.append(contentsOf: base.regions.filter { $0.role == .inputArea })

        return DecomposedWindowReport(
            windowID: base.windowID,
            pid: base.pid,
            appName: base.appName,
            bundleID: base.bundleID,
            title: base.title,
            windowFrame: base.windowFrame,
            axTrusted: axTrusted,
            axTreeNodeCount: base.axTreeNodeCount,
            electronActivated: base.electronActivated,
            topBarHeight: base.topBarHeight,
            regions: finalRegions,
            railActions: railActions,
            tabs: base.tabs,
            menuBarTitles: base.menuBarTitles,
            strategyUsed: strategy,
            rejectedNoiseCount: rejectedNoise,
            elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
            completedVision: vis != nil
        )
    }

    /// Probes every real open desktop app window on the Mac (used by `--probe` CLI verification).
    public func probeAllOpenWindowsHybrid() async -> [DecomposedWindowReport] {
        let rawList = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        struct Candidate {
            let winID: CGWindowID
            let pid: pid_t
            let appName: String
            let bundleID: String
            let title: String
            let frame: CGRect
        }
        var bestByPid: [pid_t: Candidate] = [:]

        for entry in rawList {
            guard
                let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                let winID = entry[kCGWindowNumber as String] as? CGWindowID,
                let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                pid != ProcessInfo.processInfo.processIdentifier,
                let boundsDict = entry[kCGWindowBounds as String] as? [String: CGFloat],
                let x = boundsDict["X"], let y = boundsDict["Y"],
                let w = boundsDict["Width"], let h = boundsDict["Height"],
                w >= 260, h >= 220
            else { continue }

            let app = NSRunningApplication(processIdentifier: pid)
            guard app?.activationPolicy == .regular else { continue }

            let appName = (entry[kCGWindowOwnerName as String] as? String) ?? app?.localizedName ?? "App"
            let bundleID = app?.bundleIdentifier ?? ""
            let title = (entry[kCGWindowName as String] as? String) ?? ""
            let frame = CGRect(x: x, y: y, width: w, height: h)
            let score = w * h + (title.isEmpty ? 0 : 100_000)

            if let prev = bestByPid[pid] {
                let prevScore = prev.frame.width * prev.frame.height + (prev.title.isEmpty ? 0 : 100_000)
                if score <= prevScore { continue }
            }
            bestByPid[pid] = Candidate(winID: winID, pid: pid, appName: appName, bundleID: bundleID, title: title.isEmpty ? appName : title, frame: frame)
        }

        var out: [DecomposedWindowReport] = []
        for c in bestByPid.values.sorted(by: { $0.appName < $1.appName }) {
            let report = await decomposeWindowHybrid(
                windowID: c.winID,
                pid: c.pid,
                appName: c.appName,
                bundleID: c.bundleID,
                title: c.title,
                windowFrame: c.frame
            )
            out.append(report)
        }
        return out
    }

    // MARK: - Stage 1: Deep AX Structural Extraction (Native + SearchPredicate + Bottom-Up ScrollAreas)

    private func decomposeWindowAX(
        windowID: CGWindowID,
        pid: pid_t,
        appName: String,
        bundleID: String,
        title: String,
        windowFrame: CGRect,
        axTrusted: Bool,
        horizontalHints: inout HorizontalPaneHints
    ) -> DecomposedWindowReport {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard axTrusted else {
            return DecomposedWindowReport(
                windowID: windowID, pid: pid, appName: appName, bundleID: bundleID,
                title: title, windowFrame: windowFrame, axTrusted: false,
                axTreeNodeCount: 0, electronActivated: false, topBarHeight: 38,
                regions: [], railActions: [], tabs: [], menuBarTitles: [],
                strategyUsed: "no-ax-permission", rejectedNoiseCount: 0,
                elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000
            )
        }

        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.12)

        // Activate Chromium/Electron accessibility once per PID.
        let alreadyActivated: Bool = {
            lock.lock()
            defer { lock.unlock() }
            return activatedElectronPids.contains(pid)
        }()
        var electronActivated = alreadyActivated
        if !alreadyActivated {
            // AXEnhancedUserInterface also changes how AppKit animates
            // subsequent AX moves. Leave that application-wide setting alone.
            electronActivated = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
            if electronActivated {
                lock.lock()
                activatedElectronPids.insert(pid)
                lock.unlock()
                Thread.sleep(forTimeInterval: 0.25)
            }
        }

        // Read top-level AXMenuBar titles.
        var menuTitles: [String] = []
        var barObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &barObj) == .success, let bar = barObj {
            for item in Self.children(of: bar as! AXUIElement).dropFirst() {
                if let t = Self.stringAttr(item, kAXTitleAttribute), !t.isEmpty {
                    menuTitles.append(t)
                }
            }
        }

        // Equal-sized documents often coincide after filling a display. An
        // ambiguous AX tree must not seed another document's navigation.
        guard let winEl = SemanticInspector.matchWindow(id: windowID, pid: pid, frame: windowFrame, in: appEl) else {
            return DecomposedWindowReport(
                windowID: windowID, pid: pid, appName: appName, bundleID: bundleID,
                title: title, windowFrame: windowFrame, axTrusted: true,
                axTreeNodeCount: 0, electronActivated: electronActivated, topBarHeight: 38,
                regions: [], railActions: [], tabs: [], menuBarTitles: menuTitles,
                strategyUsed: "no-ax-window", rejectedNoiseCount: 0,
                elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000
            )
        }

        struct NodeSample {
            let el: AXUIElement
            let role: String
            let subrole: String
            let title: String
            let desc: String
            let rect: CGRect
            let depth: Int
        }

        var samples: [NodeSample] = []
        var splitChildren: [NodeSample] = []
        var landmarks: [NodeSample] = []
        var tabs: [DecomposedTab] = []
        var tabActions: [DecomposedRailAction] = []
        var inputs: [NodeSample] = []
        var webAreaEl: AXUIElement?
        var topBarBottom: CGFloat = windowFrame.minY + 38.0

        var queue: [(AXUIElement, Int)] = [(winEl, 0)]
        var head = 0
        let maxNodes = 480
        let maxDepth = 12

        while head < queue.count && samples.count < maxNodes {
            let (el, depth) = queue[head]
            head += 1

            let role = Self.stringAttr(el, kAXRoleAttribute) ?? ""
            let subrole = Self.stringAttr(el, kAXSubroleAttribute) ?? ""
            let nodeTitle = Self.stringAttr(el, kAXTitleAttribute) ?? ""
            let nodeDesc = Self.stringAttr(el, kAXDescriptionAttribute) ?? ""
            let rect = Self.frameAttr(el) ?? .zero

            let sample = NodeSample(el: el, role: role, subrole: subrole, title: nodeTitle, desc: nodeDesc, rect: rect, depth: depth)
            samples.append(sample)
            horizontalHints.observe(role: role, rect: rect)

            if role == "AXWebArea" && webAreaEl == nil {
                webAreaEl = el
            }

            if (role == "AXToolbar" || role == "AXTabGroup") && rect.width > windowFrame.width * 0.35 && rect.height >= 22 && rect.height <= 110 {
                if rect.minY <= windowFrame.minY + 60 {
                    topBarBottom = max(topBarBottom, rect.maxY)
                }
            }

            if ((role == "AXRadioButton" && subrole == "AXTabButton") || role == "AXTab")
                && !nodeTitle.isEmpty && tabs.count < 12 && rect.width > 20 && rect.height > 12 {
                let selected = (Self.intAttr(el, kAXValueAttribute) ?? 0) != 0
                tabs.append(DecomposedTab(title: nodeTitle, isSelected: selected, rect: rect))
                let aid = cacheRailAction(element: el, point: CGPoint(x: rect.midX, y: rect.midY))
                tabActions.append(DecomposedRailAction(
                    actionID: aid,
                    title: Self.shortCleanLabel(nodeTitle, maxLen: 18),
                    iconHint: "doc.text",
                    isSelected: selected,
                    group: "tab",
                    centerPoint: CGPoint(x: rect.midX, y: rect.midY)
                ))
            }

            if role == "AXSplitGroup" && splitChildren.isEmpty {
                for ch in Self.children(of: el) {
                    if let cr = Self.frameAttr(ch), cr.width >= 80, cr.height >= windowFrame.height * 0.40 {
                        splitChildren.append(NodeSample(
                            el: ch,
                            role: Self.stringAttr(ch, kAXRoleAttribute) ?? "",
                            subrole: Self.stringAttr(ch, kAXSubroleAttribute) ?? "",
                            title: Self.stringAttr(ch, kAXTitleAttribute) ?? "",
                            desc: Self.stringAttr(ch, kAXDescriptionAttribute) ?? "",
                            rect: cr,
                            depth: depth + 1
                        ))
                    }
                }
            }

            if ["AXLandmarkNavigation", "AXLandmarkMain", "AXLandmarkComplementary", "AXLandmarkRegion"].contains(subrole)
                && rect.width >= 100 && rect.height >= windowFrame.height * 0.35 {
                landmarks.append(sample)
            }

            if ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"].contains(role)
                && rect.width >= 100 && rect.height >= 20 && rect.height <= windowFrame.height * 0.45 {
                inputs.append(sample)
            }

            if depth < maxDepth {
                for k in Self.children(of: el).prefix(22) {
                    if queue.count < maxNodes * 2 {
                        queue.append((k, depth + 1))
                    }
                }
            }
        }

        // Fast Chromium/WebKit in-process search predicate for deep landmarks when shallow BFS missed them!
        if landmarks.count < 2, let webArea = webAreaEl {
            let foundLandmarks = Self.searchPredicateElements(in: webArea, searchKey: "AXLandmarkSearchKey", limit: 24)
            for el in foundLandmarks {
                if let rect = Self.frameAttr(el), rect.width >= 100, rect.height >= windowFrame.height * 0.35 {
                    landmarks.append(NodeSample(
                        el: el,
                        role: Self.stringAttr(el, kAXRoleAttribute) ?? "",
                        subrole: Self.stringAttr(el, kAXSubroleAttribute) ?? "",
                        title: Self.stringAttr(el, kAXTitleAttribute) ?? "",
                        desc: Self.stringAttr(el, kAXDescriptionAttribute) ?? "",
                        rect: rect,
                        depth: 10
                    ))
                }
            }
        }

        let topBarH = max(28, min(110, topBarBottom - windowFrame.minY))
        let contentTop = windowFrame.minY + topBarH
        let contentHeight = max(100, windowFrame.maxY - contentTop)

        let makeRegion: (DecomposedRegionRole, String, CGRect, String, String) -> DecomposedRegion = { role, label, rect, axR, axS in
            let rawClip = rect.intersection(windowFrame)
            let clipped = (rawClip.isNull || rawClip.isInfinite || rawClip.isEmpty) ? windowFrame : rawClip
            let norm = CGRect(
                x: max(0, min(1, (clipped.minX - windowFrame.minX) / max(1, windowFrame.width))),
                y: max(0, min(1, (clipped.minY - windowFrame.minY) / max(1, windowFrame.height))),
                width: max(0, min(1, clipped.width / max(1, windowFrame.width))),
                height: max(0, min(1, clipped.height / max(1, windowFrame.height)))
            )
            return DecomposedRegion(role: role, label: label, rect: clipped, normRect: norm, axRole: axR, axSubrole: axS)
        }

        var regions: [DecomposedRegion] = []
        var strategy = "single-pane"

        let horizontalSplitCols = Self.selectHorizontalColumnSet(
            from: splitChildren.map { ($0.rect, $0.role, $0.subrole, Self.cleanSemanticName($0.desc, fallback: $0.title)) },
            windowFrame: windowFrame
        )
        let landmarkCols = Self.selectHorizontalColumnSet(
            from: landmarks.map { ($0.rect, $0.role, $0.subrole, Self.cleanSemanticName($0.desc, fallback: $0.title)) },
            windowFrame: windowFrame
        )

        if horizontalSplitCols.count >= 2 {
            strategy = "ax-split-group"
            regions.append(contentsOf: Self.assignColumnRoles(horizontalSplitCols, makeRegion: makeRegion))
        } else if landmarkCols.count >= 2 {
            strategy = "aria-landmarks"
            regions.append(contentsOf: Self.assignColumnRoles(landmarkCols, makeRegion: makeRegion))
        } else {
            // Deep Sparse-Grid Bottom-Up Scrollable Container Probe (penetrates 35+ deep Electron/WebKit DOM layers!)
            let bottomUpContainers = Self.probeScrollContainersBottomUp(
                appEl: appEl,
                window: winEl,
                windowFrame: windowFrame,
                contentTop: contentTop,
                contentHeight: contentHeight
            )
            let bottomUpCols = Self.selectHorizontalColumnSet(from: bottomUpContainers, windowFrame: windowFrame)
            if bottomUpCols.count >= 2 {
                strategy = "ax-bottom-up-scroll"
                regions.append(contentsOf: Self.assignColumnRoles(bottomUpCols, makeRegion: makeRegion))
            } else {
                // Geometry clustering over tall structural containers found in BFS
                let tallCandidates = samples.filter { s in
                    s.depth >= 1
                        && ["AXScrollArea", "AXWebArea", "AXGroup", "AXOutline", "AXList", "AXTable"].contains(s.role)
                        && s.rect.height >= contentHeight * 0.55
                        && s.rect.width >= windowFrame.width * 0.12
                        && s.rect.width <= windowFrame.width * 0.88
                }
                let geoCols = Self.selectHorizontalColumnSet(
                    from: tallCandidates.map { ($0.rect, $0.role, $0.subrole, Self.cleanSemanticName($0.desc, fallback: $0.title)) },
                    windowFrame: windowFrame
                )
                if geoCols.count >= 2 {
                    strategy = "geometry-column-clustering"
                    regions.append(contentsOf: Self.assignColumnRoles(geoCols, makeRegion: makeRegion))
                } else {
                    strategy = "single-content-pane"
                    let mainRect = CGRect(x: windowFrame.minX, y: contentTop, width: windowFrame.width, height: contentHeight)
                    regions.append(makeRegion(.main, "Main", mainRect, "AXWindow", ""))
                }
            }
        }

        if let primaryInput = inputs
            .filter({ $0.rect.midY >= windowFrame.minY + windowFrame.height * 0.45 })
            .max(by: { $0.rect.width < $1.rect.width }) {
            let label = primaryInput.desc.isEmpty ? primaryInput.role : primaryInput.desc
            regions.append(makeRegion(.inputArea, label, primaryInput.rect, primaryInput.role, primaryInput.subrole))
        }

        // Only emit tab actions if there are >= 2 distinct tabs
        let emittedTabs = tabActions.count >= 2 ? tabActions : []

        return DecomposedWindowReport(
            windowID: windowID,
            pid: pid,
            appName: appName,
            bundleID: bundleID,
            title: title,
            windowFrame: windowFrame,
            axTrusted: true,
            axTreeNodeCount: samples.count,
            electronActivated: electronActivated,
            topBarHeight: topBarH,
            regions: regions,
            railActions: emittedTabs,
            tabs: tabs,
            menuBarTitles: menuTitles,
            strategyUsed: strategy,
            rejectedNoiseCount: 0,
            elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000
        )
    }

    // MARK: - Stage 3: Strict Strip Governance (Noise Absorption + Option B Native Rail Rebuild -> Option A Fallback)

    private func governStripsAndRails(
        columns: [DecomposedRegion],
        pid: pid_t,
        windowID: CGWindowID,
        windowFrame: CGRect,
        axTrusted: Bool
    ) -> (columns: [DecomposedRegion], railActions: [DecomposedRailAction], rejectedCount: Int) {
        guard columns.count >= 2 else { return (columns, [], 0) }
        var working = columns.sorted { $0.rect.minX < $1.rect.minX }
        var rejected = 0

        // 1. Absorb any noise strip < 44pt wide into its nearest neighbor!
        var i = 0
        while i < working.count && working.count > 1 {
            if working[i].rect.width < 44.0 {
                let targetIdx = (i == 0) ? 1 : (i - 1)
                let merged = working[targetIdx].rect.union(working[i].rect).intersection(windowFrame)
                let norm = Self.normalize(merged, in: windowFrame)
                let target = working[targetIdx]
                working[targetIdx] = DecomposedRegion(
                    role: target.role,
                    label: target.label,
                    rect: merged,
                    normRect: norm,
                    axRole: target.axRole,
                    axSubrole: target.axSubrole
                )
                working.remove(at: i)
                rejected += 1
                continue
            }
            i += 1
        }

        // 2. Narrow Icon Rails (44pt <= width < 115pt): Option B (Native AX Button Extraction) -> Option A fallback!
        var extractedActions: [DecomposedRailAction] = []
        var result: [DecomposedRegion] = []
        var idx = 0
        while idx < working.count {
            let col = working[idx]
            let isEdge = (idx == 0 || idx == working.count - 1)
            let isNarrowRail = isEdge && col.rect.width >= 44.0 && col.rect.width < 115.0 && working.count >= 2

            if isNarrowRail {
                let nativeBtns = axTrusted ? extractNativeRailButtons(pid: pid, windowID: windowID,
                                                                      frame: windowFrame, railRect: col.rect) : []
                if nativeBtns.count >= 2 {
                    // Option B SUCCESS: replace skinny video column with crisp native iOS rail buttons!
                    extractedActions.append(contentsOf: nativeBtns)
                    idx += 1
                    continue
                } else {
                    // Option A FALLBACK:
                    // - If adjacent column is a Sidebar (< 420pt wide), merge Rail + Sidebar into one clean portrait column!
                    // - Otherwise (e.g. [Rail | Main]), mark as compact `railDrawer` (left-edge drawer toggle, not a main pill)!
                    let nextIdx = (idx == 0) ? 1 : (idx - 1)
                    if idx == 0 && nextIdx < working.count && working[nextIdx].role == .sidebar && working[nextIdx].rect.width < 420 {
                        let neighbor = working[nextIdx]
                        let merged = col.rect.union(neighbor.rect).intersection(windowFrame)
                        working[nextIdx] = DecomposedRegion(
                            role: .sidebar,
                            label: neighbor.label,
                            rect: merged,
                            normRect: Self.normalize(merged, in: windowFrame),
                            axRole: neighbor.axRole,
                            axSubrole: neighbor.axSubrole
                        )
                        idx += 1
                        continue
                    } else {
                        result.append(DecomposedRegion(
                            role: .railDrawer,
                            label: "Rail",
                            rect: col.rect,
                            normRect: col.normRect,
                            axRole: col.axRole,
                            axSubrole: col.axSubrole
                        ))
                        idx += 1
                        continue
                    }
                }
            }

            result.append(col)
            idx += 1
        }

        // Ensure at least one primary `.main` column exists
        if !result.contains(where: { $0.role == .main }), let widestIdx = result.indices.max(by: { result[$0].rect.width < result[$1].rect.width }) {
            let w = result[widestIdx]
            result[widestIdx] = DecomposedRegion(
                role: .main,
                label: w.label == "Rail" ? "Main" : w.label,
                rect: w.rect,
                normRect: w.normRect,
                axRole: w.axRole,
                axSubrole: w.axSubrole
            )
        }

        return (result, extractedActions, rejected)
    }

    /// Option B Native Rail Extractor: samples vertical positions inside a narrow icon rail (`44..110pt`)
    /// using `AXUIElementCopyElementAtPosition` to recover real button titles, selection states, and actions!
    private func extractNativeRailButtons(pid: pid_t, windowID: CGWindowID, frame: CGRect,
                                          railRect: CGRect) -> [DecomposedRailAction] {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.08)
        guard let window = SemanticInspector.matchWindow(id: windowID, pid: pid, frame: frame, in: appEl) else { return [] }

        let interactiveRoles: Set<String> = [
            "AXButton", "AXRadioButton", "AXTab", "AXCheckBox", "AXMenuButton", "AXLink", "AXPopUpButton"
        ]
        var seenBounds: [CGRect] = []
        var actions: [DecomposedRailAction] = []

        let stepY: CGFloat = 28.0
        var y = railRect.minY + 18.0
        let x = railRect.midX

        while y < railRect.maxY - 12.0 && actions.count < 14 {
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(appEl, Float(x), Float(y), &hit) == .success, var el = hit {
                // Walk up at most 4 hops to find the enclosing interactive button/tab
                var matched: AXUIElement?
                for _ in 0..<4 {
                    let role = Self.stringAttr(el, kAXRoleAttribute) ?? ""
                    if interactiveRoles.contains(role) {
                        matched = el
                        break
                    }
                    guard let parent = Self.parent(of: el) else { break }
                    el = parent
                }

                if let btn = matched, MenuAX.element(btn, kAXWindowAttribute) == window,
                   let rect = Self.frameAttr(btn),
                   rect.width >= 16, rect.width <= railRect.width + 24,
                   rect.height >= 16, rect.height <= 96 {
                    let alreadySeen = seenBounds.contains { abs($0.midY - rect.midY) < 14 && abs($0.midX - rect.midX) < 18 }
                    if !alreadySeen {
                        seenBounds.append(rect)
                        let rawTitle = Self.stringAttr(btn, kAXTitleAttribute)
                            ?? Self.stringAttr(btn, kAXDescriptionAttribute)
                            ?? Self.stringAttr(btn, kAXHelpAttribute)
                            ?? ""
                        let cleaned = Self.shortCleanLabel(rawTitle, maxLen: 16)
                        if !cleaned.isEmpty {
                            let selected = (Self.intAttr(btn, kAXValueAttribute) ?? 0) != 0
                            let aid = cacheRailAction(element: btn, point: CGPoint(x: rect.midX, y: rect.midY))
                            actions.append(DecomposedRailAction(
                                actionID: aid,
                                title: cleaned,
                                iconHint: Self.inferIconHint(for: cleaned),
                                isSelected: selected,
                                group: "rail",
                                centerPoint: CGPoint(x: rect.midX, y: rect.midY)
                            ))
                        }
                    }
                }
            }
            y += stepY
        }

        return actions
    }

    // MARK: - Stage 4: Attach 2D Nested Horizontal Sub-Panes (Option B)

    static func attachHorizontalSubPanes(
        to columns: [DecomposedRegion],
        visualSplits: [VisualHorizontalSplit],
        visualCols: [(x0: CGFloat, x1: CGFloat)],
        hints: HorizontalPaneHints,
        axCuts: [CGRect],
        windowFrame: CGRect,
        textBoxes: [VisualTextBox],
        scrollUpperPane: CGRect? = nil
    ) -> [DecomposedRegion] {
        var subPanes: [DecomposedRegion] = []
        for (parentIdx, parent) in columns.enumerated()
        where parent.parentIndex == -1 && parent.role != .railDrawer && parent.rect.width >= 280 {
            let splitY: CGFloat
            let source: String
            if let cut = hints.boundary(in: parent.rect, candidates: axCuts) {
                splitY = cut
                source = "ax-horizontal"
            } else if let split = visualSplits.first(where: { candidate in
                // Rail merging or disagreement between AX and visual columns can
                // move a seam into another parent. Never extrapolate from its midpoint.
                guard visualCols.indices.contains(candidate.columnIndex) else { return false }
                let col = visualCols[candidate.columnIndex]
                let overlap = min(parent.normRect.maxX, col.x1) - max(parent.normRect.minX, col.x0)
                return overlap >= max(parent.normRect.width, col.x1 - col.x0) * 0.8
            }) {
                source = split.kind
                splitY = windowFrame.minY + split.yNorm * windowFrame.height
            } else if let upper = scrollUpperPane, parent.role == .main,
                      abs(upper.minX - parent.rect.minX) <= 4, abs(upper.maxX - parent.rect.maxX) <= 4,
                      abs(upper.minY - parent.rect.minY) <= 4,
                      !axCuts.contains(where: { $0.maxX > upper.minX && $0.minX < upper.maxX }),
                      VisualColumnDetector.acceptsScrollRow(upper: upper, parent: parent.rect,
                                                           window: windowFrame, boxes: textBoxes) {
                // Recheck even a previously accepted row against the current image.
                source = "scroll-horizontal"
                splitY = upper.maxY
            } else { continue }
            let upperH = splitY - parent.rect.minY
            let lowerH = parent.rect.maxY - splitY
            guard upperH >= 180 && lowerH >= 120,
                  !hints.isComposer(in: parent.rect, cut: splitY, motionOnly: source == "scroll-horizontal"),
                  !VisualColumnDetector.crossesTextLinesHorizontally(
                    yNorm: (splitY - windowFrame.minY) / windowFrame.height,
                    x0: parent.normRect.minX, x1: parent.normRect.maxX, textBoxes: textBoxes
                  ) else { continue }

            let upperRect = CGRect(x: parent.rect.minX, y: parent.rect.minY, width: parent.rect.width, height: upperH)
            let lowerRect = CGRect(x: parent.rect.minX, y: splitY, width: parent.rect.width, height: lowerH)
            let upperNorm = Self.normalize(upperRect, in: windowFrame)
            let lowerNorm = Self.normalize(lowerRect, in: windowFrame)

            let upperLabel = VisualColumnDetector.inferHeadingLabel(in: upperNorm, textBoxes: textBoxes) ?? "Top"
            let lowerLabel = VisualColumnDetector.inferHeadingLabel(in: lowerNorm, textBoxes: textBoxes) ?? "Bottom"

            subPanes.append(DecomposedRegion(
                role: .subTop,
                label: upperLabel,
                rect: upperRect,
                normRect: upperNorm,
                axRole: "VisualSubTop",
                axSubrole: source,
                parentIndex: parentIdx
            ))
            subPanes.append(DecomposedRegion(
                role: .subBottom,
                label: lowerLabel,
                rect: lowerRect,
                normRect: lowerNorm,
                axRole: "VisualSubBottom",
                axSubrole: source,
                parentIndex: parentIdx
            ))
        }

        return subPanes
    }

    // MARK: - Deep AX Fast Primitives (Bottom-Up ScrollAreas + SearchPredicate)

    /// Samples a sparse 5x3 grid across the window content area and walks UP `AXParent` to discover
    /// independent tall scrollable containers (`AXScrollArea` / `AXOutline` / `AXList` / `AXTable`) —
    /// bypasses 35+ layers of Electron/WebKit `AXGroup` nesting in ~10ms!
    private static func probeScrollContainersBottomUp(
        appEl: AXUIElement,
        window: AXUIElement,
        windowFrame: CGRect,
        contentTop: CGFloat,
        contentHeight: CGFloat
    ) -> [(rect: CGRect, role: String, subrole: String, label: String)] {
        let containerRoles: Set<String> = ["AXScrollArea", "AXOutline", "AXList", "AXTable", "AXWebArea"]
        let xFracs: [CGFloat] = [0.09, 0.28, 0.50, 0.72, 0.90]
        let yFracs: [CGFloat] = [0.25, 0.52, 0.78]

        var found: [(rect: CGRect, role: String, subrole: String, label: String)] = []

        for xf in xFracs {
            for yf in yFracs {
                let px = Float(windowFrame.minX + xf * windowFrame.width)
                let py = Float(contentTop + yf * contentHeight)
                var hit: AXUIElement?
                guard AXUIElementCopyElementAtPosition(appEl, px, py, &hit) == .success, var el = hit else {
                    continue
                }
                for _ in 0..<18 {
                    let role = stringAttr(el, kAXRoleAttribute) ?? ""
                    let subrole = stringAttr(el, kAXSubroleAttribute) ?? ""
                    if containerRoles.contains(role) || subrole.hasPrefix("AXLandmark") {
                        if MenuAX.element(el, kAXWindowAttribute) == window, let rect = frameAttr(el),
                           rect.height >= contentHeight * 0.50,
                           rect.width >= 115,
                           rect.width <= windowFrame.width * 0.88 {
                            let label = cleanSemanticName(
                                stringAttr(el, kAXDescriptionAttribute) ?? "",
                                fallback: stringAttr(el, kAXTitleAttribute) ?? ""
                            )
                            found.append((rect, role, subrole, label))
                            break
                        }
                    }
                    guard let p = parent(of: el) else { break }
                    el = p
                }
            }
        }
        return found
    }

    /// VoiceOver-style in-process bulk search inside Chromium/WebKit `AXWebArea` via `AXUIElementsForSearchPredicate`.
    private static func searchPredicateElements(in root: AXUIElement, searchKey: String, limit: Int) -> [AXUIElement] {
        let params: NSDictionary = [
            "AXDirection": "AXDirectionNext",
            "AXResultsLimit": limit,
            "AXSearchKey": searchKey,
            "AXImmediateDescendantsOnly": false,
        ]
        var result: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            root,
            "AXUIElementsForSearchPredicate" as CFString,
            params as CFTypeRef,
            &result
        )
        guard status == .success, let arr = result as? [AXUIElement] else {
            return []
        }
        return arr
    }

    // MARK: - Region Building & Naming Helpers

    private static func buildVisualRegions(
        columns: [(x0: CGFloat, x1: CGFloat)],
        windowFrame: CGRect,
        topBarHeight: CGFloat,
        textBoxes: [VisualTextBox]
    ) -> [DecomposedRegion] {
        let contentTop = windowFrame.minY + topBarHeight
        let contentH = max(100, windowFrame.height - topBarHeight)
        let mainIdx = columns.indices.max(by: {
            (columns[$0].x1 - columns[$0].x0) < (columns[$1].x1 - columns[$1].x0)
        }) ?? 0

        var visRegions: [DecomposedRegion] = []
        for (idx, col) in columns.enumerated() {
            let wFrac = col.x1 - col.x0
            let wPt = wFrac * windowFrame.width
            let role: DecomposedRegionRole
            let defaultLabel: String
            if (idx == 0 || idx == columns.count - 1) && wPt < 115.0 {
                role = .navRail; defaultLabel = "Rail"
            } else if columns.count == 3 {
                if idx == 0 { role = .sidebar; defaultLabel = "Sidebar" }
                else if idx == 1 { role = .main; defaultLabel = "Main" }
                else { role = .inspector; defaultLabel = "Right" }
            } else if idx == mainIdx {
                role = .main; defaultLabel = "Main"
            } else if idx < mainIdx {
                role = .sidebar
                let leftCount = mainIdx
                defaultLabel = (leftCount >= 2 && idx == 0) ? "Nav" : "Sidebar"
            } else {
                role = .inspector; defaultLabel = "Right"
            }
            let rect = CGRect(
                x: windowFrame.minX + col.x0 * windowFrame.width,
                y: contentTop,
                width: wPt,
                height: contentH
            )
            let norm = CGRect(
                x: col.x0,
                y: topBarHeight / max(1, windowFrame.height),
                width: wFrac,
                height: contentH / max(1, windowFrame.height)
            )
            visRegions.append(DecomposedRegion(
                role: role,
                label: defaultLabel,
                rect: rect,
                normRect: norm,
                axRole: "VisualCarve",
                axSubrole: ""
            ))
        }
        return visRegions
    }

    private static func selectHorizontalColumnSet(
        from candidates: [(rect: CGRect, role: String, subrole: String, label: String)],
        windowFrame: CGRect
    ) -> [(rect: CGRect, role: String, subrole: String, label: String)] {
        guard !candidates.isEmpty else { return [] }
        var dedup: [(rect: CGRect, role: String, subrole: String, label: String)] = []
        let sorted = candidates.sorted {
            if abs($0.rect.minX - $1.rect.minX) > 24 { return $0.rect.minX < $1.rect.minX }
            return ($0.rect.height * $0.rect.width) > ($1.rect.height * $1.rect.width)
        }
        for c in sorted {
            if let last = dedup.last {
                let overlapX = max(0, min(last.rect.maxX, c.rect.maxX) - max(last.rect.minX, c.rect.minX))
                let minW = min(last.rect.width, c.rect.width)
                if overlapX > minW * 0.25 { continue }
            }
            dedup.append(c)
            if dedup.count >= 4 { break }
        }
        let totalW = dedup.reduce(0) { $0 + $1.rect.width }
        return totalW >= windowFrame.width * 0.65 ? dedup : []
    }

    private static func assignColumnRoles(
        _ cols: [(rect: CGRect, role: String, subrole: String, label: String)],
        makeRegion: (DecomposedRegionRole, String, CGRect, String, String) -> DecomposedRegion
    ) -> [DecomposedRegion] {
        guard let mainIdx = cols.indices.max(by: { cols[$0].rect.width < cols[$1].rect.width }) else { return [] }
        return cols.enumerated().map { idx, c in
            let role: DecomposedRegionRole
            let defaultLabel: String
            if (idx == 0 || idx == cols.count - 1) && c.rect.width < 115.0 {
                role = .navRail; defaultLabel = "Rail"
            } else if idx == mainIdx {
                role = .main; defaultLabel = "Main"
            } else if idx < mainIdx {
                role = .sidebar
                let leftCount = mainIdx
                defaultLabel = (leftCount >= 2 && idx == 0) ? "Nav" : "Sidebar"
            } else {
                role = .inspector; defaultLabel = "Right"
            }
            let lbl = c.label.isEmpty ? defaultLabel : c.label
            return makeRegion(role, lbl, c.rect, c.role, c.subrole)
        }
    }

    private func cacheRailAction(element: AXUIElement?, point: CGPoint) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        if railActionCache.count > 240 { railActionCache.removeAll() }
        let id = nextRailActionID
        nextRailActionID &+= 1
        if nextRailActionID >= 299_000 { nextRailActionID = 200_000 }
        railActionCache[id] = (element, point)
        return id
    }

    private static func normalize(_ rect: CGRect, in windowFrame: CGRect) -> CGRect {
        CGRect(
            x: max(0, min(1, (rect.minX - windowFrame.minX) / max(1, windowFrame.width))),
            y: max(0, min(1, (rect.minY - windowFrame.minY) / max(1, windowFrame.height))),
            width: max(0, min(1, rect.width / max(1, windowFrame.width))),
            height: max(0, min(1, rect.height / max(1, windowFrame.height)))
        )
    }

    private static func cleanSemanticName(_ primary: String, fallback: String) -> String {
        let raw = primary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : primary
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 20 else { return "" }
        let lower = trimmed.lowercased()
        if lower == "group" || lower == "scroll area" || lower == "web area" || lower == "split group"
            || lower.hasSuffix("view") || lower.hasSuffix("container") || lower.hasSuffix("wrapper") || lower.hasSuffix("controller") {
            return ""
        }
        return trimmed
    }

    private static func shortCleanLabel(_ raw: String, maxLen: Int) -> String {
        let cleaned = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= maxLen { return cleaned }
        return String(cleaned.prefix(maxLen - 1)) + "…"
    }

    private static func inferIconHint(for title: String) -> String {
        let lower = title.lowercased()
        if lower.contains("search") || lower.contains("find") || lower.contains("搜索") { return "magnifyingglass" }
        if lower.contains("file") || lower.contains("explorer") || lower.contains("project") || lower.contains("文件") { return "folder" }
        if lower.contains("git") || lower.contains("source") || lower.contains("branch") { return "arrow.triangle.branch" }
        if lower.contains("chat") || lower.contains("message") || lower.contains("对话") || lower.contains("消息") { return "bubble.left" }
        if lower.contains("term") || lower.contains("console") || lower.contains("终端") { return "terminal" }
        if lower.contains("setting") || lower.contains("pref") || lower.contains("设置") { return "gearshape" }
        if lower.contains("new") || lower.contains("add") || lower.contains("新建") { return "plus" }
        if lower.contains("ext") || lower.contains("plugin") || lower.contains("插件") { return "puzzlepiece" }
        if lower.contains("debug") || lower.contains("run") || lower.contains("调试") { return "play.circle" }
        if lower.contains("back") || lower.contains("返回") { return "chevron.left" }
        if lower.contains("home") || lower.contains("首页") { return "house" }
        if lower.contains("history") || lower.contains("历史") { return "clock" }
        return "square.grid.2x2"
    }

    // MARK: - Low-level AX Helpers

    private static func parent(of el: AXUIElement) -> AXUIElement? {
        var obj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &obj) == .success, let obj else {
            return nil
        }
        return (obj as! AXUIElement)
    }

    private static func children(of el: AXUIElement) -> [AXUIElement] {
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

    private static func intAttr(_ el: AXUIElement, _ attr: String) -> Int? {
        var obj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &obj) == .success else { return nil }
        return (obj as? NSNumber)?.intValue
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
