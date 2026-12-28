import SwiftUI
import UIKit
import UniformTypeIdentifiers

#if os(iOS)
private struct Composition {
    let revision: UInt64
    let cancel: @MainActor () -> Void
}

/// The UIKit field owns marked text. Only confirmed edits cross the connection.
public struct NativeInputBar: View {
    @ObservedObject var session: MoteClientSession
    @State private var composition: Composition?

    public init(session: MoteClientSession) {
        self.session = session
    }

    public var body: some View {
        let secure = session.focusInput.isSecure
        let search = session.focusInput.role == "AXSearchField"
        let revision = session.inputTargetRevision
        VStack(spacing: 0) {
            if !secure && !session.awaitingInputTarget, let composition, composition.revision == revision {
                HStack(spacing: 9) {
                    Image(systemName: "lock")
                    Text(L10n.t("选词后可以切换窗口", "Finish composing to switch windows"))
                    Spacer(minLength: 2)
                    Button(L10n.t("取消选词", "Cancel composition")) { composition.cancel() }
                        .frame(minHeight: 46)
                        .accessibilityHint(L10n.t("只清除手机上未确认的输入", "Discard only unconfirmed text on this phone"))
                }
                .font(.footnote.weight(.semibold)).foregroundStyle(MoteUI.teal)
                .padding(.horizontal, 18).background(MoteUI.mint)
            }

            HStack(spacing: 5) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        if secure {
                            Image(systemName: "lock.fill").foregroundStyle(MoteUI.teal)
                                .accessibilityLabel(L10n.t("安全输入", "Secure input"))
                        }
                        keyChip("Esc", keyCode: 53)
                        keyChip("Tab", keyCode: 48)
                        Menu {
                            keyChip("⌘A", keyCode: 0, mods: 1)
                            if !secure { keyChip("⌘C", keyCode: 8, mods: 1) }
                            keyChip("⌘V", keyCode: 9, mods: 1)
                            if !secure { keyChip("⌘Z", keyCode: 6, mods: 1) }
                        } label: { keyLabel("⌘") }
                        .accessibilityLabel(L10n.t("Command 快捷键", "Command shortcuts"))
                        Menu {
                            keyChip("⌥←", keyCode: 123, mods: 4)
                            keyChip("⌥→", keyCode: 124, mods: 4)
                            keyChip("⌥↑", keyCode: 126, mods: 4)
                            keyChip("⌥↓", keyCode: 125, mods: 4)
                        } label: { keyLabel("⌥") }
                        .accessibilityLabel(L10n.t("Option 快捷键", "Option shortcuts"))
                        keyChip("←", keyCode: 123)
                        keyChip("→", keyCode: 124)
                        PasteButton(supportedContentTypes: secure ? [.plainText] : [.image, .plainText]) { providers in
                            handleZeroPromptPaste(providers: providers, revision: revision, secure: secure)
                        }
                        .tint(MoteUI.blue).frame(minHeight: 44)
                        keyChip("↑", keyCode: 126)
                        keyChip("↓", keyCode: 125)
                        if !secure && !search { keyChip("⇧↩", keyCode: 36, mods: 2) }
                        if !secure { keyChip("⌃C", keyCode: 8, mods: 8) }
                    }
                }
                .disabled(session.awaitingInputTarget || composition?.revision == revision || !session.canSendCanvasInput)

