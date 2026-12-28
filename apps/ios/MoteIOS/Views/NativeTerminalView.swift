import SwiftUI

#if os(iOS)
private let terminalAccent = Color(red: 0.34, green: 0.90, blue: 0.81)
private let terminalForeground = Color(red: 0.86, green: 0.89, blue: 0.93)

public struct NativeTerminalView: View {
    @ObservedObject var session: MoteClientSession
    @State private var commandDraft = ""
    @State private var fontSize: CGFloat = 15
    @State private var showingTools = false
    @State private var followsOutput = true
    @FocusState private var isInputFocused: Bool
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    public init(session: MoteClientSession) {
        self.session = session
    }

    private var connected: Bool {
        guard case .connected = session.connectionState else { return false }
        return !session.verifyingRoute && session.selectedTab == .terminal
    }

    private var canSend: Bool { connected && session.isTerminalRunning }

    public var body: some View {
        VStack(spacing: 0) {
            header
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        TerminalOutput(
                            transcript: session.terminalTranscript,
                            running: session.isTerminalRunning,
                            fontSize: fontSize
                        )
                        .equatable()
                        if let status = session.terminalExitStatus {
                            Text(L10n.t("Shell 已退出（\(status)）", "Shell exited (\(status))"))
                                .font(.footnote.monospaced())
                                .foregroundStyle(terminalForeground)
                                .padding(.top, 16)
                        }
                        Color.clear.frame(height: 16).id("terminalEnd")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, isInputFocused || verticalSizeClass == .compact ? 12 : 60)
                    .background {
                        GeometryReader { geometry in
                            let viewport = geometry.bounds(of: .scrollView(axis: .vertical))
                            Color.clear.onChange(of: viewport) { old, new in
                                guard let old, let new, new.height > 0 else { return }
                                let remaining = geometry.size.height - new.maxY
                                if remaining < 8 || geometry.size.height <= new.height {
                                    followsOutput = true
                                } else if new.minY < old.minY && old.height == new.height {
                                    // Scrolling back moves the viewport up. Appending output
                                    // only changes the content size and mustn't cancel follow.
                                    followsOutput = false
                                }
                            }
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: session.terminalTranscript, initial: true) { _, text in
                    if text.isEmpty { followsOutput = true }
                    if followsOutput { proxy.scrollTo("terminalEnd", anchor: .bottom) }
                }
                .onChange(of: isInputFocused) { _, focused in
                    if focused && followsOutput { proxy.scrollTo("terminalEnd", anchor: .bottom) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !followsOutput {
                        Button {
                            followsOutput = true
                            proxy.scrollTo("terminalEnd", anchor: .bottom)
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.headline)
                                .foregroundStyle(terminalAccent)
                                .frame(width: 44, height: 44)
                                .background(MoteUI.command, in: Circle())
                        }
                        .accessibilityLabel(L10n.t("回到最新输出", "Jump to Latest Output"))
                        .padding(.trailing, 20)
                        .padding(.bottom, 8)
                    }
                }
            }
            if isInputFocused { controlKeys }
            commandField
                .padding(.horizontal, 20)
                .padding(.bottom, isInputFocused || verticalSizeClass == .compact ? 8 : 24)
                .disabled(!canSend)
        }
        .background(MoteUI.terminal.ignoresSafeArea())
        .onAppear { startIfNeeded() }
        .onChange(of: connected) { _, ready in
            if ready { startIfNeeded() } else { isInputFocused = false }
        }
        .onChange(of: session.isTerminalRunning) { _, running in
            if !running { isInputFocused = false }
        }
        .sheet(isPresented: $showingTools) {
            tools
                .presentationDetents([.height(390), .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(27)
                .presentationBackground(MoteUI.background)
                .preferredColorScheme(.light)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(L10n.tabTerminal)
                .font(.system(size: 30, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if !connected {
                ProgressView().tint(terminalAccent)
            } else if isInputFocused && session.rttMs > 0 {
                Text("\(session.rttMs) ms")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(terminalForeground)
            }
            Button {
                MoteHaptics.selection()
                isInputFocused = false
                showingTools = true
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 20, weight: .bold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(L10n.t("终端工具", "Terminal Tools"))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.top, verticalSizeClass == .compact ? 0 : 5)
    }

    private var commandField: some View {
        let placeholder = L10n.t("输入命令", "Enter command")
        return HStack(spacing: 4) {
            TextField(placeholder, text: $commandDraft,
                      prompt: Text(placeholder).foregroundStyle(Color(red: 0.68, green: 0.74, blue: 0.82)))
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.white)
                .tint(terminalAccent)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($isInputFocused)
                .submitLabel(.send)
                .onSubmit { sendCurrentCommand() }
                .frame(minHeight: 53)

            Button(action: sendCurrentCommand) {
                Image(systemName: "return")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(terminalAccent)
                    .frame(width: 50, height: 53)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MoteTactileButtonStyle(pressedScale: 0.9))
            .accessibilityLabel(L10n.t("发送回车", "Send Return"))
        }
        .padding(.leading, 17)
        .background(MoteUI.command, in: RoundedRectangle(cornerRadius: 16))
    }

    // Keep the full PTY key strip with the keyboard so the resting screen is all output.
    private var controlKeys: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    controlKey("⌃C", [0x03])
                    controlKey("Tab", [0x09])
                    controlKey("Esc", [0x1B])
                    controlKey("↑", [0x1B, 0x5B, 0x41])
                    controlKey("↓", [0x1B, 0x5B, 0x42])
                    controlKey("←", [0x1B, 0x5B, 0x44])
                    controlKey("→", [0x1B, 0x5B, 0x43])
                    controlKey("y↩", [0x79, 0x0D])
                    controlKey("⌃L", [0x0C])
                    controlKey("⌃D", [0x04])
                    controlKey("ls -la", Array("ls -la\r".utf8))
                    controlKey("git status", Array("git status\r".utf8))
                }
            }
            Button { isInputFocused = false } label: {
                Image(systemName: "keyboard.chevron.compact.down")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(L10n.t("收起键盘", "Hide Keyboard"))
        }
        .foregroundStyle(terminalForeground)
        .padding(.horizontal, 20)
        .padding(.bottom, 4)
    }

