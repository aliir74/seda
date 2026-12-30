import AppKit
import Foundation
import SedaCore
import SwiftUI
import Testing

@testable import SedaUI

/// Guards for the Light / Dark / System theme.
///
/// Every view color comes from an adaptive `SedaTheme` token, and `NSApp.appearance` picks
/// the theme. Two bugs this catches: a view that pins itself to one theme (a leftover
/// `.preferredColorScheme(.dark)`, a hard-coded dark fill), and a token whose text is
/// unreadable on its own theme's background.
@Suite("Light and Dark themes")
struct ThemeAppearanceTests {
    @MainActor @Test("The default sidebar blends with content behind the window")
    func sidebarDefaults() {
        let background = VisualEffectBackground()
        #expect(background.material == .sidebar)
        #expect(background.blendingMode == .behindWindow)
    }

    @MainActor
    static func popoverStates() -> [(String, AppState)] {
        let now = Date()
        func base() -> AppState {
            let s = AppState(isDemoMode: true)
            s.upcomingEvents = [
                CalendarEventContext(
                    eventId: "u1", accountEmail: "demo@example.com", calendarId: "primary", calendarName: "Work",
                    title: "Design Review", startDate: now.addingTimeInterval(300),
                    endDate: now.addingTimeInterval(2100))
            ]
            return s
        }
        let idle = base()
        let empty = base()
        empty.meetings = []
        empty.upcomingEvents = []
        let recording = base()
        recording.isRecording = true
        recording.activeMeetingTitle = "Eng Daily"
        recording.levelSnapshot = AudioLevelSnapshot(
            micRMS: 0.2, systemRMS: 0.1, durationSeconds: 229, possibleSystemAudioPermissionDenied: true)
        let adHoc = base()
        adHoc.adHocPromptBundleId = "com.google.Chrome"
        let scheduled = base()
        scheduled.scheduledPromptEvent = CalendarEventContext(
            eventId: "p1", accountEmail: "demo@example.com", calendarId: "primary", calendarName: "Work",
            title: "Design Review", startDate: now.addingTimeInterval(60), endDate: now.addingTimeInterval(1860))
        let statuses = base()
        statuses.statusBannerMessage = "Test banner"
        statuses.meetings = [
            MeetingRecord(title: "Rec", startedAt: now, status: .recording),
            MeetingRecord(title: "Trans", startedAt: now, status: .transcribing),
            MeetingRecord(title: "Fail", startedAt: now, status: .failed, lastError: "API 401"),
            MeetingRecord(title: "Synced", startedAt: now, status: .synced),
        ]
        return [
            ("idle", idle), ("empty", empty), ("recording", recording), ("adhoc", adHoc),
            ("scheduled-prompt", scheduled), ("statuses", statuses),
        ]
    }

    @MainActor
    @Test("MenuBarPopoverView follows the theme in every state")
    func popoverFollowsTheme() throws {
        try Self.expectFollowsTheme(
            MeetingReminderView(title: "Design Review", record: {}, dismiss: {}), size: NSSize(width: 340, height: 132),
            name: "meeting-reminder")
        try Self.expectFollowsTheme(
            MeetingReminderView(title: "Design Review", expired: true, record: {}, dismiss: {}),
            size: NSSize(width: 340, height: 132), name: "expired-reminder")
        for (name, state) in Self.popoverStates() {
            try Self.expectFollowsTheme(
                MenuBarPopoverView(appState: state), size: NSSize(width: 296, height: 420), name: "popover-\(name)")
        }
    }

    @MainActor
    @Test("Permissions follows the theme")
    func permissionsFollowTheme() throws {
        let state = AppState(isDemoMode: true)
        try Self.expectFollowsTheme(
            PermissionsView(appState: state), size: NSSize(width: 740, height: 500),
            name: "permissions", fillsBackground: true)
    }

    @MainActor
    @Test("RecordingPanelView follows the theme")
    func recordingPanelFollowsTheme() throws {
        let state = AppState(isDemoMode: true)
        state.isRecording = true
        state.activeMeetingTitle = "Eng Daily"
        state.levelSnapshot = AudioLevelSnapshot(micRMS: 0.2, systemRMS: 0.05, durationSeconds: 229)
        // Rendered without the window-background fill so the pill's own fill is measured.
        try Self.expectFollowsTheme(
            RecordingPanelView(appState: state, animatesPulse: false), size: NSSize(width: 300, height: 40),
            name: "recording-panel")
        state.scheduledEndPassed = true
        try Self.expectFollowsTheme(
            RecordingPanelView(appState: state, animatesPulse: false), size: NSSize(width: 380, height: 40),
            name: "recording-panel-meeting-over")
    }

