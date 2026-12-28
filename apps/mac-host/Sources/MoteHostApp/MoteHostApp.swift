import AppKit
import CoreImage.CIFilterBuiltins
import HostCore
import MoteFFIBindings
import ScreenCaptureKit
import SemanticEngine
import SwiftUI

@MainActor
final class HostAppState: ObservableObject {
    @Published var isRunning = false
    @Published var endpointID = ""
    @Published var telemetry = HostTelemetrySnapshot(activeLayoutMode: "Standby")
    @Published var pairingTicketJSON: String?
    @Published var pairingSecondsRemaining: Int = 0
    @Published var generatingTicket = false
    @Published var pairingError = false
    @Published var recentPairingBanner: String?
    @Published var relaySavedBanner: String?
    @Published var trustedPeers: [FfiTrustedPeer] = []
    @Published var screenRecordingGranted = false
    @Published var accessibilityGranted = false
    @Published var relayDraft: HostRelaySettings {
        didSet {
            relayError = nil
            relaySavedBanner = nil
        }
    }
    private static let publicRestartPaused = "mote.host.public_restart_paused"
    private var savedRelay = HostRelaySettings(
        stored: UserDefaults.standard.object(forKey: "mote.host.relay_settings"),
        legacy: UserDefaults.standard.string(forKey: "mote.host.custom_relay_url")
    )
    @Published var relayError: String?
    @Published var restarting = false
    @Published var preventSleepWhenConnected: Bool = UserDefaults.standard.object(forKey: "mote.host.prevent_sleep") as? Bool ?? true
    @Published var didCopyTicket = false
    @Published var copiedEndpoint = false
    @Published var hostError: String?

    private var coordinator: HostSessionCoordinator?
    private var qrTimerTask: Task<Void, Never>?
    private var qrRevision: UInt64 = 0
    private static let ticketLifetime = 90
    private var hostRevision: UInt64 = 0

    init() {
        relayDraft = savedRelay
        refreshPermissions()
        startSavedRelay()
        relayError = hostError
    }

    var hostDisplayName: String {
        var name = Host.current().localizedName ?? "Mac"
        if name.lowercased().hasSuffix(".local") {
            name = String(name.dropLast(6))
        }
        return name.replacingOccurrences(of: "-", with: " ")
    }

    var isConnected: Bool {
        telemetry.connectedDevice != nil
    }

    var needsPermissions: Bool {
        !screenRecordingGranted || !accessibilityGranted
    }

    var localizedPathLabel: String {
        switch telemetry.network.transport {
        case .privateIP, .otherIP: return MoteStrings.directIP
        case .relay: return MoteStrings.relayEncrypted
        case .negotiating: return MoteStrings.negotiating
        }
    }

    var systemNetworkLabel: String {
        guard let system = telemetry.network.system else { return "—" }
        guard system.available else { return MoteStrings.t("暂不可用", "Unavailable") }
        var parts = system.interfaces.map { interface in
            switch interface {
            case .wifi: "Wi-Fi"
            case .ethernet: MoteStrings.t("以太网", "Ethernet")
            case .cellular: MoteStrings.t("蜂窝网络", "Cellular")
            case .loopback: MoteStrings.t("回环", "Loopback")
            case .other: MoteStrings.t("其他接口", "Other interface")
            }
        }
        if parts.isEmpty { parts.append(MoteStrings.t("未知接口", "Unknown interface")) }
        if system.expensive { parts.append(MoteStrings.t("高成本", "Expensive")) }
        if system.constrained { parts.append(MoteStrings.t("低数据模式", "Low Data Mode")) }
        return parts.joined(separator: " · ")
    }

    var statusSummary: String {
        if let err = hostError {
            return err
        }
        if isConnected {
            var parts = [MoteStrings.quicRTT + " " + (telemetry.network.quicRTT.map { "\($0) ms" } ?? "—")]
            if telemetry.isStreaming {
                let mbps = String(format: "%.1f Mbps", Double(telemetry.targetBitrateKbps) / 1000.0)
                parts.append(MoteStrings.t("目标 ", "Target ") + mbps)
            }
            return parts.joined(separator: " · ")
        }
        return isRunning ? MoteStrings.readyWaiting : MoteStrings.starting
    }

    var statusLabel: String {
        if hostError != nil { return MoteStrings.unavailable }
        if needsPermissions { return MoteStrings.permissionsHeader }
        if isConnected { return localizedPathLabel }
        return isRunning ? MoteStrings.ready : MoteStrings.starting
    }

