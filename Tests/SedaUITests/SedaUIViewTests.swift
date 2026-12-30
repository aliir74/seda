import AppKit
import Foundation
import SedaCore
import SwiftUI
import Testing

@testable import SedaUI

@Suite("SedaUI Views, AudioPlayerController, and Snapshot rendering")
struct SedaUIViewTests {
    @MainActor
    @Test(
        "Renders MenuBarPopoverView, ReviewWindowView, SettingsView, TranscriptView, and AudioScrubberView across all states"
    )
    func rendersAllViewStates() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("seda-ui-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        // 1. Render full demo suite via SedaSnapshotRenderer
        let demoState = AppState(isDemoMode: true)
        #expect(SedaSnapshotRenderer.renderAll(appState: demoState, to: tmp))
        #expect(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("popover.png").path))
        #expect(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("review-before.png").path))
        #expect(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("review-after.png").path))
        #expect(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("settings.png").path))
        #expect(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("recording-panel.png").path))
        #expect(
            FileManager.default.fileExists(atPath: tmp.appendingPathComponent("recording-panel-meeting-over.png").path))

        // 2. MenuBarPopoverView: idle empty, upcoming event, ad-hoc prompt, recording + permission denied, all 5 meeting statuses
        let state = AppState(isDemoMode: true)
        state.meetings = []
        state.selectedMeetingId = nil
        SedaSnapshotRenderer.renderView(
            MenuBarPopoverView(appState: state), size: NSSize(width: 296, height: 260),
            to: tmp.appendingPathComponent("pop-empty.png"))
        SedaSnapshotRenderer.renderView(
            ReviewWindowView(appState: state), size: NSSize(width: 820, height: 560),
            to: tmp.appendingPathComponent("rev-empty.png"))

        let now = Date()
        state.upcomingEvents = [
            CalendarEventContext(
                eventId: "u1", accountEmail: "ali@ovou.com", calendarId: "primary", calendarName: "OVOU",
                title: "1-1 Reza", startDate: now.addingTimeInterval(300), endDate: now.addingTimeInterval(2100))
        ]
        state.meetings = [
            MeetingRecord(title: "Rec", startedAt: now, status: .recording),
            MeetingRecord(title: "Trans", startedAt: now, status: .transcribing),
            MeetingRecord(title: "Fail", startedAt: now, status: .failed, lastError: "API 401"),
            MeetingRecord(title: "Empty Synced", startedAt: now, status: .synced),
        ]
        state.statusBannerMessage = "Test banner"
        SedaSnapshotRenderer.renderView(
            MenuBarPopoverView(appState: state), size: NSSize(width: 296, height: 380),
            to: tmp.appendingPathComponent("pop-statuses.png"))

        state.adHocPromptBundleId = "com.google.Chrome"
        SedaSnapshotRenderer.renderView(
            MenuBarPopoverView(appState: state), size: NSSize(width: 296, height: 380),
            to: tmp.appendingPathComponent("pop-adhoc.png"))
        state.adHocPromptBundleId = nil

        state.isRecording = true
        state.levelSnapshot = AudioLevelSnapshot(
            micRMS: 0.2, systemRMS: 0, durationSeconds: 95, possibleSystemAudioPermissionDenied: true)
        SedaSnapshotRenderer.renderView(
            MenuBarPopoverView(appState: state), size: NSSize(width: 296, height: 380),
            to: tmp.appendingPathComponent("pop-denied.png"))
        state.isRecording = false

        // 3. TranscriptView empty states + RTL detection
        #expect(TranscriptView.containsPersianOrArabic("برای k8s-deployment"))
        #expect(!TranscriptView.containsPersianOrArabic("English only meeting"))
        for m in state.meetings {
            SedaSnapshotRenderer.renderView(
                TranscriptView(meeting: m, onSeek: { _ in }, onRenameSpeaker: { _, _ in }),
                size: NSSize(width: 500, height: 220),
                to: tmp.appendingPathComponent("tr-\(m.status.rawValue).png")
            )
        }