    @MainActor
    @Test("TranscriptView and ReviewWindowView follow the theme")
    func transcriptAndReviewFollowTheme() throws {
        for meeting in DemoFixtures.makeSampleMeetings() {
            try Self.expectFollowsTheme(
                TranscriptView(meeting: meeting, onSeek: { _ in }),
                size: NSSize(width: 500, height: 300),
                name: "transcript-\(meeting.title)",
                fillsBackground: true  // transparent view; drawn on the Inspector's window background
            )
        }
        try Self.expectFollowsTheme(
            ReviewWindowView(appState: AppState(isDemoMode: true)), size: NSSize(width: 960, height: 620),
            name: "review")
    }

    @MainActor
    @Test("Every text token is readable on its theme's backgrounds (WCAG AA, 4.5:1)")
    func textTokensMeetContrast() throws {
        let texts: [(String, Color)] = [
            ("textPrimary", SedaTheme.textPrimary), ("textSecondary", SedaTheme.textSecondary),
            ("textMuted", SedaTheme.textMuted), ("indigoText", SedaTheme.indigoText),
            ("mintText", SedaTheme.mintText), ("pinkText", SedaTheme.pinkText),
            ("amberText", SedaTheme.amberText), ("purpleText", SedaTheme.purpleText),
            ("cyanText", SedaTheme.cyanText), ("dangerText", SedaTheme.dangerText),
        ]
        let backgrounds: [(String, Color)] = [
            ("windowBackground", SedaTheme.windowBackground), ("popoverBackground", SedaTheme.popoverBackground),
        ]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for (bgName, bg) in backgrounds {
                let bgLum = try Self.luminance(of: bg, on: bg, appearance: appearance)
                for (name, color) in texts {
                    let fgLum = try Self.luminance(of: color, on: bg, appearance: appearance)
                    let ratio = (max(fgLum, bgLum) + 0.05) / (min(fgLum, bgLum) + 0.05)
                    #expect(
                        ratio >= 4.5,
                        "\(name) on \(bgName) in \(appearance.rawValue): \(String(format: "%.2f", ratio)):1")
                }
            }
        }
    }

    @MainActor
    @Test("Each mode maps to the right NSAppearance and AppState applies it on change")
    func modeAppliesToApp() {
        #expect(SedaAppearance.appearanceName(for: .system) == nil)
        #expect(SedaAppearance.appearanceName(for: .light) == .aqua)
        #expect(SedaAppearance.appearanceName(for: .dark) == .darkAqua)

        let app = NSApplication.shared
        let previous = app.appearance
        defer { app.appearance = previous }
        let state = AppState(isDemoMode: true)
        state.config.appearance = .light
        #expect(app.appearance?.name == .aqua)
        state.config.appearance = .dark
        #expect(app.appearance?.name == .darkAqua)
        state.config.appearance = .system
        #expect(app.appearance == nil)
        SedaAppearance.apply(.light, to: app)
        #expect(app.appearance?.name == .aqua)
    }

    // MARK: - Helpers

    /// The Light render must be light, the Dark render dark. A view that ignores the
    /// theme (pinned color scheme, hard-coded fill) renders the same in both and fails.
    @MainActor
    static func expectFollowsTheme<V: View>(_ view: V, size: NSSize, name: String, fillsBackground: Bool = false) throws
    {
        let light = try #require(
            SedaSnapshotRenderer.renderBitmap(
                view, size: size, windowAppearance: .aqua, fillsBackground: fillsBackground))
        let dark = try #require(
            SedaSnapshotRenderer.renderBitmap(
                view, size: size, windowAppearance: .darkAqua, fillsBackground: fillsBackground))
        let lightLum = meanLuminance(light)
        let darkLum = meanLuminance(dark)
        if let dir = ProcessInfo.processInfo.environment["SEDA_THEME_RENDER_DIR"] {
            let url = URL(fileURLWithPath: dir)
            try? light.representation(using: .png, properties: [:])?.write(
                to: url.appendingPathComponent("\(name)-light.png"))
            try? dark.representation(using: .png, properties: [:])?.write(
                to: url.appendingPathComponent("\(name)-dark.png"))
        }
        #expect(lightLum > 0.7, "\(name): Light theme render is too dark (mean luminance \(lightLum)).")
        #expect(darkLum < 0.3, "\(name): Dark theme render is too light (mean luminance \(darkLum)).")
    }

    static func meanLuminance(_ rep: NSBitmapImageRep) -> Double {
        var total = 0.0
        var count = 0
        for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5 else { continue }
                total += relativeLuminance(c)
                count += 1
            }
        }
        return count == 0 ? 0 : total / Double(count)
    }

    /// Renders `color` over `background` in `appearance` and returns the composite's luminance.
    @MainActor
    static func luminance(of color: Color, on background: Color, appearance: NSAppearance.Name) throws -> Double {
        let swatch = ZStack {
            background
            color
        }
        let rep = try #require(
            SedaSnapshotRenderer.renderBitmap(swatch, size: NSSize(width: 8, height: 8), windowAppearance: appearance))
        let c = try #require(rep.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
        return relativeLuminance(c)
    }

    static func relativeLuminance(_ c: NSColor) -> Double {
        func lin(_ v: CGFloat) -> Double {
            let v = Double(v)
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(c.redComponent) + 0.7152 * lin(c.greenComponent) + 0.0722 * lin(c.blueComponent)
    }
}

