import AppKit
import SwiftUI

enum SedaTheme {
    // Apple HIG accent palette
    static let indigo = Color(red: 0.369, green: 0.361, blue: 0.902) // #5e5ce6
    static let mint = Color(red: 0.0, green: 0.78, blue: 0.745)     // #00c7be
    static let pink = Color(red: 0.91, green: 0.263, blue: 0.498)   // #e8437f
    static let amber = Color(red: 0.96, green: 0.65, blue: 0.14)    // #f5a623

    static let surfaceElevated = Color.white.opacity(0.045)
    static let surfaceHover = Color.white.opacity(0.075)
    static let hairline = Color.white.opacity(0.09)

    static func speakerColor(for speakerId: String, needsConfirmation: Bool) -> Color {
        if needsConfirmation { return amber }
        if speakerId == "ch0_local" { return indigo }
        let palette: [Color] = [mint, pink, Color.cyan, Color.purple]
        let hash = abs(speakerId.hashValue)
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
                .fill(color.opacity(0.18))
            Circle()
                .strokeBorder(color.opacity(0.55), lineWidth: 1)
            Text(initials)
                .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                .foregroundStyle(color)
        }
        .frame(width: size, height: size)
    }
}
