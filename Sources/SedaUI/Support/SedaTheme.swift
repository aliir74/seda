import AppKit
import SwiftUI

enum SedaTheme {
    // Button/fill accents
    static let indigo = Color(red: 0.369, green: 0.361, blue: 0.902) // #5e5ce6
    static let mint = Color(red: 0.0, green: 0.78, blue: 0.745)     // #00c7be
    static let pink = Color(red: 0.91, green: 0.263, blue: 0.498)   // #e8437f
    static let amber = Color(red: 0.96, green: 0.65, blue: 0.14)    // #f5a623

    // High-contrast foreground accents for dark surfaces (WCAG AA+ >= 7:1 on #16171B)
    static let indigoText = Color(red: 0.66, green: 0.68, blue: 1.0)  // #a8adff
    static let mintText = Color(red: 0.38, green: 0.93, blue: 0.89)   // #61ede3
    static let pinkText = Color(red: 1.0, green: 0.54, blue: 0.70)    // #ff8ab3
    static let amberText = Color(red: 1.0, green: 0.78, blue: 0.36)   // #ffc75c
    static let purpleText = Color(red: 0.84, green: 0.68, blue: 1.0)  // #d6adff
    static let cyanText = Color(red: 0.46, green: 0.88, blue: 1.0)    // #75e0ff

    // Accessible neutral text hierarchy on dark background
    static let textPrimary = Color.white.opacity(0.95)
    static let textSecondary = Color.white.opacity(0.72)
    static let textMuted = Color.white.opacity(0.56)

    static let windowBackground = Color(red: 0.086, green: 0.090, blue: 0.102)
    static let surfaceElevated = Color.white.opacity(0.06)
    static let surfaceHover = Color.white.opacity(0.09)
    static let hairline = Color.white.opacity(0.12)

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
