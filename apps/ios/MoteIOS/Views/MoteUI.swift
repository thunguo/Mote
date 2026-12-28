#if os(iOS)
import SwiftUI

enum MoteUI {
    private static func color(_ light: Int, _ dark: Int) -> Color {
        Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let background = color(0xF4F6FA, 0x0E1523)
    static let canvas = color(0xEBEFF5, 0x0D1420)
    static let surface = color(0xFFFFFF, 0x1A2537)
    static let ink = color(0x121F3A, 0xEEF4FF)
    static let secondary = color(0x586B88, 0xA6B7D1)
    static let line = color(0xE3E9F1, 0x35455B)
    static let field = color(0xE7EBF3, 0x253248)
    static let blue = color(0x1D50E8, 0x89ACFF)
    static let blueSoft = color(0xE7EFFF, 0x213864)
    static let teal = color(0x00796E, 0x77E4D2)
    static let mint = color(0xE3F8F4, 0x123E40)
    static let navy = color(0x131F46, 0x131F46)
    static let terminal = color(0x0F192C, 0x0F192C)
    static let command = color(0x21304A, 0x21304A)
    static let warning = color(0x923C00, 0xFFD4A7)
    static let warningSurface = color(0xFFF4E5, 0x4D2F17)
}

struct MoteSheetHeader: View {
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack {
            Text(title).font(.title3.bold()).foregroundStyle(MoteUI.ink)
                .lineLimit(2).accessibilityAddTraits(.isHeader)
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.body.weight(.medium)).foregroundStyle(MoteUI.secondary)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(L10n.dismiss)
        }
        .padding(.leading, 22).padding(.trailing, 12).padding(.vertical, 18)
    }
}
#endif