                Button {
                    guard session.inputTargetRevision == revision, session.allowLeavingInput() else { return }
                    MoteHaptics.soft()
                    session.isInputBarPresented = false
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 15, weight: .medium)).foregroundStyle(MoteUI.teal)
                        .frame(width: 50, height: 44)
                        .background(MoteUI.mint, in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(MoteTactileButtonStyle(pressedScale: 0.92))
                .accessibilityLabel(L10n.t("收起键盘", "Hide keyboard"))
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background {
                DirectMacKeyboardBridge(session: session, revision: revision, secure: secure,
                                        search: search, composition: $composition)
                    .accessibilityHidden(true).frame(width: 1, height: 1)
                    .opacity(0.01).allowsHitTesting(false)
            }
        }
        .onChange(of: revision) { if composition?.revision != revision { composition = nil } }
        .onChange(of: secure) { composition = nil }
        .background(MoteUI.surface)
    }

    private func keyLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: title.count == 1 ? 19 : 15, weight: .semibold))
            .foregroundStyle(MoteUI.ink)
            .containerRelativeFrame(.horizontal, count: 6, spacing: 5)
            .frame(minWidth: 44, minHeight: 44)
            .background(MoteUI.background, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
    }

    private func handleZeroPromptPaste(providers: [NSItemProvider], revision: UInt64, secure: Bool) {
        guard session.isInputBarPresented, !session.awaitingInputTarget, session.inputTargetRevision == revision,
              session.focusInput.isSecure == secure, session.allowLeavingInput() else { return }
        MoteHaptics.soft()
        guard let provider = providers.first else { return }
        if !secure && provider.canLoadObject(ofClass: UIImage.self) {
            _ = provider.loadObject(ofClass: UIImage.self) { obj, _ in
                if let img = obj as? UIImage {
                    Task { @MainActor in
                        guard session.isInputBarPresented, !session.awaitingInputTarget,
                              session.inputTargetRevision == revision,
                              !session.focusInput.isSecure, session.allowLeavingInput() else { return }
                        session.pushClipboardImageToMac(img)
                    }
                }
            }
        } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                let text: String?
                if let s = item as? String {
                    text = s
                } else if let d = item as? Data {
                    text = String(data: d, encoding: .utf8)
                } else {
                    text = nil
                }
                if let text, !text.isEmpty {
                    Task { @MainActor in
                        guard session.isInputBarPresented, !session.awaitingInputTarget,
                              session.inputTargetRevision == revision,
                              session.focusInput.isSecure == secure, text.utf8.count <= 2_000_000,
                              session.allowLeavingInput() else { return }
                        // Passwords never enter Mac clipboard history or synthesize Return.
                        if secure {
                            guard !text.contains(where: \.isNewline) else { return }
                            session.commitText(text)
                        } else {
                            session.pushClipboardTextToMac(text, alsoCommitToFocusedInput: true)
                        }
                    }
                }
            }
        }
    }

    private func keyChip(_ title: String, keyCode: UInt32, mods: UInt32 = 0) -> some View {
        let revision = session.inputTargetRevision
        return Button {
            guard session.isInputBarPresented, session.canSendCanvasInput, revision == session.inputTargetRevision, !session.awaitingInputTarget,
                  session.allowLeavingInput() else { return }
            MoteHaptics.soft()
            session.sendKeyCombo(keyCode: keyCode, modifiers: mods, haptic: false)
        } label: {
            keyLabel(title)
        }
        .buttonStyle(MoteTactileButtonStyle(pressedScale: 0.92))
    }
}

// MARK: - Direct-to-Mac UIKit IME & Keystroke Bridge

private struct DirectMacKeyboardBridge: UIViewRepresentable {
    let session: MoteClientSession
    let revision: UInt64
    let secure: Bool
    let search: Bool
    @Binding var composition: Composition?

