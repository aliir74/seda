import AppKit
import SedaCore
import SwiftUI

@MainActor
public enum SedaSnapshotRenderer {
    public static func renderAll(appState: AppState, to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        appState.isRecording = true
        appState.activeMeetingTitle = "1-1 Reza"
        appState.levelSnapshot = AudioLevelSnapshot(micRMS: 0.12, systemRMS: 0.08, durationSeconds: 862)
        renderView(MenuBarPopoverView(appState: appState), size: NSSize(width: 296, height: 356), to: dir.appendingPathComponent("popover.png"))
        appState.isRecording = false

        renderView(ReviewWindowView(appState: appState), size: NSSize(width: 960, height: 620), to: dir.appendingPathComponent("review-before.png"))

        if let first = appState.meetings.first {
            appState.renameSpeaker(meetingId: first.id, speakerId: "ch1_speaker_2", newName: "Payam")
        }
        renderView(ReviewWindowView(appState: appState), size: NSSize(width: 960, height: 620), to: dir.appendingPathComponent("review-after.png"))

        renderView(SettingsView(appState: appState), size: NSSize(width: 560, height: 420), to: dir.appendingPathComponent("settings.png"))

        renderView(SettingsView(appState: appState, initialTab: 2), size: NSSize(width: 640, height: 460), to: dir.appendingPathComponent("settings-vault-after.png"), windowAppearance: .aqua)

        // Light-mode host regression check (idle empty popover)
        let idleState = AppState(isDemoMode: true)
        idleState.meetings = []
        renderView(MenuBarPopoverView(appState: idleState), size: NSSize(width: 296, height: 196), to: dir.appendingPathComponent("popover-idle-after.png"), windowAppearance: .aqua)
    }

    public static func renderView<V: View>(
        _ view: V,
        size: NSSize,
        to url: URL,
        windowAppearance: NSAppearance.Name = .darkAqua
    ) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: windowAppearance)
        let hosting = NSHostingView(
            rootView: view
                .frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor))
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        hosting.layoutSubtreeIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
    }
}
