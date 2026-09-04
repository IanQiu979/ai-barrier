import SwiftUI
import AIBarrierKit

enum VaultTheme {
    static let background = Color(red: 0x16 / 255, green: 0x18 / 255, blue: 0x1C / 255)
    static let panel = Color(red: 0x1C / 255, green: 0x1F / 255, blue: 0x26 / 255)
    static let primary = Color(red: 0xE8 / 255, green: 0xE8 / 255, blue: 0xEA / 255)
    static let secondary = Color(red: 0x95 / 255, green: 0x98 / 255, blue: 0xA1 / 255)
    static let teal = Color(red: 0x2D / 255, green: 0xD4 / 255, blue: 0xBF / 255)
    static let amber = Color(red: 0xFB / 255, green: 0xBF / 255, blue: 0x24 / 255)
    static let red = Color(red: 0xEF / 255, green: 0x44 / 255, blue: 0x44 / 255)
    static let border = Color.white.opacity(0.08)

    static func color(for accent: BarrierAccent) -> Color {
        switch accent {
        case .protected: teal
        case .open: amber
        case .alert: red
        }
    }

    static func color(for mode: ToolMode) -> Color {
        switch mode {
        case .block: teal
        case .alert: red
        case .off: secondary
        }
    }

    static func color(for verdict: KernelVerdict) -> Color {
        switch verdict {
        case .allowed: amber
        case .denied: red
        case .notRunning: secondary
        }
    }
}

struct VaultCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(VaultTheme.primary)
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VaultTheme.panel)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(VaultTheme.border))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct StatePill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.13), in: Capsule())
            .overlay(Capsule().stroke(color.opacity(0.28)))
    }
}