    func makeUIView(context: Context) -> DirectMacTextField {
        let tf = DirectMacTextField()
        let coordinator = context.coordinator
        tf.delegate = coordinator
        tf.autocorrectionType = .no
        tf.autocapitalizationType = .none
        tf.spellCheckingType = .no
        tf.smartQuotesType = .no
        tf.smartDashesType = .no
        tf.smartInsertDeleteType = .no
        tf.tintColor = .clear
        tf.textColor = .clear
        tf.backgroundColor = .clear
        tf.onKey = { [weak coordinator] in coordinator?.sendKey($0, modifiers: $1) }
        tf.onAttach = { [weak coordinator, weak tf] in
            if let tf { coordinator?.requestKeyboard(tf) }
        }
        tf.onUnmark = { [weak coordinator, weak tf] in
            if let tf { coordinator?.scheduleSettlement(tf) }
        }
        tf.onBeginMark = { [weak coordinator] in coordinator?.beginMark() }
        tf.onMarkChange = { [weak coordinator, weak tf] in
            if let tf { coordinator?.textDidChange(tf) }
        }
        tf.addTarget(coordinator, action: #selector(Coordinator.textDidChange(_:)), for: .editingChanged)
        coordinator.retarget(tf, bridge: self)
        return tf
    }

    func updateUIView(_ tf: DirectMacTextField, context: Context) {
        let previous = context.coordinator.bridge
        if previous.revision != revision || previous.secure != secure {
            context.coordinator.retarget(tf, bridge: self)
        } else if previous.search != search {
            context.coordinator.updateSearch(tf, bridge: self)
        }
    }

    static func dismantleUIView(_ tf: DirectMacTextField, coordinator: Coordinator) {
        coordinator.deactivate(tf)
        tf.resignFirstResponder()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor
    final class Coordinator: NSObject, UITextFieldDelegate {
        private(set) var bridge: DirectMacKeyboardBridge
        private var input = DirectTextEdit()
        private var active = false

        init(_ bridge: DirectMacKeyboardBridge) { self.bridge = bridge }

        private var current: Bool {
            active && bridge.session.isInputBarPresented &&
            bridge.session.inputTargetRevision == bridge.revision &&
            bridge.session.focusInput.isSecure == bridge.secure
        }

        func deactivate(_ tf: DirectMacTextField) {
            active = false
            if input.busy { bridge.session.setComposing(false, revision: bridge.revision) }
            input.reset()
            tf.unmarkText()
            tf.text = nil
        }

        // A delayed AXSearchField response only updates the Return label.
        // Do not drop an IME candidate for the same tap.
        func updateSearch(_ tf: DirectMacTextField, bridge: DirectMacKeyboardBridge) {
            self.bridge = bridge
            guard !input.busy, tf.returnKeyType != (bridge.search ? .search : .default) else { return }
            tf.returnKeyType = bridge.search ? .search : .default
            if tf.isFirstResponder { tf.reloadInputViews() }
        }

        func retarget(_ tf: DirectMacTextField, bridge: DirectMacKeyboardBridge) {
            deactivate(tf)
            self.bridge = bridge
            tf.isSecureTextEntry = bridge.secure
            tf.returnKeyType = bridge.search ? .search : .default
            tf.resetToSentinel()
            active = true
            if tf.isFirstResponder {
                tf.reloadInputViews()
            } else if tf.window != nil {
                requestKeyboard(tf)
            }
        }

        func requestKeyboard(_ tf: DirectMacTextField) {
            DispatchQueue.main.async { [weak self, weak tf] in
                guard self?.current == true, let tf, tf.window != nil, !tf.isFirstResponder else { return }
                tf.becomeFirstResponder()
            }
        }

        func sendKey(_ code: UInt32, modifiers: UInt32 = 0) {
            guard current, !input.busy else { return }
            bridge.session.sendKeyCombo(keyCode: code, modifiers: modifiers, haptic: false)
        }

        @objc func textDidChange(_ tf: DirectMacTextField) { consume(tf, settled: false) }

        func beginMark() {
            guard current else { return }
            input.beginMark()
            bridge.session.setComposing(true, revision: bridge.revision)
        }

        private func discard(_ tf: DirectMacTextField, generation: UInt64) {
            guard current, input.busy, input.generation == generation else { return }
            // Unmarking may synchronously trigger editingChanged. Suppress it
            // and revoke any pending settlement before touching the field.
            deactivate(tf)
            tf.resetToSentinel()
            bridge.composition = nil
            active = true
            updateSearch(tf, bridge: bridge)
        }

        func scheduleSettlement(_ tf: DirectMacTextField) {
            guard current, let target = input.beginSettlement() else { return }
            bridge.session.setComposing(true, revision: bridge.revision)
            DispatchQueue.main.async { [weak self, weak tf] in
                guard let self, let tf, target == self.input.generation else { return }
                self.consume(tf, settled: true)
            }
        }

        private func consume(_ tf: DirectMacTextField, settled: Bool) {
            guard current else { return }
            let marked = tf.markedTextRange.flatMap { $0.isEmpty ? nil : tf.text(in: $0) }
            let conceal = bridge.secure || bridge.session.awaitingInputTarget
            switch input.change(raw: tf.text ?? "", marked: marked, secure: conceal, settled: settled) {
            case .preview:
                bridge.session.setComposing(true, revision: bridge.revision)
                let generation = input.generation
                bridge.composition = Composition(revision: bridge.revision) { [weak self, weak tf] in
                    if let tf { self?.discard(tf, generation: generation) }
                }
                return
            case .settle:
                scheduleSettlement(tf)
                return
            case .commit(let text):
                bridge.session.commitText(text)
            case .reset:
                break
            }
            bridge.session.setComposing(false, revision: bridge.revision)
            bridge.composition = nil
            if tf.text != DirectTextEdit.sentinel { tf.resetToSentinel() }
            updateSearch(tf, bridge: bridge)
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            guard current, let tf = textField as? DirectMacTextField else { return false }
            if tf.markedTextRange != nil || input.busy {
                // Let the IME decide whether a candidate was confirmed. Forcing
                // unmark here would turn unfinished Pinyin into committed text.
                scheduleSettlement(tf)
            } else {
                sendKey(36)
            }
            return false
        }
    }
}

private final class DirectMacTextField: UITextField {
    var onKey: ((UInt32, UInt32) -> Void)?
    var onUnmark: (() -> Void)?
    var onBeginMark: (() -> Void)?
    var onMarkChange: (() -> Void)?
    var onAttach: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onAttach?() }
    }

