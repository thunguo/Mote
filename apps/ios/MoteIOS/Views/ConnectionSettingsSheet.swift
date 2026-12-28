import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
struct MoteSettingsBar: View {
    let title: String
    var done = true
    let back: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: back) {
                Image(systemName: "chevron.backward").font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(L10n.t("返回", "Back"))
            .frame(width: 74, alignment: .leading)
            Text(title).font(.headline.bold())
                .foregroundStyle(MoteUI.ink)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
            Button(L10n.done, action: back)
                .font(.callout.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
                .frame(width: 74, alignment: .trailing)
                .opacity(done ? 1 : 0)
                .allowsHitTesting(done)
                .accessibilityHidden(!done)
        }
        .foregroundStyle(MoteUI.blue)
        .padding(.horizontal, 8)
        .frame(minHeight: 48)
    }
}

struct MoteSettingsGroup<Content: View>: View {
    let title: String
    var note: String = ""
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !title.isEmpty {
                Text(title).font(.subheadline.weight(.semibold))
                    .foregroundStyle(MoteUI.secondary)
                    .padding(.horizontal, 3)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 0) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 19))
            if !note.isEmpty {
                Text(note)
                    .font(.footnote)
                    .lineSpacing(5)
                    .foregroundStyle(MoteUI.secondary)
                    .padding(.horizontal, 5)
            }
        }
    }
}

public struct ConnectionSettingsSheet: View {
    @ObservedObject var session: MoteClientSession
    @Environment(\.dismiss) private var dismiss
    @State private var relay = RelaySettings()
    @State private var editingNetwork = false
    @State private var invalidRelay = false
    @State private var showDiagnostics = false

    public init(session: MoteClientSession) {
        self.session = session
    }

    private var canControl: Bool {
        if case .connected = session.connectionState { return !session.verifyingRoute }
        return false
    }

    private var relayTitle: String { L10n.t("网络与中继", "Network and relays") }

