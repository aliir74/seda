import AppKit
import SedaCore

/// Applies the user's Light / Dark / System choice.
///
/// `NSApp.appearance` is the one switch: it reaches every window, the `MenuBarExtra` panel
/// (which ignores SwiftUI's `.preferredColorScheme`) and the floating recording pill.
/// `SedaTheme` tokens resolve against it, so views need no per-view color scheme.
@MainActor
public enum SedaAppearance {
    /// The `NSAppearance` name for a mode; `nil` means "follow macOS".
    public static func appearanceName(for mode: AppearanceMode) -> NSAppearance.Name? {
        switch mode {
        case .system: return nil
        case .light: return .aqua
        case .dark: return .darkAqua
        }
    }

    public static func apply(_ mode: AppearanceMode, to app: NSApplication? = NSApp) {
        app?.appearance = appearanceName(for: mode).flatMap(NSAppearance.init(named:))
    }

    nonisolated static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
}