    func resetToSentinel() {
        text = DirectTextEdit.sentinel
        selectedTextRange = textRange(from: endOfDocument, to: endOfDocument)
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        let editing = markedTextRange != nil || markedText?.isEmpty == false
        if editing { onBeginMark?() }
        super.setMarkedText(markedText, selectedRange: selectedRange)
        if editing { onMarkChange?() }
    }

    override func unmarkText() {
        if markedTextRange != nil { onUnmark?() }
        super.unmarkText()
    }

    override func deleteBackward() {
        if markedTextRange != nil {
            super.deleteBackward()
            onMarkChange?()
        } else {
            onKey?(51, 0)
        }
    }

    // Reserve modifier shortcuts for the remote editor. UIKit keeps text,
    // dictation, unmodified Return, and all IME candidate navigation.
    private static let shortcuts: [(String, UIKeyModifierFlags, UInt32)] = [
        ("a", .command, 0), ("c", .command, 8), ("v", .command, 9), ("x", .command, 7),
        ("z", .command, 6), ("z", [.command, .shift], 6), ("c", .control, 8),
        ("\t", [], 48), ("\t", .shift, 48), ("\r", .shift, 36),
        (UIKeyCommand.inputEscape, [], 53), (UIKeyCommand.inputLeftArrow, [], 123),
        (UIKeyCommand.inputRightArrow, [], 124), (UIKeyCommand.inputDownArrow, [], 125),
        (UIKeyCommand.inputUpArrow, [], 126)
    ]

    override var keyCommands: [UIKeyCommand]? {
        guard markedTextRange == nil else { return super.keyCommands }
        return Self.shortcuts.compactMap { input, flags, _ in
            if isSecureTextEntry && (input == "c" || input == "x") { return nil }
            let key = UIKeyCommand(input: input, modifierFlags: flags, action: #selector(remoteKey(_:)))
            key.wantsPriorityOverSystemBehavior = true
            return key
        }
    }

    @objc private func remoteKey(_ key: UIKeyCommand) {
        guard markedTextRange == nil, let (_, flags, code) = Self.shortcuts.first(where: {
            $0.0 == key.input && $0.1 == key.modifierFlags
        }) else { return }
        var modifiers: UInt32 = 0
        if flags.contains(.command) { modifiers |= 1 }
        if flags.contains(.shift) { modifiers |= 2 }
        if flags.contains(.control) { modifiers |= 8 }
        onKey?(code, modifiers)
    }
}
#endif