    public var body: some View {
        NavigationStack {
            Group {
                if session.isPairedConnectedShellVisible {
                    controls
                } else {
                    network
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $editingNetwork) {
                network.toolbar(.hidden, for: .navigationBar)
            }
        }
        .foregroundStyle(MoteUI.ink)
        .tint(MoteUI.blue)
        .fullScreenCover(isPresented: $showDiagnostics) {
            StreamDiagnosticsView(session: session)
        }
    }

    private var controls: some View {
        VStack(spacing: 0) {
            MoteSettingsBar(title: L10n.t("连接设置", "Connection settings")) { dismiss() }
            ScrollView {
                VStack(spacing: 24) {
                    Button { showDiagnostics = true } label: {
                        HStack(spacing: 14) {
                            Image("MoteLogo").resizable().frame(width: 50, height: 50)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 8) {
                                Text(session.connectedHostName).font(.headline.bold())
                                    .foregroundStyle(MoteUI.ink).lineLimit(2)
                                MoteRouteLabel(session: session)
                            }
                            Spacer(minLength: 4)
                        }
                        .multilineTextAlignment(.leading)
                        .padding(16).frame(minHeight: 94)
                        .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 19))
                    }
                    .buttonStyle(MoteTactileButtonStyle())
                    .accessibilityHint(L10n.t("查看性能诊断", "Show performance diagnostics"))

                    MoteSettingsGroup(title: L10n.t("远程控制", "Remote control"),
                                      note: L10n.t("幕布遮住 Mac 屏幕，手机仍可操作。按 ⌃⌥⌘ Esc 可在 Mac 上解除。",
                                                   "The curtain covers your Mac displays. Press ⌃⌥⌘ Esc on the Mac to release it.")) {
                        option(L10n.t("播放 Mac 声音", "Play Mac audio"), icon: "speaker.wave.2",
                               value: Binding(get: { session.audioEnabled }, set: { on in
                            if on != session.audioEnabled { session.toggleAudio() }
                        }))
                        divider
                        option(session.curtainPending ? L10n.t("等待 Mac 确认幕布", "Confirming curtain…") : L10n.privacyCurtain, icon: "eye.slash",
                               value: Binding(get: { session.curtainEnabled }, set: { on in
                            if on != session.curtainEnabled { session.toggleCurtain() }
                        }))
                        .disabled(session.curtainPending)
                    }
                    .disabled(!canControl)

                    MoteSettingsGroup(title: L10n.t("剪贴板", "Clipboard"),
                                      note: L10n.t("自动同步仅处理新复制的文字和图片。关闭后仍可手动粘贴。",
                                                   "Only new text and images sync. Manual paste stays available.")) {
                        option(L10n.t("自动同步", "Auto-sync"), icon: "doc.on.doc",
                               value: $session.clipboard.enabled)
                        if session.clipboard.enabled {
                            divider
                            option(L10n.t("返回 Mote 时发到 Mac", "Send to Mac on return"), icon: "arrow.up",
                                   value: $session.clipboard.phoneToMac)
                            divider
                            option(L10n.t("使用 Mote 时从 Mac 接收", "Receive from Mac while active"), icon: "arrow.down",
                                   value: $session.clipboard.macToPhone)
                        }
                        divider
                        HStack {
                            Text(L10n.t("粘贴到 Mac", "Paste to Mac"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(MoteUI.blue)
                            Spacer(minLength: 4)
                            PasteButton(supportedContentTypes: [.image, .plainText], payloadAction: handlePasteProviders)
                                .labelStyle(.iconOnly)
                                .controlSize(.small)
                                .buttonBorderShape(.capsule)
                                .accessibilityLabel(L10n.t("粘贴文字或图片到 Mac", "Paste text or an image to your Mac"))
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 53)
                    }
                    .disabled(!canControl)

                    MoteSettingsGroup(title: "") {
                        Button {
                            relay = RelaySettings()
                            invalidRelay = false
                            editingNetwork = true
                        } label: {
                            HStack(spacing: 12) {
                                settingTitle(relayTitle, icon: "globe")
                                Spacer(minLength: 4)
                                Text(modeName(relay.mode)).foregroundStyle(MoteUI.secondary)
                                Image(systemName: "chevron.forward")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(MoteUI.secondary)
                            }
                            .font(.subheadline)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .frame(minHeight: 53)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(MoteTactileButtonStyle())
                    }

                    Button(role: .destructive) {
                        dismiss()
                        session.disconnect()
                    } label: {
                        Text(L10n.t("断开与此 Mac 的连接", "Disconnect from this Mac"))
                            .foregroundStyle(Color.red)
                            .font(.callout.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(MoteTactileButtonStyle())
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 22)
            }
        }
        .background(MoteUI.background.ignoresSafeArea())
    }

    private var divider: some View {
        MoteUI.line.frame(height: 0.5).padding(.leading, 48)
    }

    private func settingTitle(_ title: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.body.weight(.medium)).foregroundStyle(MoteUI.blue)
                .frame(width: 20).accessibilityHidden(true)
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(MoteUI.ink)
        }
    }

    private func option(_ title: String, icon: String, value: Binding<Bool>) -> some View {
        Toggle(isOn: value) { settingTitle(title, icon: icon) }
            .tint(MoteUI.teal)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minHeight: 53)
    }

