import AppKit
import SwiftUI

/// Every color Seda draws. Each token has a light and a dark value and resolves against the
/// appearance of the view it draws in, which `SedaAppearance` drives from the user's
/// Light / Dark / System setting.
enum SedaTheme {
    // Button/fill accents (same in both themes; text on them uses `onAccent`)
    static let indigo = Color(red: 0.369, green: 0.361, blue: 0.902)  // #5e5ce6
    static let mint = Color(red: 0.0, green: 0.78, blue: 0.745)  // #00c7be
    static let pink = Color(red: 0.91, green: 0.263, blue: 0.498)  // #e8437f
    static let amber = Color(red: 0.96, green: 0.65, blue: 0.14)  // #f5a623
    static let onAccent = Color.white

    // Foreground accents. Dark values reach >= 7:1 on #16171B, light values >= 4.5:1 on #F5F5F7.
    static let indigoText = adaptive(light: rgb(0x3A3AB8), dark: rgb(0xA8ADFF))
    static let mintText = adaptive(light: rgb(0x00665F), dark: rgb(0x61EDE3))
    static let pinkText = adaptive(light: rgb(0xB8195A), dark: rgb(0xFF8AB3))
    static let amberText = adaptive(light: rgb(0x804A00), dark: rgb(0xFFC75C))
    static let purpleText = adaptive(light: rgb(0x7236B8), dark: rgb(0xD6ADFF))
    static let cyanText = adaptive(light: rgb(0x00678A), dark: rgb(0x75E0FF))
    static let dangerText = adaptive(light: rgb(0xB02418), dark: rgb(0xFF6B5E))

    // Neutral text hierarchy
    static let textPrimary = adaptive(light: gray(0.0, 0.88), dark: gray(1.0, 0.95))
    static let textSecondary = adaptive(light: gray(0.0, 0.74), dark: gray(1.0, 0.72))
    static let textMuted = adaptive(light: gray(0.0, 0.64), dark: gray(1.0, 0.56))

    // Surfaces
    static let windowBackground = adaptive(light: rgb(0xF5F5F7), dark: rgb(0x16171A))
    static let popoverBackground = adaptive(light: rgb(0xFBFBFC), dark: rgb(0x18191C))
    static let panelBackground = adaptive(light: rgb(0xFBFBFC, alpha: 0.96), dark: rgb(0x18191C, alpha: 0.94))
    static let surfaceElevated = adaptive(light: gray(0.0, 0.04), dark: gray(1.0, 0.06))
    static let surfaceHover = adaptive(light: gray(0.0, 0.07), dark: gray(1.0, 0.09))
    static let chipFill = adaptive(light: gray(0.0, 0.06), dark: gray(1.0, 0.09))
    static let trackFill = adaptive(light: gray(0.0, 0.14), dark: gray(1.0, 0.18))
    static let hairline = adaptive(light: gray(0.0, 0.10), dark: gray(1.0, 0.12))

    /// A color with one value per theme, picked from the appearance it is drawn in.
    static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                SedaAppearance.isDark(appearance) ? dark : light
            })
    }

    private static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    private static func gray(_ white: CGFloat, _ alpha: CGFloat) -> NSColor {
        NSColor(srgbRed: white, green: white, blue: white, alpha: alpha)
    }

    static func speakerColor(for speakerId: String, needsConfirmation: Bool) -> Color {
        if needsConfirmation { return amberText }
        if speakerId == "ch0_local" { return indigoText }
        let palette: [Color] = [mintText, pinkText, purpleText, cyanText]
        // Stable across launches (String.hashValue is randomized per process).
        let hash = speakerId.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7FFF_FFFF }
        return palette[hash % palette.count]
    }
}

/// Native macOS translucent vibrancy material (`NSVisualEffectView`) for modern sidebar/glass chrome.
struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

struct SpeakerAvatar: View {
    let name: String
    let color: Color
    var size: CGFloat = 22

    private var initials: String {
        let parts = name.split(separator: " ").prefix(2)
        let letters = parts.compactMap { $0.first.map(String.init) }.joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(color.opacity(0.22))
            Circle()
                .strokeBorder(color.opacity(0.65), lineWidth: 1)
            Text(initials)
                .font(.system(size: size * 0.43, weight: .bold, design: .rounded))
                .foregroundStyle(color)
        }
        .frame(width: size, height: size)
    }
}