    func refreshPermissions() {
        accessibilityGranted = SemanticInspector.isAccessibilityTrusted(prompt: false)
        if CGPreflightScreenCaptureAccess() {
            screenRecordingGranted = true
        } else {
            Task {
                let liveOK = (try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)) != nil
                await MainActor.run {
                    self.screenRecordingGranted = liveOK
                }
            }
        }
    }

    func requestScreenRecording() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        refreshPermissions()
    }

    func requestAccessibility() {
        _ = SemanticInspector.isAccessibilityTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        refreshPermissions()
    }

    func refreshIdleNetwork() {
        coordinator?.refreshIdleNetwork()
    }

    private func startHost(mode: HostRelaySettings.Mode, relay: String?) {
        hostError = nil
        hostRevision &+= 1
        let revision = hostRevision
        let coord = HostSessionCoordinator(
            onTelemetryChange: { [weak self] snap in
                Task { @MainActor in
                    guard let self, self.hostRevision == revision else { return }
                    self.telemetry = snap
                }
            },
            onPairingComplete: { [weak self] deviceName in
                Task { @MainActor in
                    guard let self, self.hostRevision == revision else { return }
                    self.hidePairingQR()
                    self.recentPairingBanner = MoteStrings.pairedWith(deviceName)
                    self.refreshTrustedPeers()
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        if self.recentPairingBanner == MoteStrings.pairedWith(deviceName) {
                            self.recentPairingBanner = nil
                        }
                    }
                }
            }
        )

        do {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let storageDir = appSupport.appendingPathComponent("MoteHost", isDirectory: true).path
            let cfg = FfiHostConfig(
                hostName: hostDisplayName,
                storageDir: storageDir,
                enableMdns: mode != .privateOnly,
                enableRelay: true,
                customRelayUrl: relay
            )
            let id = try coord.start(config: cfg)
            self.coordinator = coord
            self.endpointID = id
            self.isRunning = true
            self.refreshTrustedPeers()
        } catch {
            self.hostError = MoteStrings.hostStartFailed
            self.isRunning = false
        }
    }

    var relayChanged: Bool { relayDraft.differs(from: savedRelay) }
    var canStartRelay: Bool { !restarting && (relayChanged || !isRunning) }

    func discardRelayDraft() {
        relayDraft = savedRelay
        if !isRunning { relayError = hostError }
    }

    func applyRelay() {
        guard canStartRelay else { return }
        let candidate = relayDraft
        let relay: String?
        do {
            relay = try makeRelayConfig(mode: candidate.mode.rawValue, urls: candidate.addresses)
        } catch {
            relayError = MoteStrings.invalidRelay
            return
        }
        relayError = nil
        relaySavedBanner = nil
        restart(after: coordinator?.shutdown()) {
            let defaults = UserDefaults.standard
            self.startHost(mode: candidate.mode, relay: relay)
            guard self.isRunning else {
                // A failed switch to private-only cannot automatically resume
                // public discovery, even on the next app launch.
                guard candidate.canRestore(self.savedRelay) else {
                    defaults.set(true, forKey: Self.publicRestartPaused)
                    self.hostError = MoteStrings.publicRestartPaused
                    self.relayError = self.hostError
                    return
                }
                if candidate.differs(from: self.savedRelay) { self.startSavedRelay() }
                self.relayError = self.isRunning ? MoteStrings.relayRestored : self.hostError
                return
            }
            defaults.set(candidate.stored, forKey: "mote.host.relay_settings")
            defaults.removeObject(forKey: "mote.host.custom_relay_url")
            defaults.removeObject(forKey: Self.publicRestartPaused)
            self.savedRelay = HostRelaySettings(stored: candidate.stored, legacy: nil)
            self.relayDraft = self.savedRelay
            self.relaySavedBanner = MoteStrings.relayApplied
            let revision = self.hostRevision
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                if revision == self.hostRevision { self.relaySavedBanner = nil }
            }
        }
    }

    private func startSavedRelay() {
        guard !UserDefaults.standard.bool(forKey: Self.publicRestartPaused) || savedRelay.mode == .privateOnly else {
            hostError = MoteStrings.publicRestartPaused
            return
        }
        do {
            let relay = try makeRelayConfig(mode: savedRelay.mode.rawValue, urls: savedRelay.addresses)
            startHost(mode: savedRelay.mode, relay: relay)
        } catch {
            hostError = MoteStrings.invalidRelay
        }
    }

    private func restart(after stopped: Task<Void, Never>?, start: @escaping @MainActor () -> Void) {
        restarting = true
        hostRevision &+= 1
        let revision = hostRevision
        hidePairingQR()
        coordinator = nil
        isRunning = false
        endpointID = ""
        trustedPeers = []
        telemetry = HostTelemetrySnapshot(activeLayoutMode: "Standby")
        Task { @MainActor in
            // Never run two controllers or start a host after the user quit.
            await stopped?.value
            guard self.hostRevision == revision else { return }
            start()
            self.restarting = false
        }
    }

    func generatePairingQR() {
        guard let coordinator, !generatingTicket, !needsPermissions else { return }
        hidePairingQR()
        generatingTicket = true
        let request = qrRevision
        let revision = hostRevision
        let lifetime = Self.ticketLifetime
        let expires = ContinuousClock.now.advanced(by: .seconds(lifetime))
        Task {
            defer { self.generatingTicket = false }
            do {
                let ticket = try await Task.detached(priority: .userInitiated) {
                    try coordinator.createPairingTicketJSON(ttlSecs: UInt64(lifetime))
                }.value
                guard hostRevision == revision, qrRevision == request, !needsPermissions else { return }
                pairingTicketJSON = ticket
                pairingSecondsRemaining = lifetime
                startQRCountdown(until: expires)
            } catch {
                guard hostRevision == revision, qrRevision == request else { return }
                pairingError = true
            }
        }
    }

    func hidePairingQR() {
        qrRevision &+= 1
        qrTimerTask?.cancel()
        qrTimerTask = nil
        pairingTicketJSON = nil
        pairingSecondsRemaining = 0
        pairingError = false
        didCopyTicket = false
    }

    private func startQRCountdown(until deadline: ContinuousClock.Instant) {
        qrTimerTask?.cancel()
        qrTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.pairingTicketJSON != nil, !Task.isCancelled else { return }
                let left = ContinuousClock.now.duration(to: deadline).components
                let seconds = Int(left.seconds) + (left.attoseconds > 0 ? 1 : 0)
                if seconds <= 0 {
                    self.generatePairingQR()
                    return
                }
                self.pairingSecondsRemaining = seconds
            }
        }
    }

    func copyPairingTicket(_ qr: String) {
        guard qr == pairingTicketJSON else { return }
        let request = qrRevision
        // Write the marker and text as one item so clipboard sync never sees an unmarked ticket.
        let item = NSPasteboardItem()
        guard item.setData(Data(), forType: HostSessionCoordinator.concealedPasteboardType),
              item.setString(qr, forType: .string) else { return }
        NSPasteboard.general.clearContents()
        didCopyTicket = NSPasteboard.general.writeObjects([item])
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if self.qrRevision == request { self.didCopyTicket = false }
        }
    }

    func copyEndpointID() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(endpointID, forType: .string)
        copiedEndpoint = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.copiedEndpoint = false
        }
    }

    func setCurtain(_ enabled: Bool) {
        // An idle host has no remote user who could lift the black shields.
        guard !enabled || (isConnected && !needsPermissions) else { return }
        coordinator?.setCurtainEnabled(enabled)
    }

    func setPreventSleep(_ enabled: Bool) {
        preventSleepWhenConnected = enabled
        UserDefaults.standard.set(enabled, forKey: "mote.host.prevent_sleep")
        coordinator?.setPreventSleepWhileConnected(enabled)
    }

    func refreshTrustedPeers() {
        trustedPeers = coordinator?.listTrustedPeers() ?? []
    }

    func manageDevice(_ action: HostDeviceAction, peer: FfiTrustedPeer) -> String? {
        guard !restarting, let coordinator else { return MoteStrings.deviceChanged }
        switch coordinator.performDeviceAction(action, peer: peer) {
        case .stale:
            refreshTrustedPeers()
            return MoteStrings.deviceChanged
        case .failed:
            refreshTrustedPeers()
            return MoteStrings.revokeError
        case .revoked:
            refreshTrustedPeers()
        case let .restarting(stopped):
            // Device actions must never apply a draft left on the Network tab.
            restart(after: stopped) { self.startSavedRelay() }
        }
        return nil
    }

    func shutdown() {
        hostRevision &+= 1
        qrTimerTask?.cancel()
        coordinator?.shutdown()
    }
}