extension ThemeAppearanceTests {
    @MainActor
    @Test("Paused recording controls freeze both meters and the timer in both themes")
    func pausedRecordingControls() async throws {
        let state = AppState(isDemoMode: true)
        let start = Date().addingTimeInterval(-65)
        state.isRecording = true
        state.activeMeetingRecord = MeetingRecord(title: "Fixture", startedAt: start, status: .recording)
        state.activeMeetingTitle = "Fixture"
        state.captureStartedAt = start
        state.meetings = []
        await state.togglePause()
        let paused = try #require(state.pausedAt)
        #expect(paused >= start)
        try Self.expectFollowsTheme(
            MenuBarPopoverView(appState: state), size: NSSize(width: 296, height: 200), name: "popover-paused")
        try Self.expectFollowsTheme(
            RecordingPanelView(appState: state, animatesPulse: false, mover: nil, compact: true),
            size: NSSize(width: 44, height: 80), name: "recording-compact-paused")

        func snapshot(_ appearance: NSAppearance.Name) throws -> Data {
            let panel = RecordingPanelView(appState: state, animatesPulse: false)
            let image = try #require(
                SedaSnapshotRenderer.renderBitmap(
                    panel, size: NSSize(width: 340, height: 50), windowAppearance: appearance))
            return try #require(image.representation(using: .png, properties: [:]))
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            state.levelSnapshot = AudioLevelSnapshot(micRMS: 0, systemRMS: 0, durationSeconds: 65)
            state.activeMeetingTitle = "Fixture"
            // The fallback clock renders a fixed 01:05. The live clock must
            // use the pause instant even after wall time crosses the next second.
            state.captureStartedAt = nil
            let quiet = try snapshot(appearance)
            state.captureStartedAt = paused.addingTimeInterval(-65.99)
            state.levelSnapshot = AudioLevelSnapshot(micRMS: 0.8, systemRMS: 0.9, durationSeconds: 300)
            state.activeMeetingTitle = "Different meeting title"
            let loud = try snapshot(appearance)
            #expect(quiet == loud)
            state.scheduledEndPassed = true
            let ended = try snapshot(appearance)
            #expect(ended != loud)
            state.scheduledEndPassed = false
        }
        await state.togglePause()
        #expect(!state.isPaused)
        #expect(state.pausedDuration > 0)
    }

    @MainActor
    @Test("Transcript renders the fallback error and unmapped speakers in both themes")
    func incompleteTranscriptMetadata() throws {
        var meeting = MeetingRecord(title: "Fixture", startedAt: Date(), status: .failed)
        func transcript(_ record: MeetingRecord) -> TranscriptView {
            TranscriptView(meeting: record, onSeek: { _ in })
        }
        let size = NSSize(width: 500, height: 300)
        func render(_ appearance: NSAppearance.Name) throws -> Data {
            let image = try #require(
                SedaSnapshotRenderer.renderBitmap(
                    transcript(meeting), size: size, windowAppearance: appearance, fillsBackground: true))
            return try #require(image.representation(using: .png, properties: [:]))
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            meeting.lastError = nil
            let fallback = try render(appearance)
            meeting.lastError = "Transcription failed."
            let explicit = try render(appearance)
            #expect(fallback == explicit)
            meeting.lastError = "Fixture audio was missing."
            let detail = try render(appearance)
            #expect(detail != fallback)
        }
        meeting.lastError = nil
        meeting.status = .synced
        meeting.transcript = TranscriptResult(
            engineName: "fixture",
            utterances: [
                Utterance(
                    speakerId: "unmapped", startTime: 1, endTime: 4, text: "A speaker without a mapping", channel: 1)
            ], durationSeconds: 5)
        #expect(meeting.speakerMappings.isEmpty)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let unmapped = try render(appearance)
            meeting.speakerMappings = [
                SpeakerMapping(speakerId: "unmapped", displayName: "unmapped", confidence: 1, source: .manual)
            ]
            let confirmed = try render(appearance)
            #expect(unmapped == confirmed)
            meeting.speakerMappings[0].displayName = "Different name"
            let renamed = try render(appearance)
            #expect(renamed != unmapped)
            meeting.speakerMappings = [
                SpeakerMapping(speakerId: "unmapped", displayName: "unmapped", confidence: 0.3, source: .llm)
            ]
            let unconfirmed = try render(appearance)
            #expect(unconfirmed != unmapped)
            meeting.speakerMappings = []
        }
        try Self.expectFollowsTheme(transcript(meeting), size: size, name: "transcript-unmapped", fillsBackground: true)
    }
}
