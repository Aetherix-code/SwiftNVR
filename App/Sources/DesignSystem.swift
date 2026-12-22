import AppKit
import SwiftUI

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: opacity
        )
    }
}

extension Color {
    /// A color that resolves differently in light and dark appearances.
    init(light: UInt32, dark: UInt32, lightOpacity: Double = 1, darkOpacity: Double = 1) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            let alpha = isDark ? darkOpacity : lightOpacity
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
                green: CGFloat((hex >> 8) & 0xFF) / 255.0,
                blue: CGFloat(hex & 0xFF) / 255.0,
                alpha: CGFloat(alpha)
            )
        })
    }
}

/// Design tokens for the SwiftNVR macOS app. Surfaces and text adapt to light / dark appearance.
enum Theme {
    static let bg = Color(light: 0xF2F4F8, dark: 0x05060A)
    static let window = Color(light: 0xEDF0F5, dark: 0x0B0E14)
    static let card = Color(light: 0xFFFFFF, dark: 0x141922)
    static let card2 = Color(light: 0xF0F3F8, dark: 0x1A2130)

    static let line = Color(light: 0x000000, dark: 0xFFFFFF, lightOpacity: 0.10, darkOpacity: 0.07)
    static let lineStrong = Color(light: 0x000000, dark: 0xFFFFFF, lightOpacity: 0.18, darkOpacity: 0.12)

    static let text = Color(light: 0x121722, dark: 0xF2F5F9)
    static let text2 = Color(light: 0x4F5968, dark: 0x9AA4B2)
    static let text3 = Color(light: 0x76808F, dark: 0x687384)

    static let blue = Color(light: 0x0A6FE8, dark: 0x0A84FF)
    static let blue2 = Color(light: 0x0A6FE8, dark: 0x4DA3FF)
    static let red = Color(light: 0xD93025, dark: 0xFF453A)
    static let green = Color(light: 0x1DA84A, dark: 0x32D74B)
    static let amber = Color(light: 0xC97A00, dark: 0xFF9F0A)
    static let lime = Color(light: 0x5A8A00, dark: 0xB9F24C)
    static let purple = Color(light: 0x8E44CC, dark: 0xBF5AF2)

    static let sidebarTop = Color(light: 0xF7F8FB, dark: 0x161B26)
    static let sidebarBottom = Color(light: 0xECEFF5, dark: 0x0D1119)

    /// Subtle overlay/fill color that stays visible on both light and dark surfaces.
    static func fill(_ opacity: Double) -> Color {
        Color(
            light: 0x000000,
            dark: 0xFFFFFF,
            lightOpacity: min(opacity * 1.15, 0.35),
            darkOpacity: opacity
        )
    }
}

// MARK: - Button style

struct ChromeButtonStyle: ButtonStyle {
    enum Kind { case standard, primary, ghost, danger }

    var kind: Kind = .standard
    var small = false
    var iconOnly = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: small ? 12 : 12.5, weight: .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, iconOnly ? 0 : (small ? 8 : 11))
            .frame(height: small ? 26 : 30)
            .frame(width: iconOnly ? (small ? 26 : 30) : nil)
            .background(background.opacity(configuration.isPressed ? 0.7 : 1), in: RoundedRectangle(cornerRadius: small ? 7 : 8))
            .overlay(RoundedRectangle(cornerRadius: small ? 7 : 8).strokeBorder(border, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: small ? 7 : 8))
    }

    private var foreground: Color {
        switch kind {
        case .primary: .white
        case .ghost: Theme.text2
        case .danger: Color(light: 0xB3261E, dark: 0xFFB4AE)
        case .standard: Theme.text
        }
    }

    private var background: Color {
        switch kind {
        case .primary: Theme.blue
        case .ghost: .white.opacity(0.001)
        case .danger: Theme.red.opacity(0.18)
        case .standard: Theme.fill(0.06)
        }
    }

    private var border: Color {
        switch kind {
        case .primary: .clear
        case .ghost: .clear
        case .danger: Theme.red.opacity(0.4)
        case .standard: Theme.line
        }
    }
}