// The host menu and Settings share a palette. AppKit resolves it per window so
// a change of system appearance doesn't leave the text on the wrong surface.
private enum HostStyle {
    static let menu = color(0xf5f7fb, 0x171d29)
    static let settings = color(0xf4f5f8, 0x141a26)
    static let toolbar = color(0xeff2f7, 0x1c2331)
    static let card = color(0xffffff, 0x242e3e)
    static let text = color(0x111e38, 0xf0f5ff)
    static let secondary = color(0x627088, 0xb3c1d9)
    static let line = color(0xdfe5ef, 0x39465f)
    static let blue = color(0x2451c9, 0x94b8ff)
    static let blueFill = color(0xe7efff, 0x243e6b)
    static let selectedTab = color(0xdde6f9, 0x2c4268)
    static let segments = color(0xe9edf3, 0x172031)
    static let green = color(0x006d61, 0x60dfc9)
    static let online = color(0x0f9d79, 0x34c499)
    static let switchOn = color(0x27ab74, 0x34c499)
    static let warning = color(0x96511d, 0xffbf78)
    static let warningDot = color(0xd59238, 0xffbf78)
    static let red = color(0xbc3b35, 0xff988c)
    static let redFill = color(0xfce9e6, 0x542d31)
    static let primaryButton = color(0x2451c9, 0x315dd5)
    static let destructiveButton = color(0xbc3b35, 0xb93732)

    private static func color(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255,
                alpha: 1
            )
        })
    }
}

private struct HostButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .background(HostStyle.text.opacity(enabled && hovered ? 0.055 : 0), in: RoundedRectangle(cornerRadius: 10))
            .opacity(configuration.isPressed ? 0.64 : 1)
            .onHover { hovered = $0 }
    }
}

private struct HostDivider: View {
    var body: some View {
        Rectangle().fill(HostStyle.line).frame(height: 0.75)
    }
}

private struct HostPermission: View {
    let granted: Bool
    let request: () -> Void

    var body: some View {
        if granted {
            Text(MoteStrings.granted)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(HostStyle.green)
        } else {
            Button(action: request) {
                Text(MoteStrings.grant)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(HostStyle.blue)
                    .frame(width: 81, height: 29)
                    .background(HostStyle.blueFill, in: RoundedRectangle(cornerRadius: 9))
            }
        }
    }
}

private struct QRCodeView: View {
    let payload: String
    @State private var image: NSImage?
    @Environment(\.displayScale) private var scale
    private static let context = CIContext()

    var body: some View {
        // Dense tickets can need more than 138 pixels on a non-Retina display.
        let side = min(260, max(138, 2 * (image?.size.width ?? 0) / scale))
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.none)
                    .scaledToFit()
                    .accessibilityLabel(MoteStrings.scanPrompt)
            } else {
                Text(MoteStrings.qrError)
                    .font(.system(size: 12))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(HostStyle.secondary)
            }
        }
        .frame(width: side, height: side)
        // Keep a light quiet zone even when the rest of the card is dark.
        .padding(10)
        .background(.white, in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: payload, initial: true) { _, value in
            // Do not allocate filters or regenerate the code on each countdown tick.
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(value.utf8)
            filter.correctionLevel = "M"
            let ink = CIFilter.falseColor()
            ink.inputImage = filter.outputImage
            ink.color0 = CIColor(red: 17 / 255, green: 29 / 255, blue: 68 / 255)
            ink.color1 = .white
            guard let output = ink.outputImage,
                  let cg = Self.context.createCGImage(output, from: output.extent) else {
                image = nil
                return
            }
            image = NSImage(cgImage: cg, size: output.extent.size)
        }
    }
}

struct MenuBarPopoverView: View {
    @ObservedObject var state: HostAppState
    @Environment(\.openSettings) private var openSettings

