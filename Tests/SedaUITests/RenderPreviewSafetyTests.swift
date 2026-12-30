import AppKit
import Foundation
import SedaCore
import SwiftUI
import Testing

@testable import SedaUI

/// `--render-preview` must never touch the real config or meetings (2026-12-10 incident).
@Suite("Render preview runs only on demo data")
struct RenderPreviewSafetyTests {
    @Test("--render-preview and --demo launch in demo mode; a plain launch does not")
    func launchFlags() {
        #expect(SedaLaunchMode.isDemo(arguments: ["SedaApp", "--render-preview", "/tmp/out"]))
        #expect(SedaLaunchMode.isDemo(arguments: ["SedaApp", "--demo-skip", "--render-preview", "/tmp/out"]))
        #expect(SedaLaunchMode.isDemo(arguments: ["SedaApp", "--demo"]))
        #expect(!SedaLaunchMode.isDemo(arguments: ["SedaApp"]))
        #expect(!SedaLaunchMode.isDemo(arguments: ["SedaApp", "--demo-skip"]))
    }

    @MainActor
    @Test("renderAll refuses a real AppState and leaves its meetings and folder untouched")
    func renderAllRefusesRealState() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("seda-render-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = MeetingStore(baseDirectory: tmp.appendingPathComponent("meetings"))
        let meeting = MeetingRecord(
            title: "Eng Daily",
            startedAt: Date(),
            status: .needsReview,
            speakerMappings: [
                SpeakerMapping(
                    speakerId: "ch1_speaker_2", displayName: "Speaker 3", confidence: 0, source: .deterministic)
            ]
        )
        try await store.save(meeting)
        let secrets = InMemorySecretStore()
        let oauth = GoogleOAuthClient(secrets: secrets)
        let state = AppState(
            isDemoMode: false,
            configManager: ConfigManager(configURL: tmp.appendingPathComponent("config.json")),
            secrets: secrets,
            store: store,
            audioEngine: AudioCaptureEngine(),
            oauthClient: oauth,
            calendarService: GoogleCalendarService(oauth: oauth, secrets: secrets),
            callMonitor: CallAudioMonitor(),
            detector: MeetingDetector(),
            pipeline: MeetingPipeline(store: store, sttProvider: RenderSafetyNoSTT(), llmProviderFactory: { _ in nil }),
            stagingDirectory: tmp.appendingPathComponent("staging"),
            autoBootstrap: false
        )
        state.meetings = [meeting]
        let out = tmp.appendingPathComponent("out")

        #expect(!SedaSnapshotRenderer.renderAll(appState: state, to: out))
        #expect(!FileManager.default.fileExists(atPath: out.path))
        #expect(state.meetings.first?.speakerMappings.first?.displayName == "Speaker 3")
        #expect(state.isRecording == false)
    }
}

private struct RenderSafetyNoSTT: STTProvider {
    let engineName = "none"
    func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult {
        TranscriptResult(engineName: engineName, utterances: [], durationSeconds: 0)
    }
}

extension RenderPreviewSafetyTests {
    @MainActor @Test("A preview cannot report success when an image path is a directory")
    func blockedPreviewOutput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let collision = root.appendingPathComponent("settings-light.png")
        try FileManager.default.createDirectory(at: collision, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(isDemoMode: true)
        let first = try #require(state.meetings.first)
        state.renameSpeaker(meetingId: first.id, speakerId: "ch1_speaker_2", newName: "Original speaker")
        let meetings = state.meetings
        let prompt = AppState.demoLiveEvent(endingIn: 60)
        let levels = AudioLevelSnapshot(micRMS: 0.3, systemRMS: 0.2, durationSeconds: 42)
        state.isRecording = true
        state.scheduledEndPassed = true
        state.scheduledPromptEvent = prompt
        state.activeMeetingTitle = "Original"
        state.levelSnapshot = levels
        #expect(!SedaSnapshotRenderer.renderAll(appState: state, to: root))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("review-light.png").path))
        #expect(state.meetings == meetings)
        #expect(state.isRecording)
        #expect(state.scheduledEndPassed)
        #expect(state.scheduledPromptEvent == prompt)
        #expect(state.activeMeetingTitle == "Original")
        #expect(state.levelSnapshot == levels)
        let swatch = Color.clear
        let size = NSSize(width: 8, height: 8)
        #expect(!SedaSnapshotRenderer.renderView(swatch, size: size, to: collision))
        #expect(SedaSnapshotRenderer.renderView(swatch, size: size, to: root.appendingPathComponent("single.png")))
        #expect(try collision.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
    }
}

extension RenderPreviewSafetyTests {
    @Test func previewRequiresAnOutputDirectory() {
        for args in [[], ["--render-preview"], ["--render-preview", ""], ["--render-preview", "--demo"]] {
            #expect(SedaLaunchMode.previewDirectory(arguments: args) == nil)
        }
        let url = SedaLaunchMode.previewDirectory(arguments: ["--demo", "--render-preview", "/tmp/Preview Images"])
        #expect(url?.path == "/tmp/Preview Images")
        #expect(url?.hasDirectoryPath == true)
    }

    @MainActor @Test func demoWindowStartsOffscreen() throws {
        _ = NSApplication.shared
        let state = AppState(isDemoMode: true)
        let window = SedaLaunchMode.demoWindow(appState: state)
        defer { window.contentViewController = nil }
        #expect(!window.isVisible)
        #expect(!window.isKeyWindow)
        #expect(window.title == "Seda")
        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(window.titleVisibility == .hidden)
        #expect(window.titlebarAppearsTransparent)
        #expect(window.isMovableByWindowBackground)
        #expect(!window.isReleasedWhenClosed)
        let view = try #require(window.contentViewController?.view)
        #expect(view.frame.size == NSSize(width: 960, height: 640))
    }
}