    private func controlKey(_ title: String, _ bytes: [UInt8]) -> some View {
        Button {
            guard canSend else { return }
            session.sendTerminalBytes(bytes)
        } label: {
            Text(title)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .padding(.horizontal, 10)
                .frame(minWidth: 38, minHeight: 34)
                .background(MoteUI.command, in: RoundedRectangle(cornerRadius: 9))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(MoteTactileButtonStyle(pressedScale: 0.92))
    }

    private var tools: some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack {
                    Text(L10n.t("终端工具", "Terminal Tools"))
                        .font(.title3.bold())
                        .foregroundStyle(MoteUI.ink)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { showingTools = false } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(MoteUI.secondary)
                            .frame(width: 32, height: 32)
                            .background(MoteUI.field, in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .padding(.trailing, -4)
                    .accessibilityLabel(L10n.t("关闭", "Close"))
                }
                VStack(spacing: 0) {
                    tool("plus", L10n.t("放大字体", "Larger Text"), enabled: fontSize < 19) { fontSize += 1 }
                    tool("minus", L10n.t("缩小字体", "Smaller Text"), enabled: fontSize > 10) { fontSize -= 1 }
                    tool("arrow.clockwise", L10n.t("重置字体", "Reset Text Size")) { fontSize = 15 }
                    tool("trash", L10n.t("清屏", "Clear Screen")) { session.clearTerminalTranscript() }
                    tool("terminal", L10n.t("重启 Shell", "Restart Shell"), enabled: connected, last: true) {
                        guard connected else { return }
                        session.clearTerminalTranscript()
                        session.startTerminal()
                    }
                }
                .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 18))
            }
            .padding(.horizontal, 20)
            .padding(.top, 29)
            .padding(.bottom, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func tool(_ icon: String, _ label: String, enabled: Bool = true, last: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button {
            MoteHaptics.selection()
            action()
            showingTools = false
        } label: {
            HStack(spacing: 0) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(MoteUI.teal)
                    .frame(width: 49)
                Text(label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(MoteUI.ink)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MoteUI.secondary.opacity(0.72))
                    .padding(.trailing, 17)
            }
            .frame(minHeight: 57)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                if !last { MoteUI.line.frame(height: 0.75).padding(.leading, 49) }
            }
        }
        .buttonStyle(MoteTactileButtonStyle())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }

    private func startIfNeeded() {
        guard connected, !session.isTerminalRunning, session.terminalTranscript.isEmpty,
              session.terminalExitStatus == nil else { return }
        session.startTerminal()
    }

    private func sendCurrentCommand() {
        guard canSend else { return }
        MoteHaptics.tap()
        session.sendTerminalText(commandDraft + "\r")
        commandDraft = ""
    }
}

/// Only the PTY output is styled. Draft commands are never echoed or retained locally.
private struct TerminalOutput: View, Equatable {
    let transcript: String
    let running: Bool
    let fontSize: CGFloat

    var body: some View {
        Text(styledOutput)
            .font(.system(size: fontSize, weight: .semibold, design: .monospaced))
            .lineSpacing(fontSize * 0.8)
            .foregroundStyle(terminalForeground)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var styledOutput: AttributedString {
        var output = AttributedString()
        var first = true
        for line in transcript.split(separator: "\n", omittingEmptySubsequences: false) {
            if !first { output.append(AttributedString("\n")) }
            first = false
            var row = AttributedString(String(line))
            // Login shells provide text, not prompt metadata. Tint common zsh/bash
            // prompts, leaving the original characters and spacing untouched.
            let prefix = String(line.prefix(120))
            if prefix.contains("% ") || prefix.contains("$ ") || prefix.contains("❯ ") {
                row.foregroundColor = terminalAccent
            }
            output.append(row)
        }
        if running {
            var cursor = AttributedString("▌")
            cursor.foregroundColor = terminalAccent
            output.append(cursor)
        }
        return output
    }
}
#endif