    private var showingView: Bool {
        state.isConnected && state.telemetry.isStreaming && !state.needsPermissions
            && !state.telemetry.activeLayoutMode.isEmpty
    }

    private var showingCode: Bool {
        state.pairingTicketJSON != nil || state.generatingTicket
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            identity
            if state.needsPermissions {
                permissions.padding(.top, 13)
                if state.telemetry.curtainEnabled {
                    curtain.padding(.top, 8)
                }
            } else {
                actions.padding(.top, showingView ? 12 : 13)
                if showingCode {
                    pairingCard.padding(.top, 13)
                }
                if state.pairingError {
                    Text(MoteStrings.qrError)
                        .foregroundStyle(HostStyle.warning)
                        .padding(.top, 10)
                }
            }
            if state.telemetry.curtainFailed {
                Label(MoteStrings.curtainFailed, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(HostStyle.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
            }
            if let banner = state.recentPairingBanner {
                Label(banner, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(HostStyle.green)
                    .lineLimit(2)
                    .padding(.top, 10)
            }
            footer.padding(.top, state.needsPermissions ? 14 : showingCode ? 12 : showingView ? 17 : 6)
        }
        .padding(.horizontal, 13)
        .frame(width: 320)
        .background(HostStyle.menu)
        .foregroundStyle(HostStyle.text)
        .buttonStyle(HostButtonStyle())
        .onAppear { state.refreshTrustedPeers() }
        .onDisappear { state.hidePairingQR() }
        .onChange(of: state.needsPermissions) { _, needed in
            if needed { state.hidePairingQR() }
        }
        .task {
            while !Task.isCancelled {
                state.refreshPermissions()
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }
    }

    private var header: some View {
        let warning = state.needsPermissions || state.hostError != nil
        let ready = state.isRunning && (!state.isConnected || state.telemetry.network.transport != .negotiating)
        return HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                // The Mac .icns includes a transparent 10% margin on each side.
                .frame(width: 48, height: 48)
                .frame(width: 38, height: 38)
                .accessibilityHidden(true)
            Text("Mote").font(.system(size: 20, weight: .bold))
            Spacer(minLength: 3)
            HStack(spacing: 8) {
                Circle()
                    .fill(warning ? HostStyle.warningDot : ready ? HostStyle.online : HostStyle.secondary)
                    .frame(width: 7, height: 7)
                Text(state.statusLabel)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(warning ? HostStyle.warning : ready ? HostStyle.green : HostStyle.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .help(state.statusSummary)
        }
        .padding(.leading, 4)
        .padding(.trailing, 2)
        .padding(.top, 17)
        .padding(.bottom, 16)
    }

    private var identity: some View {
        let remote = state.isConnected && !state.needsPermissions
        let name = remote ? state.telemetry.connectedDevice ?? "" : state.hostDisplayName
        let subtitle = state.hostError ?? (state.needsPermissions ? MoteStrings.permissionPrompt :
            remote ? MoteStrings.connected : state.isRunning ? MoteStrings.waiting : MoteStrings.starting)
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: remote ? (name.lowercased().contains("ipad") ? "ipad" : "iphone") : "laptopcomputer")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(HostStyle.blue)
                    .frame(width: 41, height: 41)
                    .background(HostStyle.blueFill, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(name)
                        .font(.system(size: 15.5, weight: .bold))
                        .lineLimit(1)
                        .help(name)
                    Text(subtitle)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(state.hostError == nil ? HostStyle.secondary : HostStyle.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .frame(minHeight: 70)
            if showingView {
                HostDivider()
                HStack(spacing: 10) {
                    Text(MoteStrings.captureScope)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HostStyle.secondary)
                        .fixedSize()
                    Spacer(minLength: 0)
                    Text(MoteStrings.layout(state.telemetry.activeLayoutMode))
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 2)
                .frame(height: 33.25)
            }
        }
        .padding(.horizontal, 12)
        .background(HostStyle.card, in: RoundedRectangle(cornerRadius: 15))
        .help(state.statusSummary)
    }

    private var actions: some View {
        HStack(spacing: 0) {
            curtain.frame(width: 144)
            Rectangle().fill(HostStyle.line).frame(width: 1, height: 42)
            actionTile(
                symbol: "viewfinder",
                title: showingCode ? MoteStrings.hideQR : MoteStrings.pairNewDevice,
                detail: state.generatingTicket ? "…" : showingCode ?
                    MoteStrings.expiresIn(state.pairingSecondsRemaining) : MoteStrings.scanPhone,
                highlighted: true
            ) {
                if showingCode { state.hidePairingQR() } else { state.generatePairingQR() }
            }
            .disabled(!state.isRunning || state.generatingTicket)
            .help(MoteStrings.scanPrompt)
        }
        .background(HostStyle.card, in: RoundedRectangle(cornerRadius: 15))
    }

    private var curtain: some View {
        let enabled = state.telemetry.curtainEnabled
        return actionTile(
            symbol: "eye.slash",
            title: MoteStrings.privacyCurtain,
            detail: enabled ? MoteStrings.t("已开启", "On") : MoteStrings.t("已关闭", "Off"),
            highlighted: false,
            active: enabled
        ) {
            state.setCurtain(!enabled)
        }
        .disabled(!enabled && !state.isConnected)
        .help(state.isConnected ? MoteStrings.privacyCurtainHint : MoteStrings.t("手机连接后可开启", "Available once your phone connects"))
    }

    private func actionTile(
        symbol: String, title: String, detail: String, highlighted: Bool, active: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 15.5, weight: .medium))
                    .frame(width: 19, height: 18)
                    .foregroundStyle(highlighted || active ? HostStyle.blue : HostStyle.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(highlighted ? HostStyle.blue : HostStyle.text)
                    Text(detail)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(active ? HostStyle.green : HostStyle.secondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                Spacer(minLength: 0)
            }
            .padding(.leading, highlighted ? 14 : 12)
            .padding(.trailing, 5)
            .frame(maxWidth: .infinity, minHeight: 66)
        }
    }

    private var pairingCard: some View {
        VStack(spacing: 0) {
            if let code = state.pairingTicketJSON {
                QRCodeView(payload: code)
            } else {
                ProgressView().frame(width: 158, height: 158)
            }
            Text(MoteStrings.scanPrompt)
                .font(.system(size: 13.5, weight: .semibold))
                .frame(height: 27)
            HostDivider().padding(.horizontal, 15).padding(.top, 12)
            HStack(spacing: 0) {
                Button {
                    if let code = state.pairingTicketJSON { state.copyPairingTicket(code) }
                } label: {
                    Text(state.didCopyTicket ? MoteStrings.copied : MoteStrings.copyCode)
                        .frame(maxWidth: .infinity, minHeight: 52)
                }
                Button(action: state.generatePairingQR) {
                    Text(MoteStrings.refreshQR).frame(maxWidth: .infinity, minHeight: 52)
                }
            }
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(HostStyle.blue)
            .disabled(state.generatingTicket)
        }
        .padding(.top, 10)
        .background(HostStyle.card, in: RoundedRectangle(cornerRadius: 15))
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 0) {
                permission("macwindow", MoteStrings.screenRecording, state.screenRecordingGranted, state.requestScreenRecording)
                HostDivider().padding(.leading, 40)
                permission("hand.raised", MoteStrings.accessibility, state.accessibilityGranted, state.requestAccessibility)
            }
            .background(HostStyle.card, in: RoundedRectangle(cornerRadius: 15))
            Text(MoteStrings.permissionNote)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(HostStyle.secondary)
                .padding(.horizontal, 5)
                .frame(minHeight: 28, alignment: .bottomLeading)
        }
    }

    private func permission(_ icon: String, _ title: String, _ granted: Bool, _ request: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(HostStyle.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(title).font(.system(size: 14, weight: .semibold))
            Spacer(minLength: 3)
            HostPermission(granted: granted, request: request)
        }
        .padding(.horizontal, 13)
        .frame(height: 51)
        .accessibilityElement(children: .contain)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            HostDivider().padding(.horizontal, 5).padding(.bottom, 4)
            Button {
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            } label: {
                menuRow("slider.horizontal.3", MoteStrings.settings, "⌘ ,")
            }
            .keyboardShortcut(",", modifiers: .command)
            Button {
                state.shutdown()
                NSApplication.shared.terminate(nil)
            } label: {
                menuRow("rectangle.portrait.and.arrow.right", MoteStrings.quitMote, "⌘ Q")
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .padding(.bottom, 8)
    }

    private func menuRow(_ icon: String, _ title: String, _ shortcut: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(HostStyle.secondary)
                .frame(width: 17)
                .accessibilityHidden(true)
            Text(title).font(.system(size: 13.5, weight: .semibold))
            Spacer()
            Text(shortcut)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(HostStyle.secondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 8)
        .frame(height: 36)
    }
}

