import AppKit
import SedaCore
import SwiftUI

@MainActor
final class SedaAppDelegate: NSObject, NSApplicationDelegate {
    var demoWindow: NSWindow?
    var appState: AppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard CommandLine.arguments.contains("--demo"), let appState else { return }
        appState.activateAppForWindow()
        let hosting = NSHostingController(rootView: ReviewWindowView(appState: appState))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Seda — Demo Preview"
        window.setContentSize(NSSize(width: 920, height: 620))
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.demoWindow = window
    }
}

@main
struct SedaApp: App {
    @NSApplicationDelegateAdaptor(SedaAppDelegate.self) private var delegate
    @State private var appState: AppState

    init() {
        let isDemo = CommandLine.arguments.contains("--demo")
        let state = AppState(isDemoMode: isDemo)
        _appState = State(initialValue: state)
        delegate.appState = state
    }

    var body: some Scene {
        MenuBarExtra("Seda", systemImage: appState.isRecording ? "record.circle.fill" : "waveform.circle") {
            MenuBarPopoverView(appState: appState)
        }
        .menuBarExtraStyle(.window)

        Window("Seda", id: "review") {
            ReviewWindowView(appState: appState)
        }
        .defaultSize(width: 920, height: 620)

        Settings {
            SettingsView(appState: appState)
        }
    }
}
