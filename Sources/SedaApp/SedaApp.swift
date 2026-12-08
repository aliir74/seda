import AppKit
import SedaCore
import SwiftUI

@MainActor
final class SedaAppDelegate: NSObject, NSApplicationDelegate {
    var demoWindow: NSWindow?
    var appState: AppState?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--render-preview"), idx + 1 < args.count, let appState {
            let outDir = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            renderSnapshots(appState: appState, to: outDir)
            NSApp.terminate(nil)
            return
        }

        guard args.contains("--demo"), let appState else { return }
        let hosting = NSHostingController(rootView: ReviewWindowView(appState: appState).preferredColorScheme(.dark))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Seda"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.isMovableByWindowBackground = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 960, height: 640))
        window.isReleasedWhenClosed = false
        window.center()
        self.demoWindow = window

        let host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        print("Seda --demo running on \(host). Window: \"Seda — Demo Preview\" (press Ctrl+C to quit)")
        fflush(stdout)

        appState.activateAppForWindow()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
        }
    }

    private func renderSnapshots(appState: AppState, to dir: URL) {
        // 1. Menu Bar Popover (with simulated active recording banner + recent list)
        appState.isRecording = true
        appState.activeMeetingTitle = "1-1 Reza"
        appState.levelSnapshot = AudioLevelSnapshot(micRMS: 0.12, systemRMS: 0.08, durationSeconds: 862)
        renderView(MenuBarPopoverView(appState: appState), size: NSSize(width: 296, height: 356), to: dir.appendingPathComponent("popover.png"))
        appState.isRecording = false

        // 2. Review Window (needsReview state with Payam? 84% dashed amber chip)
        renderView(ReviewWindowView(appState: appState), size: NSSize(width: 960, height: 620), to: dir.appendingPathComponent("review-before.png"))

        // 3. Review Window after confirming Payam -> Synced
        if let first = appState.meetings.first {
            appState.renameSpeaker(meetingId: first.id, speakerId: "ch1_speaker_2", newName: "Payam")
        }
        renderView(ReviewWindowView(appState: appState), size: NSSize(width: 960, height: 620), to: dir.appendingPathComponent("review-after.png"))

        // 4. Settings Window
        renderView(SettingsView(appState: appState), size: NSSize(width: 560, height: 420), to: dir.appendingPathComponent("settings.png"))
    }

    private func renderView<V: View>(_ view: V, size: NSSize, to url: URL) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        let hosting = NSHostingView(
            rootView: view
                .frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor))
                .preferredColorScheme(.dark)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        hosting.layoutSubtreeIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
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
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 640)

        Settings {
            SettingsView(appState: appState)
        }
    }
}