// Settings can retain its SwiftUI content when the native window closes.
// Observe only this window, never a curtain, popover or another app's window.
private struct SettingsWindowClose: NSViewRepresentable {
    let onClose: () -> Void

    final class Observer: NSView {
        var onClose: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(closing(_:)),
                    name: NSWindow.willCloseNotification, object: window)
            }
        }

        @objc private func closing(_ notification: Notification) { onClose?() }
    }

    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) { view.onClose = onClose }
}

struct HostSettingsView: View {
    @ObservedObject var state: HostAppState
    @State private var tab = Tab.general
    @State private var detailsVisible = false
    @State private var pendingAction: PendingAction?
    @State private var deviceError: String?

    private struct PendingAction {
        let peer: FfiTrustedPeer
        let action: HostDeviceAction
    }

    private enum Tab: CaseIterable {
        case general, network, devices

        var title: String {
            switch self {
            case .general: MoteStrings.tabGeneral
            case .network: MoteStrings.tabNetwork
            case .devices: MoteStrings.tabDevices
            }
        }

        var symbol: String {
            switch self {
            case .general: "slider.horizontal.3"
            case .network: "globe"
            case .devices: "iphone"
            }
        }
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                header
                ScrollView {
                    Group {
                        switch tab {
                        case .general: general
                        case .network: network
                        case .devices: devices
                        }
                    }
                    .padding(.horizontal, 30)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(tab)
                .scrollBounceBehavior(.basedOnSize)
            }
            .disabled(pendingAction != nil)
            .accessibilityHidden(pendingAction != nil)

            if let pendingAction {
                HostStyle.text.opacity(0.17)
                    .contentShape(Rectangle())
                    .onTapGesture { self.pendingAction = nil }
                    .accessibilityHidden(true)
                confirmation(for: pendingAction)
            }
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(HostStyle.text)
        .buttonStyle(HostButtonStyle())
        .frame(width: 610, height: 522)
        // Settings may retain a native title bar. Only the background can extend under it.
        .background(HostStyle.settings.ignoresSafeArea(.container))
        .task(id: tab) {
            switch tab {
            case .devices:
                state.refreshTrustedPeers()
            case .network, .general:
                while !Task.isCancelled {
                    if tab == .network { state.refreshIdleNetwork() }
                    else { state.refreshPermissions() }
                    try? await Task.sleep(for: .milliseconds(1500))
                }
            }
        }
        .background(SettingsWindowClose(onClose: discardSettings))
        .onDisappear(perform: discardSettings)
    }

