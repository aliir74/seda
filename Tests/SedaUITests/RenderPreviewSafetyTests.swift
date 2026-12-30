import Foundation
import SedaCore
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
