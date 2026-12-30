import AppKit
import SedaCore
import SwiftUI

@MainActor
public enum SedaSnapshotRenderer {
    /// Renders every screen to `dir`. Returns false and renders nothing for a non-demo state:
    /// the renders rename speakers and flip recording state, which would change real meetings.
    @discardableResult
    public static func renderAll(appState: AppState, to dir: URL) -> Bool {
        guard appState.isDemoMode else { return false }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        appState.isRecording = true
        appState.activeMeetingTitle = "1-1 Reza"
        appState.levelSnapshot = AudioLevelSnapshot(micRMS: 0.12, systemRMS: 0.08, durationSeconds: 862)
        renderView(
            MenuBarPopoverView(appState: appState), size: NSSize(width: 296, height: 356),
            to: dir.appendingPathComponent("popover.png"))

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

        appState.scheduledPromptEvent = AppState.demoLiveEvent(endingIn: 1800)
        renderView(
            MenuBarPopoverView(appState: appState), size: NSSize(width: 296, height: 356),
            to: dir.appendingPathComponent("popover-meeting-prompt.png"))
        let reminder = MeetingReminderView(title: "Design Review", record: {}, dismiss: {})
        renderView(
            reminder, size: NSSize(width: 340, height: 132), to: dir.appendingPathComponent("meeting-reminder.png"))
        renderView(
            reminder, size: NSSize(width: 340, height: 132),
            to: dir.appendingPathComponent("meeting-reminder-light.png"), windowAppearance: .aqua)
        appState.scheduledPromptEvent = nil

        renderView(
            ReviewWindowView(appState: appState), size: NSSize(width: 960, height: 620),
            to: dir.appendingPathComponent("review-before.png"))

        if let first = appState.meetings.first {
            appState.renameSpeaker(meetingId: first.id, speakerId: "ch1_speaker_2", newName: "Payam")
        }
        renderView(
            ReviewWindowView(appState: appState), size: NSSize(width: 960, height: 620),
            to: dir.appendingPathComponent("review-after.png"))

        renderView(
            SettingsView(appState: appState), size: NSSize(width: 740, height: 500),
            to: dir.appendingPathComponent("settings.png"))

        renderView(
            SettingsView(appState: appState, initialTab: 2), size: NSSize(width: 740, height: 500),
            to: dir.appendingPathComponent("settings-vault-after.png"), windowAppearance: .aqua)

        renderView(
            SettingsView(appState: appState, initialTab: 5), size: NSSize(width: 740, height: 500),
            to: dir.appendingPathComponent("settings-permissions.png"))

        // Light theme
        appState.isRecording = true
        renderView(
            MenuBarPopoverView(appState: appState), size: NSSize(width: 296, height: 356),
            to: dir.appendingPathComponent("popover-light.png"), windowAppearance: .aqua)
        renderView(
            RecordingPanelView(appState: appState, animatesPulse: false).padding(14),
            size: NSSize(width: 340, height: 72),
            to: dir.appendingPathComponent("recording-panel-light.png"),
            windowAppearance: .aqua
        )
        appState.isRecording = false
        renderView(
            ReviewWindowView(appState: appState), size: NSSize(width: 960, height: 620),
            to: dir.appendingPathComponent("review-light.png"), windowAppearance: .aqua)
        renderView(
            SettingsView(appState: appState), size: NSSize(width: 740, height: 500),
            to: dir.appendingPathComponent("settings-light.png"), windowAppearance: .aqua)
        return true
    }

    public static func renderView<V: View>(
        _ view: V,
        size: NSSize,
        to url: URL,
        windowAppearance: NSAppearance.Name = .darkAqua
    ) {
        guard let rep = renderBitmap(view, size: size, windowAppearance: windowAppearance),
            let png = rep.representation(using: .png, properties: [:])
        else { return }
        try? png.write(to: url)
    }

    /// Renders `view` offscreen in a window with `windowAppearance` (Aqua = Light theme,
    /// Dark Aqua = Dark theme), the same way `NSApp.appearance` reaches real windows.
    public static func renderBitmap<V: View>(
        _ view: V,
        size: NSSize,
        windowAppearance: NSAppearance.Name = .darkAqua,
        fillsBackground: Bool = true
    ) -> NSBitmapImageRep? {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: windowAppearance)
        let content =
            view
            .frame(width: size.width, height: size.height)
            .background(fillsBackground ? SedaTheme.windowBackground : Color.clear)
        let hosting = NSHostingView(rootView: AnyView(content))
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