    private func discardSettings() {
        pendingAction = nil
        deviceError = nil
        state.discardRelayDraft()
    }

    private var header: some View {
        HStack(spacing: 11) {
            ForEach(Tab.allCases, id: \.self) { item in
                let selected = tab == item
                Button {
                    tab = item
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 20, weight: .medium))
                            .frame(height: 24)
                            .accessibilityHidden(true)
                        Text(item.title).font(.system(size: 12.5, weight: .semibold))
                    }
                    .frame(width: 65, height: 60)
                    .foregroundStyle(selected ? HostStyle.blue : HostStyle.secondary)
                    .background(selected ? HostStyle.selectedTab : .clear, in: RoundedRectangle(cornerRadius: 15))
                }
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .frame(maxWidth: .infinity, minHeight: 78)
        .background(HostStyle.toolbar)
        .overlay(alignment: .bottom) { HostDivider() }
        .accessibilityElement(children: .contain)
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 14, weight: .bold))
            .frame(height: 20)
            .padding(.leading, 3)
            .padding(.bottom, 11)
            .accessibilityAddTraits(.isHeader)
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.horizontal, 17)
        .frame(maxWidth: .infinity)
        .background(HostStyle.card, in: RoundedRectangle(cornerRadius: 13))
    }

    private func row<Content: View>(_ title: String, @ViewBuilder value: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .layoutPriority(1)
            Spacer(minLength: 4)
            value()
                .multilineTextAlignment(.trailing)
        }
        .frame(minHeight: 52)
    }

    private func valueRow(_ title: String, _ value: String) -> some View {
        row(title) {
            Text(value)
                .foregroundStyle(HostStyle.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .help(value)
        }
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(HostStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: 20, alignment: .leading)
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading(MoteStrings.sectionThisMac)
            card {
                valueRow(MoteStrings.hostName, state.hostDisplayName)
                HostDivider()
                row(MoteStrings.keepAwake) {
                    Toggle(MoteStrings.keepAwake, isOn: Binding(
                        get: { state.preventSleepWhenConnected },
                        set: state.setPreventSleep
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(HostStyle.switchOn)
                    .controlSize(.large)
                    .help(MoteStrings.keepAwakeDesc)
                }
                HostDivider()
                valueRow(MoteStrings.windowRestore, MoteStrings.windowRestoreDesc)
            }
            note(MoteStrings.windowRestoreNote)
                .padding(.horizontal, 10)
                .padding(.top, 11)
                .padding(.bottom, 23)
            heading(MoteStrings.sectionPermissions)
            card {
                row(MoteStrings.screenRecording) {
                    HostPermission(granted: state.screenRecordingGranted, request: state.requestScreenRecording)
                }
                HostDivider()
                row(MoteStrings.accessibility) {
                    HostPermission(granted: state.accessibilityGranted, request: state.requestAccessibility)
                }
            }
        }
        .padding(.top, 26)
    }

    private var network: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading(MoteStrings.liveConnection)
            card {
                Button {
                    detailsVisible.toggle()
                } label: {
                    row(MoteStrings.selectedPath) {
                        HStack(spacing: 6) {
                            Image(systemName: detailsVisible ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .accessibilityHidden(true)
                            Text(state.isConnected ? state.localizedPathLabel : state.statusSummary)
                                .lineLimit(2)
                        }
                        .foregroundStyle(HostStyle.secondary)
                    }
                }
                .help(MoteStrings.sectionIdentity)
                .accessibilityHint(MoteStrings.sectionIdentity)
                HostDivider()
                valueRow(MoteStrings.systemNetwork, state.systemNetworkLabel)
                if detailsVisible { details }
            }
            heading(MoteStrings.sectionCustomRelay).padding(.top, 24)
            card {
                row(MoteStrings.relayMode) { policySelector }
                    .frame(height: 57)
                HostDivider()
                if state.relayDraft.mode != .builtIn {
                    TextField(MoteStrings.relayURLPlaceholder, text: $state.relayDraft.urls, axis: .vertical)
                        .lineLimit(2...5)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13, design: .monospaced))
                        .autocorrectionDisabled()
                        .padding(.top, 14)
                }
                VStack(alignment: .leading, spacing: 5) {
                    note(relayNote)
                    note(MoteStrings.reconnectNote)
                }
                .padding(.vertical, 17)
            }
            .disabled(state.restarting)
            HStack(spacing: 10) {
                if let error = state.relayError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(HostStyle.warning)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let saved = state.relaySavedBanner {
                    Label(saved, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(HostStyle.green)
                }
                Spacer(minLength: 0)
                Button(action: state.applyRelay) {
                    Text(state.restarting ? MoteStrings.starting :
                            state.relayChanged || state.isRunning ? MoteStrings.applyAndRestart : MoteStrings.retryTransport)
                        .font(.system(size: 13.5, weight: .semibold))
                        .padding(.horizontal, 16)
                        .frame(minWidth: 120, minHeight: 36)
                        .foregroundStyle(.white)
                        .background(HostStyle.primaryButton, in: RoundedRectangle(cornerRadius: 10))
                }
                .disabled(!state.canStartRelay)
                .opacity(state.canStartRelay ? 1 : 0.48)
                .fixedSize()
            }
            .font(.system(size: 12.5, weight: .medium))
            .padding(.top, 23)
        }
        .padding(.top, 22)
    }

    @ViewBuilder private var details: some View {
        let network = state.telemetry.network
        HostDivider()
        valueRow(MoteStrings.relayConnection, !state.isRunning ? "—" :
            network.relayOnline ? MoteStrings.connected : MoteStrings.t("未连接", "Offline"))
        if state.isConnected {
            HostDivider()
            valueRow(MoteStrings.quicRTT, network.quicRTT.map { "\($0) ms" } ?? "—")
            if network.transport != .negotiating {
                HostDivider()
                valueRow(MoteStrings.routeRevision, network.routeRevision == 0 ? "—" : String(network.routeRevision))
                HostDivider()
                valueRow(MoteStrings.packetCounts, "\(network.sentPackets) / \(network.receivedPackets)")
            }
        }
        HostDivider()
        row(MoteStrings.endpointID) {
            HStack(spacing: 12) {
                Text(state.endpointID.isEmpty ? "—" : "\(state.endpointID.prefix(20))…")
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(HostStyle.secondary)
                Button(state.copiedEndpoint ? MoteStrings.copied : MoteStrings.copy, action: state.copyEndpointID)
                    .foregroundStyle(HostStyle.blue)
                    .disabled(state.endpointID.isEmpty)
            }
        }
        HostDivider()
        valueRow(MoteStrings.transportMode, MoteStrings.transportValue)
    }

    private var relayNote: String {
        switch state.relayDraft.mode {
        case .builtIn: MoteStrings.relayFooter
        case .publicFallback: MoteStrings.fallbackHelp
        case .privateOnly: MoteStrings.privateHelp
        }
    }

    private var policySelector: some View {
        HStack(spacing: 2) {
            segment(.builtIn, MoteStrings.builtIn)
            segment(.publicFallback, MoteStrings.publicFallback)
            segment(.privateOnly, MoteStrings.privateOnly)
        }
        .padding(2)
        .frame(width: 366)
        .background(HostStyle.segments, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(MoteStrings.relayMode)
    }

    private func segment(_ mode: HostRelaySettings.Mode, _ name: String) -> some View {
        let selected = state.relayDraft.mode == mode
        return Button {
            state.relayDraft.mode = mode
        } label: {
            Text(name)
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 29)
                .foregroundStyle(selected ? HostStyle.text : HostStyle.secondary)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(HostStyle.card)
                            .shadow(color: .black.opacity(0.06), radius: 2, y: 1)
                    }
                }
        }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var devices: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading(MoteStrings.sectionPairedDevices).padding(.bottom, 3)
            card {
                if state.trustedPeers.isEmpty {
                    ContentUnavailableView(
                        MoteStrings.noPairedTitle,
                        systemImage: "iphone.slash",
                        description: Text(MoteStrings.noPairedDesc)
                    )
                    .padding(.vertical, 16)
                } else {
                    ForEach(state.trustedPeers, id: \.endpointId) { peer in
                        if peer.endpointId != state.trustedPeers.first?.endpointId {
                            HostDivider()
                        }
                        deviceRow(peer)
                    }
                }
            }
            if let error = deviceError ?? state.hostError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(HostStyle.warning)
                    .padding(.top, 14)
            }
            if !state.trustedPeers.isEmpty {
                note(MoteStrings.revokeHint)
                    .padding(.horizontal, 7)
                    .padding(.top, 16)
            }
        }
        .padding(.top, 30)
    }

    private func deviceRow(_ peer: FfiTrustedPeer) -> some View {
        let online = state.telemetry.connectedPeerID == peer.endpointId
        let name = peer.deviceName
        let duplicate = state.trustedPeers.contains { $0.deviceName == name && $0.endpointId != peer.endpointId }
        let date = Date(timeIntervalSince1970: TimeInterval(peer.pairedAtUnix))
        let info = peer.endpointId + (peer.pairedAtUnix > 0 ? "\n\(date.formatted(date: .abbreviated, time: .shortened))" : "")
        return HStack(spacing: 12) {
            Image(systemName: name.lowercased().contains("ipad") ? "ipad" : "iphone")
                .font(.system(size: 23, weight: .medium))
                .frame(width: 30)
                .foregroundStyle(HostStyle.blue)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(name)
                    .font(.system(size: 15.5, weight: .bold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text((online ? MoteStrings.connected : MoteStrings.t("已配对", "Paired"))
                     + (duplicate ? " · \(peer.endpointId.prefix(12))…" : ""))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(online ? HostStyle.green : HostStyle.secondary)
            }
            .help(info)
            .accessibilityHint(info)
            Spacer(minLength: 6)
            if online {
                Button {
                    prompt(peer, revoke: false)
                } label: {
                    Text(MoteStrings.disconnect)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(HostStyle.blue)
                        .frame(width: 90, height: 32)
                        .background(HostStyle.blueFill, in: RoundedRectangle(cornerRadius: 10))
                }
                .accessibilityLabel(MoteStrings.disconnectPrompt(name))
            }
            Button(role: .destructive) {
                prompt(peer, revoke: true)
            } label: {
                Text(MoteStrings.revoke)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(HostStyle.red)
                    .frame(width: 90, height: 32)
                    .background(HostStyle.redFill, in: RoundedRectangle(cornerRadius: 10))
            }
            .accessibilityLabel(MoteStrings.revokePrompt(name))
        }
        .padding(.trailing, 3)
        .frame(minHeight: 76)
    }

    private func prompt(_ peer: FfiTrustedPeer, revoke: Bool) {
        deviceError = nil
        let session = peer.endpointId == state.telemetry.connectedPeerID ? state.telemetry.sessionID : nil
        pendingAction = PendingAction(peer: peer, action: HostDeviceAction(
            peerID: peer.endpointId, sessionID: session, revoke: revoke))
    }

    private func confirmation(for item: PendingAction) -> some View {
        let peer = item.peer
        let revoke = item.action.revoke
        let online = item.action.sessionID != nil
        return VStack(spacing: 0) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 27, weight: .medium))
                .foregroundStyle(HostStyle.red)
                .frame(height: 31)
                .accessibilityHidden(true)
            Text(revoke ? MoteStrings.revokePrompt(peer.deviceName) : MoteStrings.disconnectPrompt(peer.deviceName))
                .font(.system(size: 17, weight: .bold))
                .lineLimit(2)
                .truncationMode(.middle)
                .padding(.top, 19)
                .accessibilityAddTraits(.isHeader)
            if state.trustedPeers.contains(where: { $0.endpointId != peer.endpointId && $0.deviceName == peer.deviceName }) {
                Text(peer.endpointId.prefix(12) + "…")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(HostStyle.secondary)
                    .padding(.top, 5)
            }
            Text(!revoke ? MoteStrings.disconnectNote : online ? MoteStrings.revokeOnlineNote : MoteStrings.revokeNote)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(HostStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 15)
            HStack(spacing: 14) {
                Button {
                    pendingAction = nil
                } label: {
                    Text(MoteStrings.cancel)
                        .frame(maxWidth: .infinity, minHeight: 45)
                        .background(HostStyle.menu, in: RoundedRectangle(cornerRadius: 13))
                }
                .keyboardShortcut(.cancelAction)
                Button(role: .destructive) {
                    deviceError = state.manageDevice(item.action, peer: peer)
                    pendingAction = nil
                } label: {
                    Text(!revoke ? MoteStrings.disconnect : online ? MoteStrings.revokeAndDisconnect : MoteStrings.revoke)
                        .frame(maxWidth: .infinity, minHeight: 45)
                        .foregroundStyle(.white)
                        .background(HostStyle.destructiveButton, in: RoundedRectangle(cornerRadius: 13))
                }
            }
            .font(.system(size: 15, weight: .bold))
            .padding(.top, 31)
        }
        .multilineTextAlignment(.center)
        .padding(20)
        .frame(width: 346)
        .frame(minHeight: 224)
        .background(HostStyle.card, in: RoundedRectangle(cornerRadius: 21))
        .shadow(color: .black.opacity(0.09), radius: 6, y: 3)
        .offset(y: -10)
        .accessibilityElement(children: .contain)
    }
}

