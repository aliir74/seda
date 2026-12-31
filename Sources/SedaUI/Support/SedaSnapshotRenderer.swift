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
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try writePreviews(appState: appState, to: dir)
            return true
        } catch {
            return false
        }
    }

    // The snapshot and theme checks share a reminder with no connection to the recording controls.
    static let reminderPreview = MeetingReminderView(title: "Design Review", record: {}, dismiss: {})

    private static func writePreviews(appState: AppState, to dir: URL) throws {
        let meetings = appState.meetings
        let recording = appState.isRecording
        let ended = appState.scheduledEndPassed
        let prompt = appState.scheduledPromptEvent
        let title = appState.activeMeetingTitle
        let levels = appState.levelSnapshot
        defer {
            appState.meetings = meetings
            appState.isRecording = recording
            appState.scheduledEndPassed = ended
            appState.scheduledPromptEvent = prompt
            appState.activeMeetingTitle = title
            appState.levelSnapshot = levels
        }

        appState.isRecording = true
        appState.activeMeetingTitle = "1-1 Reza"
        appState.levelSnapshot = AudioLevelSnapshot(micRMS: 0.12, systemRMS: 0.08, durationSeconds: 862)
        try writeView(
            MenuBarPopoverView(appState: appState), size: NSSize(width: 296, height: 356),
            to: dir.appendingPathComponent("popover.png"))

        try writeView(
            RecordingPanelView(appState: appState, animatesPulse: false).padding(14),
            size: NSSize(width: 340, height: 72),
            to: dir.appendingPathComponent("recording-panel.png")
        )
        appState.scheduledEndPassed = true
        try writeView(
            RecordingPanelView(appState: appState, animatesPulse: false).padding(14),
            size: NSSize(width: 420, height: 72),
            to: dir.appendingPathComponent("recording-panel-meeting-over.png")
        )
        appState.scheduledEndPassed = false
        appState.isRecording = false

        appState.scheduledPromptEvent = AppState.demoLiveEvent(endingIn: 1800)
        try writeView(
            MenuBarPopoverView(appState: appState), size: NSSize(width: 296, height: 356),
            to: dir.appendingPathComponent("popover-meeting-prompt.png"))
        let reminder = reminderPreview
        try writeView(
            reminder, size: NSSize(width: 340, height: 132), to: dir.appendingPathComponent("meeting-reminder.png"))
        try writeView(
            reminder, size: NSSize(width: 340, height: 132),
            to: dir.appendingPathComponent("meeting-reminder-light.png"), windowAppearance: .aqua)
        appState.scheduledPromptEvent = nil

        try writeView(
            ReviewWindowView(appState: appState), size: NSSize(width: 960, height: 620),
            to: dir.appendingPathComponent("review-before.png"))

        if let first = appState.meetings.first {
            appState.renameSpeaker(meetingId: first.id, speakerId: "ch1_speaker_2", newName: "Payam")
        }
        try writeView(
            ReviewWindowView(appState: appState), size: NSSize(width: 960, height: 620),
            to: dir.appendingPathComponent("review-after.png"))

        try writeView(
            SettingsView(appState: appState), size: NSSize(width: 740, height: 500),
            to: dir.appendingPathComponent("settings.png"))

        try writeView(
            SettingsView(appState: appState, initialTab: 2), size: NSSize(width: 740, height: 500),
            to: dir.appendingPathComponent("settings-vault-after.png"), windowAppearance: .aqua)

        try writeView(
            SettingsView(appState: appState, initialTab: 5), size: NSSize(width: 740, height: 500),
            to: dir.appendingPathComponent("settings-permissions.png"))

        // Light theme
        appState.isRecording = true
        try writeView(
            MenuBarPopoverView(appState: appState), size: NSSize(width: 296, height: 356),
            to: dir.appendingPathComponent("popover-light.png"), windowAppearance: .aqua)
        try writeView(
            RecordingPanelView(appState: appState, animatesPulse: false).padding(14),
            size: NSSize(width: 340, height: 72),
            to: dir.appendingPathComponent("recording-panel-light.png"),
            windowAppearance: .aqua
        )
        appState.isRecording = false
        try writeView(
            ReviewWindowView(appState: appState), size: NSSize(width: 960, height: 620),
            to: dir.appendingPathComponent("review-light.png"), windowAppearance: .aqua)
        try writeView(
            SettingsView(appState: appState), size: NSSize(width: 740, height: 500),
            to: dir.appendingPathComponent("settings-light.png"), windowAppearance: .aqua)
    }

    @discardableResult
    public static func renderView<V: View>(
        _ view: V,
        size: NSSize,
        to url: URL,
        windowAppearance: NSAppearance.Name = .darkAqua
    ) -> Bool {
        do {
            try writeView(view, size: size, to: url, windowAppearance: windowAppearance)
            return true
        } catch {
            return false
        }
    }

    private static func writeView<V: View>(
        _ view: V, size: NSSize, to url: URL, windowAppearance: NSAppearance.Name = .darkAqua
    ) throws {
        guard let rep = renderBitmap(view, size: size, windowAppearance: windowAppearance),
            let png = rep.representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: url, options: .atomic)
    }

    /// Renders `view` offscreen in a window with `windowAppearance` (Aqua = Light theme,
    /// Dark Aqua = Dark theme), the same way `NSApp.appearance` reaches real windows.
    public static func renderBitmap<V: View>(
        _ view: V,
        size: NSSize,
        windowAppearance: NSAppearance.Name = .darkAqua,
        fillsBackground: Bool = true
    ) -> NSBitmapImageRep? {
        // Reject invalid view geometry before AppKit tries to allocate a backing store.
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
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

        return captureBitmap(of: hosting)
    }

    static func captureBitmap(of view: NSView) -> NSBitmapImageRep? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }
}