        // 4. AudioPlayerController & AudioScrubberView with real .m4a audio
        let m4aURL = tmp.appendingPathComponent("sample.m4a")
        let writer = try DualChannelWriter(outputURL: m4aURL, enableCrashJournal: false)
        let samples = (0..<Int(DualChannelWriter.sampleRate * 0.4)).map { Float(sin(Double($0) * 0.04) * 0.2) }
        writer.appendLeft(samples)
        writer.appendRight(samples)
        _ = try await writer.finish()

        let player = AudioPlayerController()
        player.load(audioPath: nil, fallbackDuration: 120)
        #expect(!player.hasAudioFile)
        #expect(player.duration == 120)

        player.load(audioPath: m4aURL.path, fallbackDuration: 120)
        #expect(player.hasAudioFile)
        player.seek(to: 0.2)
        #expect(player.currentTime >= 0.15)
        player.togglePlayPause()
        #expect(player.isPlaying)
        player.togglePlayPause()
        #expect(!player.isPlaying)
        SedaSnapshotRenderer.renderView(
            AudioScrubberView(player: player, seed: UUID()),
            size: NSSize(width: 520, height: 54),
            to: tmp.appendingPathComponent("scrubber.png")
        )
        player.stop()

        // 5. SpeakerAvatar & SedaTheme edge cases
        _ = SedaTheme.speakerColor(for: "ch0_local", needsConfirmation: false)
        _ = SedaTheme.speakerColor(for: "ch1_speaker_0", needsConfirmation: true)
        _ = SedaTheme.speakerColor(for: "ch1_speaker_1", needsConfirmation: false)
        SedaSnapshotRenderer.renderView(
            HStack {
                SpeakerAvatar(name: "Ali", color: SedaTheme.indigoText)
                SpeakerAvatar(name: "Amir Zare", color: SedaTheme.mintText)
                SpeakerAvatar(name: "", color: SedaTheme.amberText)
            },
            size: NSSize(width: 120, height: 40),
            to: tmp.appendingPathComponent("avatars.png")
        )

        // 6. SettingsView across all tabs + needsReauth + retention modes
        demoState.config.googleAccounts = [GoogleAccountConfig(email: "ali@ovou.com", needsReauth: true)]
        demoState.config.automation = MeetingAutomationSettings(
            enabled: true, target: .claudeCode, launchCommand: "claude")
        for tab in 0...5 {
            SedaSnapshotRenderer.renderView(
                SettingsView(appState: demoState, initialTab: tab),
                size: NSSize(width: 740, height: 500),
                to: tmp.appendingPathComponent("settings-tab-\(tab).png")
            )
        }
        demoState.config.audioRetentionMode = .appSupport(retentionDays: 30)
        SedaSnapshotRenderer.renderView(
            SettingsView(appState: demoState, initialTab: 2), size: NSSize(width: 740, height: 500),
            to: tmp.appendingPathComponent("settings-appsup.png"))
        demoState.config.audioRetentionMode = .deleteAfterTranscription
        SedaSnapshotRenderer.renderView(
            SettingsView(appState: demoState, initialTab: 2), size: NSSize(width: 740, height: 500),
            to: tmp.appendingPathComponent("settings-del.png"))

        // 7. ReviewWindowView search filter & speakerRenamePopover
        let searchState = AppState(isDemoMode: true)
        let reviewView = ReviewWindowView(appState: searchState, initialSearchText: "Payam")
        SedaSnapshotRenderer.renderView(
            reviewView, size: NSSize(width: 960, height: 620), to: tmp.appendingPathComponent("review-search.png"))
        if let m = searchState.meetings.first, let spk = m.speakerMappings.last {
            SedaSnapshotRenderer.renderView(
                reviewView.speakerRenamePopover(mapping: spk, meeting: m),
                size: NSSize(width: 240, height: 260),
                to: tmp.appendingPathComponent("speaker-popover.png")
            )
        }
    }
}
