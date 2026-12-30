import AppKit
import SwiftUI

/// Which launch flags run Seda on demo data instead of the real Application Support folder.
public enum SedaLaunchMode {
    /// `--render-preview` writes screenshots of the UI and quits. It always runs on demo data:
    /// on 2026-12-10 a debug build run with it (and no `--demo`) loaded the real config and
    /// meetings, renamed a speaker in a real meeting, and re-saved config.json without the
    /// settings that build did not know.
    public static let demoFlags: Set<String> = ["--demo", "--render-preview"]

    public static func isDemo(arguments: [String]) -> Bool {
        arguments.contains { demoFlags.contains($0) }
    }

    package static func previewDirectory(arguments: [String]) -> URL? {
        guard let index = arguments.firstIndex(of: "--render-preview"), index + 1 < arguments.count else { return nil }
        let path = arguments[index + 1]
        guard !path.isEmpty, !path.hasPrefix("--") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    @MainActor package static func demoWindow(appState: AppState) -> NSWindow {
        let hosting = NSHostingController(rootView: ReviewWindowView(appState: appState))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Seda"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.isMovableByWindowBackground = true
        window.setContentSize(NSSize(width: 960, height: 640))
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}
