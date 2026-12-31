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

    static func demoHostName(_ name: String?) -> String {
        name ?? ProcessInfo.processInfo.hostName
    }

    /// Preview always takes precedence, including when both flags are present.
    @MainActor package static func launch(
        arguments: [String], appState: AppState?, preview: (AppState?, URL?) -> Void
    ) -> NSWindow? {
        if arguments.contains("--render-preview") {
            preview(appState, previewDirectory(arguments: arguments))
            return nil
        }
        return launchDemo(arguments: arguments, appState: appState, present: presentDemo)
    }

    @MainActor static let presentDemo: @MainActor (AppState, NSWindow) -> Void = { state, window in
        state.activateAppForWindow()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// Keep the interactive demo separate from preview rendering and live data.
    @MainActor package static func launchDemo(
        arguments: [String], appState: AppState?,
        schedule: (@escaping @MainActor @Sendable () async -> Void) -> Void = { action in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                Task { await action() }
            }
        },
        present: @escaping @MainActor (AppState, NSWindow) -> Void
    ) -> NSWindow? {
        guard arguments.contains("--demo"), !arguments.contains("--render-preview"),
            let appState, appState.isDemoMode
        else { return nil }
        let window = demoWindow(appState: appState)
        let host = demoHostName(Host.current().localizedName)
        print("Seda --demo running on \(host). Window: \"Seda\" (press Ctrl+C to quit)")
        fflush(stdout)
        present(appState, window)
        schedule {
            present(appState, window)
            if arguments.contains("--demo-record") {
                appState.startManualRecording(event: AppState.demoLiveEvent(endingIn: 8))
            }
            if arguments.contains("--demo-prompt") {
                await appState.showDemoMeetingPrompt()
            }
        }
        return window
    }

    @MainActor static func demoWindow(appState: AppState) -> NSWindow {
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
