#if os(iOS)
import SwiftUI

struct WindowControlsSheet: View {
    @ObservedObject var session: MoteClientSession
    let zoom: CGFloat
    let fit: () -> Void
    let step: (CGFloat) -> Void
    let edit: () -> Void
    let diagnostics: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var canChange: Bool {
        session.canSendCanvasInput && session.layoutMeta?.popupView == false && !session.choosingCandidate
    }

    var body: some View {
        VStack(spacing: 0) {
            MoteSheetHeader(title: L10n.layoutControls)
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    section(L10n.t("手机视野", "Phone View"))
                    VStack(spacing: 0) {
                        row(L10n.t("恢复适配", "Fit to View"), "viewfinder", drill: true, action: fit)
                        if let meta = session.layoutMeta, meta.activeMode == WindowMemory.entireWindow,
                           !meta.popupView, meta.panes.indices.contains(session.activePaneIndex) {
                            divider
                            row(L10n.t("优先此栏清晰度", "Prioritize Pane Detail"), "scope", drill: true) {
                                session.requestPaneDetail()
                            }
                        }
                        if let meta = session.layoutMeta, meta.layoutID != 0, !meta.popupView {
                            divider
                            row(L10n.adjustLayout, "rectangle.split.3x1", drill: true, action: edit)
                        }
                    }
                    .disabled(!session.canSendCanvasInput)
                    .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 18))
                    Toggle(isOn: $session.followPanes) {
                        label(L10n.t("跟随操作切栏", "Follow Pane Changes"), "arrow.turn.down.left")
                    }
                    .tint(.green).padding(.horizontal, 16).frame(minHeight: 53)
                    .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 18))

                    section(L10n.t("调整 Mac 上的实际窗口", "Resize Window on Mac")).padding(.top, 10)
                    VStack(spacing: 0) {
                        row(L10n.t("铺满 Mac 屏幕", "Fill Mac Screen"), "arrow.down.left.and.arrow.up.right") {
                            session.setActiveWindowLayoutPreset(251)
                        }
                        divider
                        row(L10n.t("适合竖屏", "Fit Portrait"), "iphone") { session.setActiveWindowLayoutPreset(252) }
                        divider
                        row(L10n.t("恢复 Mac 原尺寸", "Restore Original Mac Size"), "arrow.counterclockwise") {
                            session.setActiveWindowLayoutPreset(253)
                        }
                    }
                    .disabled(!canChange)
                    .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 18))

                    row(L10n.t("性能诊断", "Stream Diagnostics"), "info.circle", drill: true, action: diagnostics)
                        .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 18))
                        .padding(.top, 14)
                    VStack(spacing: 0) {
                        row(session.audioEnabled ? L10n.macAudioOn : L10n.macAudioForward,
                            session.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash") { session.toggleAudio() }
                        divider
                        row(session.curtainPending ? L10n.t("等待 Mac 确认幕布", "Confirming curtain…") : (session.curtainEnabled ? L10n.privacyOn : L10n.privacyCurtain),
                            session.curtainEnabled ? "eye.slash.fill" : "eye") { session.toggleCurtain() }
                            .disabled(session.curtainPending)
                        divider
                        HStack {
                            row(L10n.t("手机放大", "Zoom In"), "plus.magnifyingglass") { step(1.5) }
                                .disabled(zoom >= 4.5)
                            row(L10n.t("手机缩小", "Zoom Out"), "minus.magnifyingglass") { step(1 / 1.5) }
                                .disabled(zoom <= 1)
                        }
                        .disabled(!session.canSendCanvasInput)
                        if session.backPane != nil {
                            divider
                            row(L10n.t("返回应用列表", "Back to Apps"), "square.grid.2x2") { session.leaveCarvedWindow() }
                        }
                    }
                    .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 18))
                }
                .padding(.horizontal, 20).padding(.bottom, 24)
            }
        }
        .background(MoteUI.background.ignoresSafeArea())
        .presentationDetents([.fraction(0.78), .large])
        .presentationDragIndicator(.visible)
    }

    private var divider: some View { MoteUI.line.frame(height: 1).padding(.leading, 48) }

    private func section(_ title: String) -> some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(MoteUI.secondary)
    }

    private func label(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(MoteUI.blue).frame(width: 20)
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(MoteUI.ink)
        }
    }

    private func row(_ title: String, _ symbol: String, drill: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            guard session.allowLeavingInput() else { return }
            dismiss()
            action()
        } label: {
            HStack {
                label(title, symbol)
                Spacer()
                if drill { Image(systemName: "chevron.right").font(.caption).foregroundStyle(MoteUI.secondary) }
            }
            .padding(.horizontal, 16).frame(minHeight: 51).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
#endif