    private func handlePasteProviders(_ providers: [NSItemProvider]) {
        guard canControl, let provider = providers.first else { return }
        MoteHaptics.soft()
        if provider.canLoadObject(ofClass: UIImage.self) {
            _ = provider.loadObject(ofClass: UIImage.self) { obj, _ in
                guard let image = obj as? UIImage else { return }
                Task { @MainActor in
                    guard canControl else { return }
                    session.pushClipboardImageToMac(image)
                }
            }
        } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                let text = (item as? String) ?? (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
                guard let text, !text.isEmpty else { return }
                Task { @MainActor in
                    guard canControl else { return }
                    session.pushClipboardTextToMac(text, alsoCommitToFocusedInput: false)
                }
            }
        }
    }

    private func modeName(_ mode: RelaySettings.Mode) -> String {
        switch mode {
        case .automatic: L10n.t("默认", "Default")
        case .fallback: L10n.t("自定义与公共", "Custom and public")
        case .privateOnly: L10n.t("仅私有", "Private only")
        }
    }

    private var relayHelp: String {
        switch relay.mode {
        case .automatic:
            L10n.t("默认使用公共中继。仅私有模式保留 IP 直连，请先在手机和 Mac 两端配置兼容的中继地址。",
                   "Default uses public relays. Private only still allows direct IP. Set compatible relay URLs on both devices first.")
        case .fallback:
            L10n.t("多个地址用换行或逗号分隔。公共和自定义中继同时参与选择，可能先连接公共中继。",
                   "Separate URLs with newlines or commas. Both sets are eligible. A public relay may be selected first.")
        case .privateOnly:
            L10n.t("多个地址用换行或逗号分隔。仅使用所列中继和 IP 直连，关闭公共发现。请检查 Mac 的设置，地址失效后可能需要重新配对。",
                   "Separate URLs with newlines or commas. Only listed relays and direct IP are allowed. Public discovery is off. Check the Mac settings. Stale addresses may require pairing again.")
        }
    }

    private var network: some View {
        VStack(spacing: 0) {
            MoteSettingsBar(title: relayTitle, done: false) {
                if editingNetwork {
                    relay = RelaySettings()
                    editingNetwork = false
                } else {
                    dismiss()
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 36) {
                    MoteSettingsGroup(title: L10n.t("中继策略", "Relay policy"), note: relayHelp) {
                        ForEach(RelaySettings.Mode.allCases, id: \.rawValue) { mode in
                            if mode != .automatic { MoteUI.line.frame(height: 0.5).padding(.leading, 16) }
                            Button {
                                MoteHaptics.selection()
                                relay.mode = mode
                            } label: {
                                HStack {
                                    Text(modeName(mode))
                                    Spacer()
                                    if mode == relay.mode { Image(systemName: "checkmark") }
                                }
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(mode == relay.mode ? MoteUI.blue : MoteUI.ink)
                                .padding(.horizontal, 20)
                                .frame(minHeight: 55)
                                .contentShape(Rectangle())
                            }
                            .accessibilityAddTraits(mode == relay.mode ? .isSelected : [])
                            .buttonStyle(MoteTactileButtonStyle())
                        }
                    }
                    if relay.mode != .automatic {
                        MoteSettingsGroup(title: L10n.t("中继地址", "Relay URLs")) {
                            TextField("https://relay.example.com", text: $relay.urls, axis: .vertical)
                                .lineLimit(2...6)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.system(.subheadline, design: .monospaced))
                                .padding(16)
                                .accessibilityLabel(L10n.t("中继地址，换行或逗号分隔", "Relay URLs separated by newlines or commas"))
                            if invalidRelay {
                                Text(L10n.t("请检查每个中继地址。原设置已保留。",
                                            "Check each relay URL. Previous settings are unchanged."))
                                    .font(.footnote).foregroundStyle(Color.red).padding([.horizontal, .bottom], 16)
                            }
                        }
                    }
                    Button(action: saveRelay) {
                        Text(session.savedHosts.isEmpty && !session.isPairedConnectedShellVisible
                             ? L10n.t("保存", "Save") : L10n.t("保存并重新连接", "Save and reconnect"))
                            .font(.callout.bold())
                            .foregroundStyle(MoteUI.blue)
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .background(MoteUI.blueSoft, in: RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(MoteTactileButtonStyle())
                    .padding(.top, 20)
                }
                .padding(.horizontal, 20)
                .padding(.top, relay.mode == .automatic ? 56 : 24)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(MoteUI.background.ignoresSafeArea())
        .onChange(of: relay) { invalidRelay = false }
    }

    private func saveRelay() {
        do {
            _ = try makeRelayConfig(mode: relay.mode.rawValue, urls: relay.candidates)
            relay.save()
            session.reconnectWithFreshClient()
            dismiss()
        } catch {
            invalidRelay = true
        }
    }
}
#endif