// MARK: - Tag

struct Tag: View {
    enum Kind { case plain, green, amber, blue, calm }

    let text: String
    var kind: Kind = .plain

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 7)
            .frame(height: 19)
            .background(background, in: Capsule())
            .overlay(Capsule().strokeBorder(border, lineWidth: 1))
            .fixedSize()
    }

    private var foreground: Color {
        switch kind {
        case .plain: Theme.text2
        case .green: Theme.green
        case .amber: Theme.amber
        case .blue: Theme.blue2
        case .calm: Theme.text3
        }
    }

    private var background: Color {
        switch kind {
        case .plain: Theme.fill(0.06)
        case .green: Theme.green.opacity(0.14)
        case .amber: Theme.amber.opacity(0.14)
        case .blue: Theme.blue.opacity(0.2)
        case .calm: Theme.fill(0.04)
        }
    }

    private var border: Color {
        switch kind {
        case .plain: Theme.line
        case .green: Theme.green.opacity(0.3)
        case .amber: Theme.amber.opacity(0.3)
        case .blue: Theme.blue.opacity(0.5)
        case .calm: Theme.line
        }
    }
}

// MARK: - Chip

struct ChipButton: View {
    let title: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isOn ? Theme.blue2 : Theme.text2)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(isOn ? Theme.blue.opacity(0.2) : Theme.fill(0.05), in: Capsule())
                .overlay(Capsule().strokeBorder(isOn ? Theme.blue.opacity(0.5) : Theme.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Segmented picker

struct SegmentedPicker: View {
    let options: [String]
    @Binding var selection: Int

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                Button {
                    selection = index
                } label: {
                    Text(option)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(selection == index ? Theme.text : Theme.text2)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background(RoundedRectangle(cornerRadius: 7).fill(selection == index ? Theme.fill(0.13) : .clear))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Theme.fill(0.05), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line, lineWidth: 1))
    }
}

// MARK: - Toggle

struct ToggleSwitch: View {
    @Binding var isOn: Bool
    var tint: Color = Theme.green

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { isOn.toggle() }
        } label: {
            ZStack(alignment: .leading) {
                Capsule().fill(isOn ? tint : Theme.fill(0.18)).frame(width: 32, height: 19)
                Circle()
                    .fill(.white)
                    .frame(width: 15, height: 15)
                    .shadow(color: .black.opacity(0.4), radius: 1.5, y: 1)
                    .offset(x: isOn ? 15 : 2)
            }
            .frame(width: 32, height: 19)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

// MARK: - Card & helpers

struct Card<Content: View>: View {
    var padding: CGFloat = 14
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
    }
}

struct ProgressBar: View {
    var fraction: Double
    var height: CGFloat = 6
    var tint: LinearGradient = LinearGradient(colors: [Color(hex: 0x2F7DFF), Color(hex: 0x6DB2FF)], startPoint: .leading, endPoint: .trailing)

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.fill(0.08))
                Capsule().fill(tint).frame(width: max(0, geo.size.width * min(max(fraction, 0), 1)))
            }
        }
        .frame(height: height)
    }
}

struct Eyebrow: View {
    let text: String
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .kerning(0.6)
            .foregroundStyle(Theme.text3)
    }
}

struct StatusDot: View {
    var color: Color = Theme.green
    var size: CGFloat = 6
    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
    }
}

struct ScreenHeader<Trailing: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 22, weight: .semibold))
                    .tracking(-0.4)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }
}

extension ScreenHeader where Trailing == EmptyView {
    init(title: String, subtitle: String) {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

struct KeyValueRow: View {
    let key: String
    let value: String
    var monospaced = false
    var multiline = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(key)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.text2)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: monospaced ? 11.5 : 12.5, weight: .medium, design: monospaced ? .monospaced : .default))
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}
