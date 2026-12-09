import AppKit
import Foundation
import SedaCore
@testable import SedaUI
import SwiftUI
import Testing

/// Guard for the "unreadable on a Light Mode Mac" bug class.
///
/// Seda's UI is dark-only and draws every color from `SedaTheme`. On a Light Mode Mac the
/// `MenuBarExtra` panel ignores `.preferredColorScheme(.dark)`, so any semantic style
/// (`.secondary`, `Color.primary`, a `Text` with no foreground) turns near-black on the dark
/// card. Each state here must render pixel-identical on a dark host and a simulated light host.
@Suite("Views render identically on Light and Dark Mode hosts")
struct AppearanceIndependenceTests {
    @MainActor
    static func popoverStates() -> [(String, AppState)] {
        let now = Date()
        func base() -> AppState {
            let s = AppState(isDemoMode: true)
            s.upcomingEvents = [
                CalendarEventContext(eventId: "u1", accountEmail: "demo@example.com", calendarId: "primary", calendarName: "Work", title: "Design Review", startDate: now.addingTimeInterval(300), endDate: now.addingTimeInterval(2100))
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
        recording.levelSnapshot = AudioLevelSnapshot(micRMS: 0.2, systemRMS: 0.1, durationSeconds: 229, possibleSystemAudioPermissionDenied: true)
        let adHoc = base()
        adHoc.adHocPromptBundleId = "com.google.Chrome"
        let statuses = base()
        statuses.statusBannerMessage = "Test banner"
        statuses.meetings = [
            MeetingRecord(title: "Rec", startedAt: now, status: .recording),
            MeetingRecord(title: "Trans", startedAt: now, status: .transcribing),
            MeetingRecord(title: "Fail", startedAt: now, status: .failed, lastError: "API 401"),
            MeetingRecord(title: "Synced", startedAt: now, status: .synced)
        ]
        return [("idle", idle), ("empty", empty), ("recording", recording), ("adhoc", adHoc), ("statuses", statuses)]
    }

    @MainActor
    @Test("MenuBarPopoverView has no appearance-dependent colors in any state")
    func popoverIsAppearanceIndependent() throws {
        for (name, state) in Self.popoverStates() {
            try Self.expectIdentical(MenuBarPopoverView(appState: state), size: NSSize(width: 296, height: 420), name: "popover-\(name)")
        }
    }

    @MainActor
    @Test("RecordingPanelView has no appearance-dependent colors")
    func recordingPanelIsAppearanceIndependent() throws {
        let state = AppState(isDemoMode: true)
        state.isRecording = true
        state.activeMeetingTitle = "Eng Daily"
        state.levelSnapshot = AudioLevelSnapshot(micRMS: 0.2, systemRMS: 0.05, durationSeconds: 229)
        try Self.expectIdentical(RecordingPanelView(appState: state, animatesPulse: false).padding(10), size: NSSize(width: 320, height: 64), name: "recording-panel")
        state.scheduledEndPassed = true
        try Self.expectIdentical(RecordingPanelView(appState: state, animatesPulse: false).padding(10), size: NSSize(width: 400, height: 64), name: "recording-panel-meeting-over")
    }

    @MainActor
    @Test("TranscriptView has no appearance-dependent colors")
    func transcriptIsAppearanceIndependent() throws {
        for meeting in DemoFixtures.makeSampleMeetings() {
            try Self.expectIdentical(
                TranscriptView(meeting: meeting, onSeek: { _ in }, onRenameSpeaker: { _, _ in }),
                size: NSSize(width: 500, height: 300),
                name: "transcript-\(meeting.title)"
            )
        }
    }

    @MainActor
    static func expectIdentical<V: View>(_ view: V, size: NSSize, name: String) throws {
        let dark = try #require(SedaSnapshotRenderer.renderBitmap(view, size: size, windowAppearance: .darkAqua))
        let light = try #require(SedaSnapshotRenderer.renderBitmap(view, size: size, simulateLightHost: true))
        let diff = differingPixelCount(dark, light)
        if diff > 0, let dir = ProcessInfo.processInfo.environment["SEDA_APPEARANCE_DIFF_DIR"] {
            let url = URL(fileURLWithPath: dir)
            try? dark.representation(using: .png, properties: [:])?.write(to: url.appendingPathComponent("\(name)-dark.png"))
            try? light.representation(using: .png, properties: [:])?.write(to: url.appendingPathComponent("\(name)-light.png"))
        }
        #expect(diff == 0, "\(name): \(diff) pixels change with the host appearance. Use SedaTheme tokens, not semantic colors.")
    }

    static func differingPixelCount(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Int {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return Int.max }
        var count = 0
        for y in 0..<a.pixelsHigh {
            for x in 0..<a.pixelsWide {
                guard let ca = a.colorAt(x: x, y: y), let cb = b.colorAt(x: x, y: y) else { continue }
                let delta = abs(ca.redComponent - cb.redComponent) + abs(ca.greenComponent - cb.greenComponent) + abs(ca.blueComponent - cb.blueComponent)
                if delta > 0.03 { count += 1 }
            }
        }
        return count
    }
}
