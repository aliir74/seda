import AppKit
import SedaCore
import SedaUI
import SwiftUI

@MainActor
final class SedaAppDelegate: NSObject, NSApplicationDelegate {
    var demoWindow: NSWindow?
    var appState: AppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Light / Dark / System. AppState re-applies it whenever the setting changes,
        // including when the saved config finishes loading.
        if let appState { SedaAppearance.apply(appState.config.appearance) }

        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--render-preview"), idx + 1 < args.count, let appState {
            let outDir = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            guard SedaSnapshotRenderer.renderAll(appState: appState, to: outDir) else {
                FileHandle.standardError.write(Data("--render-preview refused: not running on demo data\n".utf8))
                exit(1)
            }
            NSApp.terminate(nil)
            return
        }

        guard args.contains("--demo"), let appState else { return }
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
        self.demoWindow = window

        let host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        print("Seda --demo running on \(host). Window: \"Seda\" (press Ctrl+C to quit)")
        fflush(stdout)

        appState.activateAppForWindow()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            if args.contains("--demo-record") {
                appState.startManualRecording(event: AppState.demoLiveEvent(endingIn: 8))
            }
            if args.contains("--demo-prompt") {
                Task { await appState.showDemoMeetingPrompt() }
            }
        }
    }
}

@main
struct SedaApp: App {
    @NSApplicationDelegateAdaptor(SedaAppDelegate.self) private var delegate
    @State private var appState: AppState

    init() {
        let isDemo = SedaLaunchMode.isDemo(arguments: CommandLine.arguments)
        let state = AppState(isDemoMode: isDemo)
        _appState = State(initialValue: state)
        delegate.appState = state
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(appState: appState)
        } label: {
            Image(nsImage: SedaMenuBarIcon.image(recording: appState.isRecording))
        }
        .menuBarExtraStyle(.window)

        Window("Seda", id: "review") {
            ReviewWindowView(appState: appState)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 640)

        Settings {
            SettingsView(appState: appState)
        }
    }
}
