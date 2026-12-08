import SwiftUI

enum DashboardTheme {
    static let canvas = color(0x080F29)
    static let paper = color(0x0E1833)
    static let surface = color(0x101D3C)
    static let line = color(0x304C80)
    static let blue = color(0x71BEFF)
    static let blueTint = color(0x183660)
    static let marine = color(0x264779)
    static let ink = color(0xE8F1FF)
    static let muted = color(0xA8BEE4)
    static let warning = color(0xFFB5A3)
    static let sky = color(0x77ECFF)
    static let terminal = color(0x0A132D)
    static let terminalHeader = color(0x132958)
    static let violet = color(0xB6A5FF)
    static let pink = color(0xFF8DDF)
    static let mint = color(0x8DFDA8)
    static let terminalInk = color(0xEDF4FE)
    static let terminalMuted = color(0xB1C5DF)

    static func color(_ hex: UInt32) -> Color {
        Color(.sRGB, red: Double((hex >> 16) & 255) / 255,
              green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

extension View {
    func dashboardSurface(radius: CGFloat = 12) -> some View {
        background(DashboardTheme.paper, in: RoundedRectangle(cornerRadius: radius))
            .clipShape(RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(DashboardTheme.line))
            .shadow(color: DashboardTheme.blue.opacity(0.09), radius: 5, y: 2)
    }
}

struct DashboardButtonStyle: ButtonStyle {
    let primary: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(primary && enabled ? DashboardTheme.canvas : enabled ? DashboardTheme.blue : DashboardTheme.muted)
            .padding(.horizontal, 13)
            .frame(minHeight: 30)
            .background(
                primary && enabled ? DashboardTheme.blue : configuration.isPressed ? DashboardTheme.blueTint : DashboardTheme.surface,
                in: shape
            )
            .overlay(shape.strokeBorder(DashboardTheme.line.opacity(primary && enabled ? 0 : 1)))
            .opacity(configuration.isPressed ? 0.82 : 1)
    }
}