@main
struct MoteHostApp: App {
    @StateObject private var state = HostAppState()

    init() {
        if CommandLine.arguments.contains("--probe") {
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                let decomposer = WindowDecomposer()
                let reports = await decomposer.probeAllOpenWindowsHybrid()
                var lines: [String] = ["=== Mote Window Decomposer v2 (Deep AX + 2D XY-Cut + Vision Cut Guard + Option B Rail/Sub-Pane) Probe ==="]
                lines.append("AXIsProcessTrusted: \(AXIsProcessTrusted())")
                lines.append("Windows probed: \(reports.count)\n")
                for r in reports {
                    lines.append("[\(r.appName)] \"\(r.title)\" (\(Int(r.windowFrame.width))x\(Int(r.windowFrame.height))) | strategy=\(r.strategyUsed) | rejectedNoise=\(r.rejectedNoiseCount) | nodes=\(r.axTreeNodeCount) | electron=\(r.electronActivated) | topBar=\(Int(r.topBarHeight))pt | \(String(format: "%.1fms", r.elapsedMs))")
                    if !r.menuBarTitles.isEmpty {
                        lines.append("  Menus (\(r.menuBarTitles.count)): \(r.menuBarTitles.joined(separator: ", "))")
                    }
                    if !r.railActions.isEmpty {
                        let railStr = r.railActions.prefix(8).map { "[\($0.group)] \($0.isSelected ? "*" : "")\($0.title)" }.joined(separator: " | ")
                        lines.append("  Native Rail/Tabs (\(r.railActions.count)): \(railStr)")
                    }
                    for (idx, reg) in r.regions.enumerated() {
                        let lbl = String(reg.label.prefix(24))
                        let x0 = String(format: "%.2f", reg.normRect.minX)
                        let x1 = String(format: "%.2f", reg.normRect.maxX)
                        let y0 = String(format: "%.2f", reg.normRect.minY)
                        let y1 = String(format: "%.2f", reg.normRect.maxY)
                        let parentTag = reg.parentIndex >= 0 ? " parent=#\(reg.parentIndex)" : ""
                        lines.append("  #\(idx) [\(reg.role.rawValue)\(parentTag)] \"\(lbl)\" rect=(\(Int(reg.rect.minX)),\(Int(reg.rect.minY)) \(Int(reg.rect.width))x\(Int(reg.rect.height))) norm=(\(x0)..\(x1), \(y0)..\(y1)) <\(reg.axRole)/\(reg.axSubrole)>")
                    }
                    lines.append("")
                }
                let output = lines.joined(separator: "\n")
                try? output.write(toFile: "/tmp/mote_decomposer_probe.txt", atomically: true, encoding: .utf8)
                sem.signal()
            }
            sem.wait()
            exit(0)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(state: state)
        } label: {
            if state.telemetry.curtainEnabled {
                Image(systemName: "eye.slash.fill")
                    .accessibilityLabel(Text("Mote · " + MoteStrings.privacyCurtain))
            } else if let mark = NSImage(named: state.isConnected ? "MoteMenuTemplate" : "MoteIdleTemplate") {
                Image(nsImage: mark)
                    .renderingMode(.template)
                    .accessibilityLabel(Text("Mote · " + state.statusSummary))
            } else {
                // Direct Swift builds can run without the packaged resources.
                Image(systemName: state.isConnected ? "iphone.radiowaves.left.and.right" : "macbook.and.iphone")
                    .accessibilityLabel(Text("Mote"))
            }
        }
        .menuBarExtraStyle(.window)

        Settings {
            HostSettingsView(state: state)
        }
        .windowResizability(.contentSize)
    }
}
