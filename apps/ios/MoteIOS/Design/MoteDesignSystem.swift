import SwiftUI

#if os(iOS)
import UIKit

/// Refined haptic vocabulary so every tactile action has distinct physical clarity.
@MainActor
public enum MoteHaptics {
    private static let selectionGen = UISelectionFeedbackGenerator()
    private static let lightGen = UIImpactFeedbackGenerator(style: .light)
    private static let softGen = UIImpactFeedbackGenerator(style: .soft)
    private static let notifyGen = UINotificationFeedbackGenerator()

    public static func selection() {
        selectionGen.selectionChanged()
    }

    public static func tap() {
        lightGen.impactOccurred(intensity: 0.72)
    }

    public static func soft() {
        softGen.impactOccurred(intensity: 0.65)
    }

    public static func success() {
        notifyGen.notificationOccurred(.success)
    }
}

/// Tactile press-squish ButtonStyle giving cards, rows, and pills crisp Apple-native physical weight.
public struct MoteTactileButtonStyle: ButtonStyle {
    public let pressedScale: CGFloat

    public init(pressedScale: CGFloat = 0.975) {
        self.pressedScale = pressedScale
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? 0.92 : 1.0)
            .animation(.spring(response: 0.20, dampingFraction: 0.76), value: configuration.isPressed)
    }
}

/// High-speed in-memory cache for real macOS Retina app icons streamed from the Mac Host.
@MainActor
public final class MoteAppIconCache {
    public static let shared = MoteAppIconCache()
    private var cache: [String: UIImage] = [:]

    private init() {}

    public func store(bundleID: String, pngData: Data) {
        guard !bundleID.isEmpty, !pngData.isEmpty, cache[bundleID] == nil else { return }
        if let img = UIImage(data: pngData) {
            cache[bundleID] = img
        }
    }

    public func image(for bundleID: String) -> UIImage? {
        guard !bundleID.isEmpty else { return nil }
        return cache[bundleID]
    }
}

/// Real macOS Retina app icon when available, falling back seamlessly to an Apple-grade
/// specular-gradient squircle SF Symbol badge.
public struct MoteAppIconBadge: View {
    public let appName: String
    public let bundleID: String
    public let iconData: Data?
    public let isActive: Bool
    public let size: CGFloat

    public init(
        appName: String,
        bundleID: String = "",
        iconData: Data? = nil,
        isActive: Bool = false,
        size: CGFloat = 42
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.iconData = iconData
        self.isActive = isActive
        self.size = size
    }

    private var resolvedRealIcon: UIImage? {
        if let cached = MoteAppIconCache.shared.image(for: bundleID) {
            return cached
        }
        if let data = iconData, !data.isEmpty {
            MoteAppIconCache.shared.store(bundleID: bundleID, pngData: data)
            return MoteAppIconCache.shared.image(for: bundleID) ?? UIImage(data: data)
        }
        return nil
    }

    private var fallbackStyle: (symbol: String, tint: Color) {
        let lower = appName.lowercased()
        if lower.contains("safari") || lower.contains("chrome") || lower.contains("arc") || lower.contains("ego") || lower.contains("browser") {
            return ("globe", .blue)
        }
        if lower.contains("xcode") || lower.contains("code") || lower.contains("antigravity") || lower.contains("cursor") || lower.contains("zed") {
            return ("chevron.left.forwardslash.chevron.right", .indigo)
        }
        if lower.contains("term") || lower.contains("otty") || lower.contains("iterm") || lower.contains("warp") || lower.contains("终端") {
            return ("terminal.fill", Color(.label))
        }
        if lower.contains("feishu") || lower.contains("飞书") || lower.contains("lark") || lower.contains("slack") || lower.contains("wechat") || lower.contains("微信") || lower.contains("message") || lower.contains("chatgpt") || lower.contains("gemini") {
            return ("bubble.left.and.bubble.right.fill", .teal)
        }
        if lower.contains("finder") || lower.contains("访达") {
            return ("folder.fill", .cyan)
        }
        if lower.contains("mail") || lower.contains("邮件") {
            return ("envelope.fill", .blue)
        }
        if lower.contains("setting") || lower.contains("设置") {
            return ("gearshape.fill", .gray)
        }
        if lower.contains("note") || lower.contains("备忘") {
            return ("note.text", .orange)
        }
        return ("macwindow", isActive ? .accentColor : .secondary)
    }

    public var body: some View {
        if let uiImage = resolvedRealIcon {
            Image(uiImage: uiImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .shadow(color: .black.opacity(0.10), radius: 3, y: 1.5)
        } else {
            let s = fallbackStyle
            let corner = size * 0.25
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [s.tint.opacity(isActive ? 0.22 : 0.15), s.tint.opacity(isActive ? 0.10 : 0.06)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: size, height: size)
                .overlay(
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(s.tint.opacity(0.18), lineWidth: 0.5)
                )
                .overlay {
                    Image(systemName: s.symbol)
                        .font(.system(size: size * 0.43, weight: .semibold))
                        .foregroundStyle(s.tint)
                }
        }
    }
}

/// Organic breathing live indicator dot for active QUIC connections.
public struct MoteLivePulseDot: View {
    public let color: Color
    public let isPulsing: Bool
    public let size: CGFloat

    @State private var pulse = false

    public init(color: Color, isPulsing: Bool = true, size: CGFloat = 7) {
        self.color = color
        self.isPulsing = isPulsing
        self.size = size
    }

    public var body: some View {
        ZStack {
            if isPulsing {
                Circle()
                    .fill(color.opacity(pulse ? 0.0 : 0.35))
                    .frame(width: size * (pulse ? 2.4 : 1.0), height: size * (pulse ? 2.4 : 1.0))
                    .animation(.easeOut(duration: 1.8).repeatForever(autoreverses: false), value: pulse)
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
        .frame(width: size * 1.8, height: size * 1.8)
        .onAppear { pulse = true }
    }
}

public struct MoteConnectionPill: View {
    public let pathKind: UInt8
    public let rttMs: UInt32
    public let isReconnecting: Bool
    public let compact: Bool

    public init(pathKind: UInt8, rttMs: UInt32, isReconnecting: Bool = false, compact: Bool = false) {
        self.pathKind = pathKind
        self.rttMs = rttMs
        self.isReconnecting = isReconnecting
        self.compact = compact
    }

    private var dotColor: Color {
        if isReconnecting { return .orange }
        switch pathKind {
        case 1, 2, 3: return .green
        default: return .secondary
        }
    }

    private var labelText: String {
        if isReconnecting { return L10n.reconnecting }
        let base: String = {
            switch pathKind {
            case 1: return compact ? L10n.directShort : L10n.privateIPFull
            case 2: return compact ? L10n.directShort : L10n.otherIPFull
            case 3: return compact ? L10n.relayShort : L10n.relayFull
            default: return L10n.quicConnecting
            }
        }()
        if rttMs > 0 {
            return "\(base) · \(rttMs) ms"
        }
        return base
    }

    public var body: some View {
        HStack(spacing: 4) {
            MoteLivePulseDot(color: dotColor, isPulsing: pathKind > 0 || isReconnecting, size: 6.5)
            Text(labelText)
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(.primary.opacity(0.82))
                .contentTransition(.numericText())
                .lineLimit(1)
        }
        .padding(.leading, 8)
        .padding(.trailing, 11)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }
}
#endif
