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

        renderView(
            RecordingPanelView(appState: appState, animatesPulse: false).padding(14),
            size: NSSize(width: 340, height: 72),
            to: dir.appendingPathComponent("recording-panel.png")
        )
        appState.scheduledEndPassed = true
        renderView(
            RecordingPanelView(appState: appState, animatesPulse: false).padding(14),
            size: NSSize(width: 420, height: 72),
            to: dir.appendingPathComponent("recording-panel-meeting-over.png")
        )
        appState.scheduledEndPassed = false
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
        guard let rep = renderBitmap(view, size: size, windowAppearance: windowAppearance),
              let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
    }

    /// Renders `view` offscreen. With `simulateLightHost`, the window is Aqua and the
    /// SwiftUI color scheme is pinned to light below the host, which models the
    /// `MenuBarExtra` panel on a Light Mode Mac: there `.preferredColorScheme(.dark)`
    /// is ignored, so any appearance-dependent color resolves to its light variant.
    public static func renderBitmap<V: View>(
        _ view: V,
        size: NSSize,
        windowAppearance: NSAppearance.Name = .darkAqua,
        simulateLightHost: Bool = false
    ) -> NSBitmapImageRep? {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: simulateLightHost ? .aqua : windowAppearance)
        let content = view
            .frame(width: size.width, height: size.height)
            .background(SedaTheme.windowBackground)
        let hosting: NSView = simulateLightHost
            ? NSHostingView(rootView: AnyView(content.environment(\.colorScheme, .light)))
            : NSHostingView(rootView: AnyView(content))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        hosting.layoutSubtreeIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep
    }
}
