import Foundation
import SedaCore
import ServiceManagement
import SwiftUI
import Testing

@testable import SedaUI

private struct StubSTT: STTProvider {
    let engineName = "stub-scribe"
    func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult {
        TranscriptResult(
            engineName: engineName,
            utterances: [
                Utterance(speakerId: "ch0_local", startTime: 1, endTime: 4, text: "Test utterance", channel: 0)
            ],
            durationSeconds: 10
        )
    }
}

private actor MockAudioCapture: AudioCapturing {
    var isRecording: Bool = false
    var lastOutputURL: URL?
    var shouldFailStart: Bool = false

    func startRecording(to outputURL: URL) async throws {
        if shouldFailStart { throw AudioCaptureError.engineAlreadyRunning }
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mock-m4a".utf8).write(to: outputURL)
        lastOutputURL = outputURL
        isRecording = true
    }

    func loseOutput() { lastOutputURL = nil }
    private(set) var startedIDs: [UUID] = []
    private(set) var pauseIDs: [UUID] = []

    func startRecording(to outputURL: URL, recordingID: UUID) async throws {
        try await startRecording(to: outputURL)
        startedIDs.append(recordingID)
    }

    func setPaused(_ paused: Bool, recordingID: UUID) async {
        pauseIDs.append(recordingID)
        await setPaused(paused)
    }

    private var pauseHandler: (@Sendable (Bool) async -> Void)?
    func onPause(_ handler: @escaping @Sendable (Bool) async -> Void) { pauseHandler = handler }
    func setPaused(_ paused: Bool) async {
        await pauseHandler?(paused)
    }
    func currentLevels() async -> AudioLevelSnapshot {
        AudioLevelSnapshot(micRMS: 0.1, systemRMS: 0.1, durationSeconds: 12)
    }

    func stopRecording() async throws -> URL {
        isRecording = false
        guard let lastOutputURL else { throw AudioCaptureError.notRecording }
        return lastOutputURL
    }
}

private final class StubCalHTTP: HTTPClient, @unchecked Sendable {
    let invalidGrant: Bool
    init(invalidGrant: Bool) { self.invalidGrant = invalidGrant }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!.absoluteString
        if request.url?.path == "/oauth2/v2/userinfo" {
            return (
                Data(#"{"email":"test@example.invalid"}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        if url.contains("oauth2.googleapis.com/token") {
            if invalidGrant {
                return (
                    Data(#"{"error":"invalid_grant"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                )
            }
            if String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("grant_type=authorization_code") {
                return (
                    Data(#"{"access_token":"tok","expires_in":3600,"refresh_token":"test-refresh"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            return (
                Data(#"{"access_token":"tok","expires_in":3600}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let body = """
            {"summary":"OVOU","items":[{"id":"e1","summary":"Live Sync","start":{"dateTime":"2026-12-08T18:00:00Z"},"end":{"dateTime":"2026-12-08T18:30:00Z"}}]}
            """
        return (
            Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
    }
    func upload(for request: URLRequest, fromFile fileURL: URL) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request)
    }
}

private final class MockAutomationLauncher: MeetingAutomationLaunching, @unchecked Sendable {
    private let lock = NSLock()
    let failure: Error?
    private(set) var launched: [(MeetingRecord, MeetingAutomationSettings)] = []
    init(failure: Error? = nil) { self.failure = failure }

    func launch(meeting: MeetingRecord, settings: MeetingAutomationSettings) async throws -> MeetingAutomationResult {
        lock.withLock { launched.append((meeting, settings)) }
        if let failure { throw failure }
        return MeetingAutomationResult(target: settings.target, output: "http://127.0.0.1:3773/p/t")
    }
}

@MainActor
final class NoteWorkspaceSpy: MeetingNoteWorkspace {
    var handler: URL?
    var lookups: [URL] = []
    var opened: [URL] = []
    var selections: [[URL]] = []

    func urlForApplication(toOpen url: URL) -> URL? {
        lookups.append(url)
        return handler
    }

    func open(_ url: URL) -> Bool {
        opened.append(url)
        return true
    }

    func activateFileViewerSelecting(_ urls: [URL]) {
        selections.append(urls)
    }
}

private struct IdleCallMonitor: CallAudioMonitoring {
    var onPoll: @Sendable () -> Void = {}
    func activeCallProcesses() -> [ActiveCallProcess] {
        onPoll()
        return []
    }
}

@Suite("AppState unit and interaction tests")
struct SedaUIAppStateTests {
    @MainActor
    private func recordingFixture(
        in tmp: URL, calendar: (any CalendarEventsProviding)? = nil, detector: MeetingDetector = MeetingDetector(),
        secretStore: (any SecretStore)? = nil, monitor: IdleCallMonitor = IdleCallMonitor(), autoBootstrap: Bool = false
    ) -> (
        AppState, MeetingStore, MockAudioCapture, any SecretStore, ConfigManager, MeetingPipeline
    ) {
        let secrets =
            secretStore
            ?? InMemorySecretStore(initial: [
                .googleClientSecret: "sec",
                .googleRefreshToken(accountEmail: "ali@ovou.com"): "ref",
            ])
        let store = MeetingStore(baseDirectory: tmp.appendingPathComponent("store"))
        let cfgMgr = ConfigManager(configURL: tmp.appendingPathComponent("config.json"))
        let mockAudio = MockAudioCapture()
        let calHTTP = StubCalHTTP(invalidGrant: false)
        let oauth = GoogleOAuthClient(http: calHTTP, secrets: secrets) { authorization in
            // Simulate the browser callback without opening a browser or contacting Google.
            let items = URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard let redirect = items.first(where: { $0.name == "redirect_uri" })?.value,
                let state = items.first(where: { $0.name == "state" })?.value,
                var callback = URLComponents(string: redirect), callback.scheme == "http",
                callback.host == "127.0.0.1", callback.port != nil, callback.path == "/oauth2callback"
            else {
                Issue.record("Expected a local OAuth callback")
                return
            }
            callback.queryItems = [
                URLQueryItem(name: "code", value: "fake"), URLQueryItem(name: "state", value: state),
            ]
            guard let url = callback.url else {
                Issue.record("Invalid callback URL")
                return
            }
            // The listener may close the connection before returning its HTML response.
            _ = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 3))
        }
        let cal = GoogleCalendarService(http: calHTTP, oauth: oauth, secrets: secrets)
        let pipeline = MeetingPipeline(store: store, sttProvider: StubSTT(), llmProviderFactory: { _ in nil })

        let state = AppState(
            isDemoMode: false,
            configManager: cfgMgr,
            secrets: secrets,
            store: store,
            audioEngine: mockAudio,
            oauthClient: oauth,
            calendarService: calendar ?? cal,
            callMonitor: monitor,
            detector: detector,
            pipeline: pipeline,
            stagingDirectory: tmp.appendingPathComponent("staging"),
            autoBootstrap: autoBootstrap
        )
        state.config.defaultOutputFolder = tmp.appendingPathComponent("vault").path
        return (state, store, mockAudio, secrets, cfgMgr, pipeline)
    }

    @MainActor
    @Test(
        "Calendar connection persists the account and preserves calendar choices on reauthorization",
        arguments: [false, true])
    func calendarConnection(reconnecting: Bool) async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (state, _, _, secrets, _, _) = recordingFixture(in: tmp)
        state.config.googleClientId = ""
        state.connectGoogleAccount()
        for _ in 0..<100 {
            if state.statusBannerMessage != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(state.statusBannerMessage == GoogleOAuthError.missingClientCredentials.localizedDescription)
        #expect(state.config.googleAccounts.isEmpty)
        state.statusBannerMessage = nil
        state.config.googleClientId = "test-client"
        var expected = GoogleAccountConfig(email: "test@example.invalid")
        if reconnecting {
            expected = GoogleAccountConfig(
                email: "Test@Example.invalid", displayName: "Demo", selectedCalendarIds: ["work"], needsReauth: true)
            state.config.googleAccounts = [expected]
            expected.needsReauth = false
        }
        state.connectGoogleAccount()
        let file = tmp.appendingPathComponent("config.json")
        for _ in 0..<300 {
            if state.statusBannerMessage != nil
                || (!state.upcomingEvents.isEmpty && FileManager.default.fileExists(atPath: file.path))
            {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(state.statusBannerMessage == nil)
        #expect(state.config.googleAccounts == [expected])
        #expect(state.upcomingEvents.map(\.calendarId) == expected.selectedCalendarIds)
        let saved = try await ConfigManager(configURL: file).load()
        #expect(saved.googleAccounts == [expected])
        #expect(try secrets.get(.googleRefreshToken(accountEmail: "test@example.invalid")) == "test-refresh")
        #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("test-refresh"))
    }

    @MainActor @Test
    func speakerWarningLifecycle() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (state, _, _, _, _, _) = recordingFixture(in: tmp)
        await state.beginCapture(title: "Warning", event: nil)
        let id = try #require(state.activeMeetingRecord?.id)
        let other = UUID()
        state.reportSpeakerEdit(other, message: "Keep this warning")
        state.reportSpeakerEdit(id, message: "Busy")
        await state.endCaptureAndProcess()
        #expect(state.meetings.first?.status == .synced)
        #expect(state.speakerEditMessages[id] == nil)
        #expect(state.statusBannerMessage == nil)
        state.reportSpeakerEdit(id, message: "Previous error")
        state.statusBannerMessage = "Calendar"
        state.retranscribe(meetingId: id)
        for _ in 0..<200 {
            if state.speakerEditMessages[id] == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.speakerEditMessages == [other: "Keep this warning"])
        #expect(state.statusBannerMessage == "Calendar")
    }

    @MainActor
    @Test("Missing audio fails processing and retry without publishing a note")
    func missingAudioOnStopAndRetry() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let (state, store, mockAudio, _, _, _) = recordingFixture(in: tmp)
        await state.beginCapture(title: "Missing audio", event: nil)
        let id = try #require(state.activeMeetingRecord?.id)
        let audio = try #require(await mockAudio.lastOutputURL)
        try #require(
            audio.deletingLastPathComponent().standardizedFileURL.path
                == tmp.appendingPathComponent("staging").standardizedFileURL.path)
        try FileManager.default.moveItem(at: audio, to: tmp.appendingPathComponent("displaced.m4a"))
        await state.endCaptureAndProcess()
        let reason = STTError.emptyAudio.localizedDescription
        #expect(state.statusBannerMessage == "Transcription failed: " + reason)
        #expect(state.meetings.first?.status == .failed)
        let original = try #require(try await store.load(id: id))
        #expect(original.status == .failed)
        #expect(original.audioPath == audio.path)
        #expect(original.markdownPath == nil)

        state.retranscribe(meetingId: id)
        for _ in 0..<150 {
            if state.statusBannerMessage == "Re-transcribe failed: " + reason { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(state.statusBannerMessage == "Re-transcribe failed: " + reason)
        let retry = try #require(try await store.load(id: id))
        #expect(retry.status == .failed)
        #expect(retry.lastError == reason)
        #expect(retry.markdownPath == nil)
    }

    @MainActor
    @Test("AppState full recording start/stop -> pipeline -> vault export and calendar refresh / invalidGrant")
    func appStateRecordingAndCalendar() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let (state, store, mockAudio, secrets, cfgMgr, pipeline) = recordingFixture(in: tmp)
        state.config.googleClientId = "cid"
        state.config.googleAccounts = [GoogleAccountConfig(email: "ali@ovou.com")]
        state.saveConfig()

        // Calendar refresh populates upcomingEvents
        await state.refreshCalendarEvents()
        #expect(state.upcomingEvents.count == 1)

        // Start recording -> stop -> pipeline exports to vault (deterministic async calls)
        await state.beginCapture(title: "Live Sync", event: state.upcomingEvents.first)
        #expect(state.isRecording)
        await state.endCaptureAndProcess()
        #expect(!state.isRecording)
        #expect(state.meetings.first?.status == .synced)
        #expect(state.meetings.first?.markdownPath != nil)

        let previous = try #require(state.meetings.first?.id)
        state.retranscribe(meetingId: UUID())
        for _ in 0..<150 {
            if state.statusBannerMessage?.hasPrefix("Re-transcribe failed:") == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(state.statusBannerMessage == "Re-transcribe failed: " + STTError.emptyAudio.localizedDescription)
        #expect(state.meetings.first?.id == previous)
        state.statusBannerMessage = nil

        // An old notification must not stop the new recording.
        state.adHocPromptBundleId = "com.google.Chrome"
        state.acceptAdHocPrompt()
        #expect(state.adHocPromptBundleId == nil)
        for _ in 0..<150 {
            if state.isRecording { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let current = try #require(state.activeMeetingRecord?.id)
        #expect(current != previous)
        state.stopRecording(ifRecordingId: previous.uuidString)
        try await Task.sleep(for: .milliseconds(100))
        #expect(state.activeMeetingRecord?.id == current)
        #expect(await mockAudio.isRecording)
        state.stopRecording(ifRecordingId: current.uuidString)
        for _ in 0..<250 {
            if state.meetings.contains(where: { $0.id == current && $0.status == .synced }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!state.isRecording)
        #expect(await !mockAudio.isRecording)
        #expect(state.meetings.filter { $0.status == .synced }.count == 2)

        // The engine fails to stop and returns no output URL.
        state.startManualRecording()
        for _ in 0..<150 {
            if state.isRecording { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let interrupted = try #require(state.activeMeetingRecord?.id)
        await mockAudio.loseOutput()
        await state.endCaptureAndProcess()
        let failed = try #require(try await store.load(id: interrupted))
        #expect(failed.status == .failed)
        #expect(failed.lastError == AudioCaptureError.notRecording.localizedDescription)
        #expect(failed.markdownPath == nil)
        #expect(state.statusBannerMessage == "Recording failed: " + AudioCaptureError.notRecording.localizedDescription)
        #expect(!state.isRecording)

        // invalid_grant marks account needsReauth = true
        let expiredHTTP = StubCalHTTP(invalidGrant: true)
        let expiredOAuth = GoogleOAuthClient(http: expiredHTTP, secrets: secrets)
        let expiredCal = GoogleCalendarService(http: expiredHTTP, oauth: expiredOAuth, secrets: secrets)
        let state2 = AppState(
            isDemoMode: false,
            configManager: cfgMgr,
            secrets: secrets,
            store: store,
            audioEngine: mockAudio,
            oauthClient: expiredOAuth,
            calendarService: expiredCal,
            callMonitor: IdleCallMonitor(),
            detector: MeetingDetector(),
            pipeline: pipeline,
            stagingDirectory: tmp.appendingPathComponent("staging"),
            autoBootstrap: false
        )
        state2.config.googleClientId = "cid"
        state2.config.googleAccounts = [GoogleAccountConfig(email: "ali@ovou.com")]
        await state2.refreshCalendarEvents()
        #expect(state2.config.googleAccounts.first?.needsReauth == true)
    }

    @MainActor
    @Test("AppState manages config, secrets, accounts, speaker rename, ad-hoc prompts, and Obsidian URL encoding")
    func appStateCoreOperations() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let secrets = InMemorySecretStore()
        let store = MeetingStore(baseDirectory: tmp.appendingPathComponent("store"))
        let cfgMgr = ConfigManager(configURL: tmp.appendingPathComponent("config.json"))
        let oauth = GoogleOAuthClient(secrets: secrets)
        let cal = GoogleCalendarService(oauth: oauth, secrets: secrets)
        let pipeline = MeetingPipeline(store: store, sttProvider: StubSTT(), llmProviderFactory: { _ in nil })

        let state = AppState(
            isDemoMode: false,
            configManager: cfgMgr,
            secrets: secrets,
            store: store,
            audioEngine: AudioCaptureEngine(),
            oauthClient: oauth,
            calendarService: cal,
            callMonitor: IdleCallMonitor(),
            detector: MeetingDetector(),
            pipeline: pipeline,
            stagingDirectory: tmp.appendingPathComponent("staging"),
            autoBootstrap: false
        )

        // Secrets save, load, and delete
        state.saveSecret("el_123", for: .elevenLabsAPIKey)
        #expect(state.loadSecret(.elevenLabsAPIKey) == "el_123")
        state.saveSecret("", for: .elevenLabsAPIKey)
        #expect(state.loadSecret(.elevenLabsAPIKey) == "")

        // Config save + account disconnect
        let acc = GoogleAccountConfig(email: "ali@ovou.com")
        state.config.googleAccounts = [acc]
        state.saveSecret("ref", for: .googleRefreshToken(accountEmail: "ali@ovou.com"))
        state.disconnectGoogleAccount(acc)
        #expect(state.config.googleAccounts.isEmpty)
        #expect(state.loadSecret(.googleRefreshToken(accountEmail: "ali@ovou.com")) == "")

        // Upcoming event selection
        let now = Date()
        let past = CalendarEventContext(
            eventId: "p", accountEmail: "a@b.com", calendarId: "primary", calendarName: "OVOU", title: "Past",
            startDate: now.addingTimeInterval(-7200), endDate: now.addingTimeInterval(-3600))
        let future = CalendarEventContext(
            eventId: "f", accountEmail: "a@b.com", calendarId: "primary", calendarName: "OVOU", title: "Next",
            startDate: now.addingTimeInterval(600), endDate: now.addingTimeInterval(2400))
        state.upcomingEvents = [past, future]
        #expect(state.nextUpcomingEvent?.eventId == "f")

        // Ad-hoc dismiss
        state.adHocPromptBundleId = "com.google.Chrome"
        state.dismissAdHocPrompt()
        #expect(state.adHocPromptBundleId == nil)

        // Bootstrap with a simulated interrupted .seda-pcm journal in staging
        let stagingDir = tmp.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let m4a = stagingDir.appendingPathComponent("\(UUID().uuidString).m4a")
        let writer = try DualChannelWriter(outputURL: m4a, enableCrashJournal: true)
        let halfSec = [Float](repeating: 0.15, count: Int(DualChannelWriter.sampleRate * 0.4))
        writer.appendLeft(halfSec)
        writer.appendRight(halfSec)
        writer.flushJournalSync()

        await state.bootstrap()
        #expect(state.statusBannerMessage?.contains("Recovered 1") == true)
        #expect(state.meetings.count == 1)

        // Rename speaker on persisted meeting
        let meetingId = try #require(state.meetings.first?.id)
        state.renameSpeaker(meetingId: meetingId, speakerId: "ch1_speaker_0", newName: "Reza")
        // The main actor may be busy rendering other tests. Wait for the
        // rename task to publish the saved meeting before checking disk.
        for _ in 0..<100 {
            let meeting = state.meetings.first { $0.id == meetingId }
            if meeting?.resolvedSpeakerName(for: "ch1_speaker_0") == "Reza" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let reloaded = try await store.load(id: meetingId)
        #expect(reloaded?.resolvedSpeakerName(for: "ch1_speaker_0") == "Reza")

        // Demo mode guards
        let demo = AppState(isDemoMode: true)
        demo.connectGoogleAccount()
        #expect(demo.statusBannerMessage?.contains("--demo") == true)
        demo.retranscribe(meetingId: demo.meetings[0].id)
        #expect(demo.statusBannerMessage?.contains("--demo") == true)
        demo.renameSpeaker(meetingId: demo.meetings[0].id, speakerId: "ch1_speaker_2", newName: "Payam")
        #expect(demo.meetings[0].status == .synced)
    }

    @MainActor
    @Test("A finished recording is sent to the agent only when automation is on; failures show a banner")
    func meetingAutomationAfterRecording() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        func makeState(_ launcher: MockAutomationLauncher) -> AppState {
            let secrets = InMemorySecretStore()
            let store = MeetingStore(baseDirectory: tmp.appendingPathComponent("store-\(UUID().uuidString)"))
            let oauth = GoogleOAuthClient(secrets: secrets)
            let state = AppState(
                isDemoMode: false,
                configManager: ConfigManager(configURL: tmp.appendingPathComponent("config-\(UUID().uuidString).json")),
                secrets: secrets,
                store: store,
                audioEngine: MockAudioCapture(),
                oauthClient: oauth,
                calendarService: GoogleCalendarService(oauth: oauth, secrets: secrets),
                callMonitor: IdleCallMonitor(),
                detector: MeetingDetector(),
                pipeline: MeetingPipeline(store: store, sttProvider: StubSTT(), llmProviderFactory: { _ in nil }),
                stagingDirectory: tmp.appendingPathComponent("staging"),
                autoBootstrap: false,
                automationLauncher: launcher
            )
            state.config.defaultOutputFolder = tmp.appendingPathComponent("vault").path
            return state
        }

        // Off by default: nothing launches.
        let idle = MockAutomationLauncher()
        let offState = makeState(idle)
        await offState.beginCapture(title: "Standup", event: nil)
        await offState.endCaptureAndProcess()
        #expect(idle.launched.isEmpty)

        // On: the processed meeting (with its exported note) goes to the launcher once.
        let launcher = MockAutomationLauncher()
        let onState = makeState(launcher)
        onState.config.automation = MeetingAutomationSettings(
            enabled: true, target: .t3Code, prompt: "/finish-meeting {{transcript_path}}")
        await onState.beginCapture(title: "1-1 Reza", event: nil)
        await onState.endCaptureAndProcess()
        #expect(launcher.launched.count == 1)
        #expect(launcher.launched.first?.0.markdownPath != nil)
        #expect(launcher.launched.first?.1.target == .t3Code)
        #expect(onState.statusBannerMessage == nil)

        // Launch failure surfaces in the banner.
        let broken = MockAutomationLauncher(
            failure: MeetingAutomationError.commandFailed(exitCode: 127, message: "not found"))
        let failState = makeState(broken)
        failState.config.automation = MeetingAutomationSettings(enabled: true, target: .codex)
        await failState.beginCapture(title: "Sync", event: nil)
        await failState.endCaptureAndProcess()
        #expect(failState.statusBannerMessage?.contains("Codex (Terminal) launch failed") == true)
    }
}

extension SedaUIAppStateTests {
    @MainActor private func expectSavedConfig(
        _ expected: SedaConfig, at file: URL, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        for _ in 0..<100 {
            if let data = try? Data(contentsOf: file),
                try JSONDecoder().decode(SedaConfig.self, from: data) == expected
            {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Settings edit was not saved", sourceLocation: sourceLocation)
    }

    @MainActor @Test
    func folderSelectionSavesOnlyTheChosenSetting() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (state, _, _, _, _, _) = recordingFixture(in: tmp)
        let view = SettingsView(appState: state)
        let file = tmp.appendingPathComponent("config.json")
        var expected = state.config
        for (key, name) in [
            (\SedaConfig.defaultOutputFolder, "Meeting notes"), (\SedaConfig.automation.workingDirectory, "Tools"),
        ] {
            let panel = FolderPanelSpy()
            let folder = tmp.appendingPathComponent(name)
            panel.url = folder
            let select = view.folderAction(key, choose: SettingsView.folderPicker { panel })
            select()
            #expect(state.config == expected)
            panel.response = .OK
            panel.url = nil
            select()
            #expect(state.config == expected)
            panel.url = folder
            select()
            expected[keyPath: key] = folder.path
            #expect(state.config == expected)
            try await expectSavedConfig(expected, at: file)
        }
    }

    @MainActor @Test
    func clearingCommandOverridesRestoresDefaults() {
        let state = AppState(isDemoMode: true)
        let view = SettingsView(appState: state)
        let hook = view.commandBinding(\.postExportHookCommand)
        let launch = view.commandBinding(\.automation.launchCommand)
        hook.wrappedValue = "example-hook"
        launch.wrappedValue = "example-launch"
        #expect(state.config.postExportHookCommand == "example-hook")
        #expect(launch.wrappedValue == "example-launch")
        hook.wrappedValue = ""
        #expect(state.config.postExportHookCommand == nil)
        #expect(hook.wrappedValue == "")
        #expect(state.config.automation.launchCommand == "example-launch")
        launch.wrappedValue = ""
        #expect(state.config.automation.launchCommand == nil)
    }

    @MainActor @Test
    func retentionRequiresExplicitDeleteSelection() {
        let state = AppState(isDemoMode: true)
        let binding = SettingsView(appState: state).audioRetentionBinding
        state.config.audioRetentionMode = .appSupport(retentionDays: 90)
        #expect(binding.wrappedValue == 1)
        binding.wrappedValue = -1
        #expect(state.config.audioRetentionMode == .appSupport(retentionDays: 90))
        binding.wrappedValue = 0
        #expect(state.config.audioRetentionMode == .nextToTranscript)
        binding.wrappedValue = 1
        #expect(state.config.audioRetentionMode == .appSupport(retentionDays: 30))
        binding.wrappedValue = 2
        #expect(state.config.audioRetentionMode == .deleteAfterTranscription)
        #expect(binding.wrappedValue == 2)
    }

    @MainActor @Test
    func settingsEditsPersist() async throws {
        let app = NSApplication.shared
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        struct ReadOnlySecrets: SecretStore {
            func get(_ key: SecretKey) throws -> String? { key == .llmAPIKey(.gemini) ? "fixture" : "initial" }
            func set(_ value: String, for key: SecretKey) throws {
                Issue.record("Settings rewrote a loaded credential")
            }
            func delete(_ key: SecretKey) throws { Issue.record("Settings deleted a loaded credential") }
        }
        let (state, _, _, secrets, _, _) = recordingFixture(in: tmp, secretStore: ReadOnlySecrets())
        let file = tmp.appendingPathComponent("config.json")
        state.config.googleAccounts = [GoogleAccountConfig(email: "demo@example.org", needsReauth: true)]
        state.config.routingRules = [
            RoutingRule(
                name: "Home", accountEmail: "demo@example.org", titleRegex: nil, outputFolder: NSHomeDirectory()),
            RoutingRule(name: "Other", accountEmail: nil, titleRegex: nil, outputFolder: tmp.path),
        ]
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 500),
            styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        func show(_ tab: Int) {
            window.contentView = NSHostingView(rootView: SettingsView(appState: state, initialTab: tab))
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        func checkEdit(_ edit: (inout SedaConfig) -> Void, sourceLocation: SourceLocation = #_sourceLocation)
            async throws
        {
            let previous = state.config
            // Restore process-wide appearance before yielding to another test.
            let appearance = app.appearance
            edit(&state.config)
            if previous.appearance != state.config.appearance { app.appearance = appearance }
            #expect(previous != state.config, sourceLocation: sourceLocation)
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await expectSavedConfig(state.config, at: file, sourceLocation: sourceLocation)
        }
        show(0)
        try await checkEdit { $0.appearance = .dark }
        try await checkEdit { $0.userDisplayName = "Demo" }
        try await checkEdit { $0.scheduledMeetingStart = .autoStart }
        try await checkEdit { $0.promptAdHocCalls.toggle() }
        show(1)
        try await checkEdit { $0.googleClientId = "fixture-id" }
        state.config.googleAccounts = []
        show(1)
        show(2)
        try await checkEdit { $0.defaultOutputFolder = tmp.appendingPathComponent("notes").path }
        show(3)
        try await checkEdit { $0.stt.modelId = "fixture-model" }
        try await checkEdit { $0.llm.provider = .gemini }
        try await checkEdit { $0.llm.model = "demo" }
        try await checkEdit { $0.llm.enableSummaryByDefault.toggle() }
        show(4)
        try await checkEdit { $0.automation.enabled.toggle() }
        try await checkEdit { $0.automation.target = .codex }
        try await checkEdit { $0.automation.workingDirectory = tmp.path }
        try await checkEdit { $0.automation.prompt = "Example" }
        #expect(try secrets.get(.llmAPIKey(.gemini)) == "fixture")
        #expect(!window.isVisible)
        #expect(state.statusBannerMessage == nil)
    }
}

extension SedaUIAppStateTests {
    @MainActor @Test
    func routingDraftAppliesAndRemovesOnlyTheSelectedRule() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (state, _, _, _, _, _) = recordingFixture(in: tmp)
        let settings = SettingsView(appState: state)
        let file = tmp.appendingPathComponent("config.json")
        func savedRules() async throws -> [RoutingRule] {
            for _ in 0..<200 {
                if let data = try? Data(contentsOf: file) {
                    let rules = try JSONDecoder().decode(SedaConfig.self, from: data).routingRules
                    if rules == state.config.routingRules { return rules }
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw CocoaError(.fileReadUnknown)
        }
        var draft = SettingsView.RoutingDraft()
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let add = settings.addRuleAction(binding)
        let general = tmp.appendingPathComponent("general").path
        SettingsView.chooseRuleFolder(binding, choose: { general })()
        #expect(draft.folder == general)
        SettingsView.chooseRuleFolder(binding, choose: { nil })()
        #expect(draft.folder == general)
        add()
        #expect(state.config.routingRules.isEmpty)
        draft.name = "Demo"
        add()
        let first = try #require(try await savedRules().first)
        #expect(first.titleRegex == nil && first.accountEmail == nil)
        #expect(draft == SettingsView.RoutingDraft())

        draft.name = "Demo"
        draft.regex = "^Planning"
        draft.account = "demo@example.org"
        add()
        #expect(state.config.routingRules == [first])
        SettingsView.chooseRuleFolder(binding, choose: { tmp.appendingPathComponent("planning").path })()
        #expect(draft.name == "Demo")
        #expect(draft.regex == "^Planning")
        #expect(draft.account == "demo@example.org")
        add()
        let rules = try await savedRules()
        try #require(rules.count == 2)
        #expect(draft == SettingsView.RoutingDraft())
        let start = Date()
        let event = CalendarEventContext(
            eventId: "example", accountEmail: "demo@example.org", calendarId: "primary",
            calendarName: "Example", title: "Planning", startDate: start, endDate: start.addingTimeInterval(600))
        let meeting = MeetingRecord(title: event.title, startedAt: start, calendarEvent: event)
        let router = VaultRouter(appSupportRecordingsDir: tmp)
        let target = router.resolve(meeting: meeting, config: state.config)
        #expect(target.markdownURL.deletingLastPathComponent().path == rules[1].outputFolder)
        var unrelated = meeting
        unrelated.calendarEvent = nil
        #expect(
            router.resolve(meeting: unrelated, config: state.config).markdownURL.deletingLastPathComponent().path
                == first.outputFolder)
        unrelated = meeting
        unrelated.title = "Retrospective"
        #expect(
            router.resolve(meeting: unrelated, config: state.config).markdownURL.deletingLastPathComponent().path
                == first.outputFolder)
        let remove = settings.removeRuleAction(rules[1].id)
        remove()
        remove()
        let remaining = try await savedRules()
        #expect(remaining == [first])
        let fallback = router.resolve(meeting: meeting, config: state.config)
        #expect(fallback.markdownURL.deletingLastPathComponent().path == first.outputFolder)
    }
}

extension SedaUIAppStateTests {
    @MainActor
    @Test("Open a meeting note as one encoded Obsidian path or reveal the original file in Finder")
    func openMeetingNote() throws {
        let state = AppState(isDemoMode: true)
        let workspace = NoteWorkspaceSpy()
        var meeting = MeetingRecord(title: "Fixture", startedAt: Date())
        state.openInObsidian(meeting, workspace: workspace)
        #expect(workspace.lookups.isEmpty)
        #expect(workspace.opened.isEmpty)
        #expect(workspace.selections.isEmpty)

        let path = "/Vault/جلسه ۱/Notes + 50% & #1?.md"
        meeting.markdownPath = path
        state.openInObsidian(meeting, workspace: workspace)
        #expect(workspace.selections == [[URL(fileURLWithPath: path)]])
        #expect(workspace.opened.isEmpty)

        workspace.handler = URL(fileURLWithPath: "/Applications/Obsidian.app")
        state.openInObsidian(meeting, workspace: workspace)
        let url = try #require(workspace.opened.first)
        #expect(workspace.opened == [url])
        #expect(workspace.lookups == [url, url])
        #expect(workspace.selections.count == 1)
        #expect(url.absoluteString.hasPrefix("obsidian://open?path=%2FVault%2F"))
        #expect(url.absoluteString.hasSuffix("%2FNotes%20%2B%2050%25%20%26%20%231%3F.md"))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.queryItems == [URLQueryItem(name: "path", value: path)])
    }
}

private struct DelayedCalendar: CalendarEventsProviding {
    let fetch: @Sendable (SedaConfig) async throws -> [CalendarEventContext]
    func fetchEvents(from start: Date, to end: Date, config: SedaConfig) async throws -> [CalendarEventContext] {
        try await fetch(config)
    }
}

extension SedaUIAppStateTests {
    @MainActor
    @Test("Disconnect removes only that calendar and ignores its in-flight refresh", arguments: [false, true])
    func disconnectDuringRefresh(rejected: Bool) async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let removed = GoogleAccountConfig(email: "Demo@example.com")
        let retained = GoogleAccountConfig(email: "other@example.com")
        let event = AppState.demoLiveEvent(endingIn: 300)
        let other = CalendarEventContext(
            eventId: "other", accountEmail: retained.email, calendarId: "primary", calendarName: "Other",
            title: "Other", startDate: event.startDate, endDate: event.endDate)
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let fresh = CalendarEventContext(
            eventId: "fresh", accountEmail: retained.email, calendarId: "primary", calendarName: "Other",
            title: "New appointment", startDate: event.startDate, endDate: event.endDate)
        let calendar = DelayedCalendar { config in
            if config.googleAccounts == [retained] { return [fresh] }
            started.continuation.finish()
            for await _ in resume.stream {}
            if rejected { throw GoogleOAuthError.invalidGrant(accountEmail: removed.email) }
            return [event, other]
        }
        let detector = MeetingDetector()
        let (state, _, _, _, _, _) = recordingFixture(in: tmp, calendar: calendar, detector: detector)
        state.config.googleAccounts = [removed, retained]
        state.config.scheduledMeetingStart = .ask
        state.upcomingEvents = [event, other]
        let active = [ActiveCallProcess(pid: 42, bundleId: "fixture")]
        await state.pollCalls(now: Date(), activeProcesses: active)
        #expect(state.scheduledPromptEvent == event)
        let refresh = Task { await state.refreshCalendarEvents() }
        for await _ in started.stream {}
        state.disconnectGoogleAccount(removed)
        #expect(state.upcomingEvents == [other])
        #expect(state.scheduledPromptEvent == nil)
        #expect(state.meetingReminder.panel == nil)
        // The remaining calendar should refresh without waiting for the old request.
        for _ in 0..<100 {
            if state.upcomingEvents == [fresh] { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.upcomingEvents == [fresh])
        resume.continuation.finish()
        await refresh.value
        #expect(state.statusBannerMessage == nil)
        #expect(state.upcomingEvents == [fresh])
        #expect(state.config.googleAccounts == [retained])
        try await expectSavedConfig(state.config, at: tmp.appendingPathComponent("config.json"))
        await state.pollCalls(now: Date(), activeProcesses: [])
        #expect(await detector.state == .idle)
        state.scheduledPromptEvent = nil
    }
}

extension SedaUIAppStateTests {
    @MainActor @Test("Offline refresh preserves events, disconnect clears expired reminders and pending starts")
    func offlineCalendarDisconnect() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let calendar = DelayedCalendar { _ in throw URLError(.notConnectedToInternet) }
        let detector = MeetingDetector()
        let (state, _, _, _, _, _) = recordingFixture(in: tmp, calendar: calendar, detector: detector)
        let event = AppState.demoLiveEvent(endingIn: 300)
        let account = GoogleAccountConfig(email: event.accountEmail)
        state.config.googleAccounts = [account]
        state.upcomingEvents = [event]
        await state.refreshCalendarEvents()
        #expect(state.upcomingEvents == [event])
        #expect(state.statusBannerMessage == nil)
        state.meetingReminder.show(event, in: state, expired: true)
        #expect(state.meetingReminder.panel != nil)
        state.config.scheduledMeetingStart = .autoStart
        let actions = await detector.tick(
            now: Date(), activeProcesses: [ActiveCallProcess(pid: 42, bundleId: "fixture")], calendarEvents: [event],
            config: state.config)
        #expect(actions == [.startScheduledRecording(event)])
        state.disconnectGoogleAccount(account)
        await state.handleDetectorAction(.startScheduledRecording(event))
        await state.handleDetectorAction(.promptScheduledRecording(event))
        #expect(!state.isRecording)
        #expect(state.scheduledPromptEvent == nil)
        #expect(await detector.state == .idle)
        #expect(state.meetingReminder.panel == nil)
        #expect(state.upcomingEvents.isEmpty)
        try await expectSavedConfig(state.config, at: tmp.appendingPathComponent("config.json"))
    }
}

extension SedaUIAppStateTests {
    @MainActor @Test("Disconnect leaves a running capture intact until the call hangs up")
    func disconnectDuringRecording() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let detector = MeetingDetector()
        let (state, _, audio, _, _, _) = recordingFixture(in: tmp, detector: detector)
        let now = Date()
        let event = AppState.demoLiveEvent(endingIn: 300, now: now)
        let account = GoogleAccountConfig(email: event.accountEmail)
        state.config.googleAccounts = [account]
        state.upcomingEvents = [event]
        state.config.scheduledMeetingStart = .autoStart
        let active = [ActiveCallProcess(pid: 42, bundleId: "fixture")]
        await state.pollCalls(now: now, activeProcesses: active)
        let id = try #require(state.activeMeetingRecord?.id)
        state.disconnectGoogleAccount(account)
        await state.pollCalls(now: now.addingTimeInterval(1), activeProcesses: active)
        #expect(state.upcomingEvents.isEmpty)
        #expect(state.activeMeetingRecord?.id == id)
        #expect(await audio.isRecording)
        #expect(await detector.state == .recordingScheduled(event: event))
        await state.pollCalls(now: now.addingTimeInterval(2), activeProcesses: [])
        #expect(state.isRecording)
        await state.pollCalls(
            now: now.addingTimeInterval(3 + state.config.hangupSilenceTimeoutSeconds), activeProcesses: [])
        #expect(!state.isRecording)
        #expect(await !audio.isRecording)
        #expect(await detector.state == .idle)
        for _ in 0..<200 {
            if state.meetings.first?.status != .transcribing { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.meetings.first?.id == id)
        #expect(state.meetings.first?.status == .synced)
        try await expectSavedConfig(state.config, at: tmp.appendingPathComponent("config.json"))
    }

    @MainActor @Test("A failed config save reports the error without dropping the remaining calendar")
    func disconnectSaveFailure() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: tmp.appendingPathComponent("config.json"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let calendar = DelayedCalendar { _ in throw URLError(.notConnectedToInternet) }
        let (state, _, _, _, _, _) = recordingFixture(in: tmp, calendar: calendar)
        let removed = GoogleAccountConfig(email: "removed@example.com")
        let event = AppState.demoLiveEvent(endingIn: 300)
        let retained = GoogleAccountConfig(email: event.accountEmail)
        state.config.googleAccounts = [removed, retained]
        state.upcomingEvents = [event]
        state.scheduledPromptEvent = event
        state.disconnectGoogleAccount(removed)
        for _ in 0..<100 {
            if state.statusBannerMessage != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.statusBannerMessage?.hasPrefix("Failed to save config:") == true)
        #expect(state.config.googleAccounts == [retained])
        #expect(state.upcomingEvents == [event])
        #expect(state.scheduledPromptEvent == event)
    }
}

extension SedaUIAppStateTests {
    @MainActor @Test("A delayed pause cannot change a replacement recording", .timeLimit(.minutes(1)))
    func pauseAcrossRecordingBoundary() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (state, _, audio, _, _, _) = recordingFixture(in: tmp)
        await state.togglePause()
        state.stopRecording()
        await state.endCaptureAndProcess()
        #expect(!state.isPaused)
        #expect(state.meetings.isEmpty)
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let requested = AsyncStream<Void>.makeStream()
        await audio.onPause { paused in
            #expect(paused)
            requested.continuation.finish()
            for await _ in release.stream {}
        }
        await state.beginCapture(title: "First", event: nil)
        let first = try #require(state.activeMeetingRecord?.id)
        let pause = Task { await state.togglePause() }
        for await _ in requested.stream {}
        #expect(await audio.startedIDs == [first])
        #expect(await audio.pauseIDs == [first])
        await state.endCaptureAndProcess()
        await state.beginCapture(title: "Second", event: nil)
        let second = try #require(state.activeMeetingRecord?.id)
        #expect(second != first)
        release.continuation.finish()
        await pause.value
        #expect(await audio.startedIDs == [first, second])
        #expect(await audio.pauseIDs == [first])
        state.startManualRecording()
        state.acceptAdHocPrompt()
        await state.endCaptureAndProcess(expectedRecordingId: first)
        #expect(state.activeMeetingRecord?.id == second)
        #expect(!state.isPaused)
        #expect(state.pausedDuration == 0)
        #expect(await audio.isRecording)
        await state.endCaptureAndProcess(expectedRecordingId: second)
        #expect(state.meetings.count == 2)
        #expect(state.meetings.allSatisfy { $0.status == .synced })
    }

    @MainActor @Test("Speaker rename protects shared notes and restores an uncached meeting after a successful edit")
    func sharedNoteRename() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (state, store, _, _, _, _) = recordingFixture(in: tmp)
        let note = tmp.appendingPathComponent("shared.md")
        var first = MeetingRecord(title: "First", startedAt: Date())
        var second = MeetingRecord(title: "Second", startedAt: Date())
        first.markdownPath = note.path
        second.markdownPath = note.path
        try await store.save(first)
        try await store.save(second)
        let original = Data("Original note".utf8)
        try original.write(to: note)
        state.renameSpeaker(meetingId: first.id, speakerId: "speaker", newName: "Sam")
        for _ in 0..<100 {
            if state.statusBannerMessage != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.statusBannerMessage?.hasPrefix("Rename failed: Another recording uses these files.") == true)
        #expect(try Data(contentsOf: note) == original)
        #expect(state.meetings.isEmpty)
        #expect(try await store.load(id: first.id)?.speakerMappings.isEmpty == true)
        state.statusBannerMessage = nil
        first.markdownPath = nil
        try await store.save(first)
        state.renameSpeaker(meetingId: first.id, speakerId: "speaker", newName: " Sam ")
        for _ in 0..<100 {
            if !state.meetings.isEmpty || state.statusBannerMessage != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.statusBannerMessage == nil)
        #expect(state.meetings.map(\.id) == [first.id])
        #expect(state.meetings.first?.resolvedSpeakerName(for: "speaker") == "Sam")
        #expect(try await store.load(id: first.id)?.resolvedSpeakerName(for: "speaker") == "Sam")
        #expect(try Data(contentsOf: note) == original)
    }

    @MainActor @Test("An unreadable secret store reports a failed write without replacing the original data")
    func damagedCredentialFile() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let file = tmp.appendingPathComponent("fixture.json")
        let original = Data("invalid json".utf8)
        try original.write(to: file)
        let (state, _, _, _, _, _) = recordingFixture(in: tmp, secretStore: FileSecretStore(fileURL: file))
        #expect(state.loadSecret(.googleClientSecret).isEmpty)
        state.saveSecret("test-value", for: .googleClientSecret)
        #expect(state.statusBannerMessage?.hasPrefix("Keychain error:") == true)
        #expect(state.statusBannerMessage?.contains("test-value") == false)
        #expect(try Data(contentsOf: file) == original)
    }
}

extension SedaUIAppStateTests {
    @MainActor @Test("A stale delete cannot remove a replacement rule with the same name and folder")
    func ruleActionKeepsReplacement() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let state = isolatedMeetingState(in: root, store: MeetingStore(baseDirectory: root), demo: true)
        let settings = SettingsView(appState: state)
        let original = RoutingRule(name: "Planning", outputFolder: root.path)
        let replacement = RoutingRule(name: "Planning", outputFolder: root.path)
        state.config.routingRules = [original]
        let remove = settings.removeRuleAction(original.id)
        state.config.routingRules = [replacement, original]
        remove()
        #expect(state.config.routingRules == [replacement])
        remove()
        #expect(state.config.routingRules == [replacement])
    }
}

extension SedaUIAppStateTests {
    @MainActor @Test("Only field edits write secrets and a stale provider cannot edit the current key")
    func secretFieldEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore(initial: [
            .llmAPIKey(.anthropic): "first", .llmAPIKey(.gemini): "second",
        ])
        let (state, _, _, _, _, _) = recordingFixture(in: root, secretStore: secrets)
        let settings = SettingsView(appState: state)
        var text: [SecretKey: String] = [:]
        let field = Binding(get: { text }, set: { text = $0 })
        for key in [SecretKey.googleClientSecret, .elevenLabsAPIKey] {
            let edit = settings.secretBinding(field, for: key)
            text[key] = "loaded"
            #expect(edit.wrappedValue == "loaded")
            #expect(try secrets.get(key) == nil)
            edit.wrappedValue = "edited"
            #expect(text[key] == "edited")
            #expect(try secrets.get(key) == "edited")
            edit.wrappedValue = ""
            #expect(try secrets.get(key) == nil)
        }

        state.config.llm.provider = .anthropic
        text[.llmAPIKey(.anthropic)] = state.loadSecret(.llmAPIKey(.anthropic))
        let old = settings.secretBinding(field, for: .llmAPIKey(.anthropic))
        #expect(old.wrappedValue == "first")
        state.config.llm.provider = .gemini
        text[.llmAPIKey(.anthropic)] = nil
        text[.llmAPIKey(.gemini)] = state.loadSecret(.llmAPIKey(.gemini))
        #expect(old.wrappedValue.isEmpty)
        let current = settings.secretBinding(field, for: .llmAPIKey(.gemini))
        old.wrappedValue = ""
        #expect(current.wrappedValue == "second")
        #expect(try secrets.get(.llmAPIKey(.gemini)) == "second")
        current.wrappedValue = "updated"
        old.wrappedValue = "late"
        #expect(text[.llmAPIKey(.gemini)] == "updated")
        #expect(try secrets.get(.llmAPIKey(.anthropic)) == "first")
        #expect(try secrets.get(.llmAPIKey(.gemini)) == "updated")
    }
}

extension SedaUIAppStateTests {
    @MainActor @Test
    func delayedSettingsActions() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (state, _, _, secrets, _, _) = recordingFixture(in: tmp)
        let view = SettingsView(appState: state)
        let account = GoogleAccountConfig(email: "demo@example.invalid", needsReauth: true)
        var refreshed = account
        refreshed.needsReauth = false
        let key = SecretKey.googleRefreshToken(accountEmail: account.email)
        try secrets.set("new", for: key)
        state.config.googleAccounts = [account]
        let delayed = view.disconnectAction(account)
        state.config.googleAccounts = [refreshed]
        delayed()
        #expect(state.config.googleAccounts == [refreshed])
        #expect(try secrets.get(key) == "new")
        let latest = tmp.appendingPathComponent("latest").path
        view.folderAction(\.defaultOutputFolder) {
            state.config.defaultOutputFolder = latest
            return "outdated"
        }()
        #expect(state.config.defaultOutputFolder == latest)
        var draft = SettingsView.RoutingDraft()
        draft.name = "First"
        let binding = Binding(get: { draft }, set: { draft = $0 })
        SettingsView.chooseRuleFolder(binding) {
            draft = SettingsView.RoutingDraft()
            draft.name = "Replacement"
            return "outdated"
        }()
        var revealed: [String] = []
        let reveal = view.revealFolderAction { file, folder in
            #expect(file == nil)
            revealed.append(folder)
            return true
        }
        state.config.defaultOutputFolder = ""
        reveal()
        state.config.defaultOutputFolder = "~/Notes"
        reveal()
        #expect(revealed == [NSHomeDirectory() + "/Notes"])
        view.disconnectAction(refreshed)()
        #expect(state.config.googleAccounts.isEmpty)
        #expect(try secrets.get(key) == nil)
        try await expectSavedConfig(state.config, at: tmp.appendingPathComponent("config.json"))
        #expect(draft.name == "Replacement")
        #expect(draft.folder.isEmpty)
    }
}

extension SedaUIAppStateTests {
    @MainActor @Test("A failed launch reports the error and polling releases the app state", .timeLimit(.minutes(1)))
    func failedBootstrapReleasesState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let invalid = Data("invalid config".utf8)
        let file = root.appendingPathComponent("config.json")
        try invalid.write(to: file)
        let (polls, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        var owner: AppState? = recordingFixture(
            in: root, monitor: IdleCallMonitor { signal.yield() }, autoBootstrap: true
        ).0
        let released = { [weak owner] in owner == nil }
        for await _ in polls { break }
        #expect(owner?.statusBannerMessage?.isEmpty == false)
        await owner?.showDemoMeetingPrompt()
        #expect(owner?.scheduledPromptEvent == nil)
        #expect(owner?.meetingReminder.panel == nil)
        #expect(try Data(contentsOf: file) == invalid)
        owner = nil
        for _ in 0..<100 {
            if released() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(released())
    }
}

@MainActor private final class FolderPanelSpy: FolderSelectionPanel {
    var canChooseDirectories = false
    var canChooseFiles = true
    var allowsMultipleSelection = true
    var url: URL?
    var response: NSApplication.ModalResponse = .cancel

    func runModal() -> NSApplication.ModalResponse {
        #expect(canChooseDirectories)
        #expect(!canChooseFiles)
        #expect(!allowsMultipleSelection)
        return response
    }
}

@MainActor private final class LoginItemSpy: LoginItemService {
    var value: SMAppService.Status = .enabled
    var writes: [Bool] = []
    var reads = 0
    var status: SMAppService.Status {
        reads += 1
        return value
    }
    var fails = false
    func register() throws {
        writes.append(true)
        if fails { throw CocoaError(.fileWriteNoPermission) }
        value = .enabled
    }
    func unregister() {
        writes.append(false)
        value = .notRegistered
    }
}

extension SedaUIAppStateTests {
    @MainActor @Test("Opening settings never registers an already enabled login item")
    func openingSettingsReadsLoginItem() async throws {
        _ = NSApplication.shared
        // Obtaining the service handle does not read or change its registration.
        #expect(SettingsView.loginItem(bundled: false) == nil)
        #expect(SettingsView.loginItem(bundled: true) is SMAppService)
        let service = LoginItemSpy()
        let state = AppState(isDemoMode: true)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 500),
            styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = NSHostingView(rootView: SettingsView(appState: state, loginItem: service))
        let deadline = ContinuousClock.now + .seconds(5)
        while service.reads == 0 && ContinuousClock.now < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(15))
        }
        // Let SwiftUI deliver any changes caused by the initial status read.
        for _ in 0..<3 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(service.reads > 0)
        #expect(service.writes.isEmpty)
        #expect(!window.isVisible)
    }
}

extension SedaUIAppStateTests {
    @MainActor @Test("Only an explicit toggle writes the login item and a failed change restores its status")
    func loginItemEdits() {
        let service = LoginItemSpy()
        var enabled = true
        let toggle = SettingsView.loginBinding(Binding(get: { enabled }, set: { enabled = $0 }), service: service)
        #expect(toggle.wrappedValue)
        toggle.wrappedValue = true
        #expect(service.writes.isEmpty)
        toggle.wrappedValue = false
        #expect(!toggle.wrappedValue)
        service.fails = true
        toggle.wrappedValue = true
        #expect(!toggle.wrappedValue)
        service.fails = false
        toggle.wrappedValue = true
        #expect(toggle.wrappedValue)
        #expect(service.writes == [false, true, true])
    }
}

extension SedaUIAppStateTests {
    @MainActor @Test("Folder pickers start with independent, unpresented panels")
    func freshFolderPanels() throws {
        _ = NSApplication.shared
        let first = try #require(SettingsView.newFolderPanel() as? NSOpenPanel)
        let second = try #require(SettingsView.newFolderPanel() as? NSOpenPanel)
        #expect(first !== second)
        #expect(!first.isVisible && !second.isVisible)
    }
}

extension SedaUIAppStateTests {
    @MainActor @Test("The pipeline resolves the current provider and its own credential on each request")
    func providerFollowsConfiguration() throws {
        let secrets = InMemorySecretStore()
        let provider = AppState.providerFactory(secrets: secrets)
        var config = SedaConfig()
        config.llm = LLMSettings(provider: .gemini)
        #expect(try provider(config) == nil)
        try secrets.set("fixture", for: .llmAPIKey(.gemini))
        #expect(try provider(config) is GeminiLLMProvider)
        config.llm = LLMSettings(provider: .anthropic)
        #expect(try provider(config) == nil)
        try secrets.set("fixture", for: .llmAPIKey(.anthropic))
        #expect(try provider(config) is AnthropicLLMProvider)
    }

    @MainActor @Test("A pending detector poll and an old stop cannot end a replacement recording")
    func staleDetectorActions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (state, _, engine, _, _, _) = recordingFixture(in: root)
        state.isRecording = true
        state.stopRecording()
        state.isRecording = false
        let old = MeetingRecord(title: "Previous", startedAt: Date())
        state.activeMeetingRecord = old
        await state.pollCalls { _ in
            await state.pollCalls { _ in
                Issue.record("Started an overlapping poll")
                return []
            }
            state.activeMeetingRecord = nil
            await state.beginCapture(title: "Replacement", event: nil)
            return [.stopRecording]
        }
        let replacement = try #require(state.activeMeetingRecord)
        #expect(replacement.id != old.id)
        await state.stopCapture(recordingId: old.id)
        #expect(state.activeMeetingRecord?.id == replacement.id)
        #expect(await engine.isRecording)
        await state.endCaptureAndProcess()
        #expect(await !engine.isRecording)
    }

    @MainActor @Test("Disconnecting two accounts in one turn refreshes only the final selection")
    func supersededDisconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = GoogleAccountConfig(email: "one@example.invalid")
        let second = GoogleAccountConfig(email: "two@example.invalid")
        let kept = GoogleAccountConfig(email: "demo@example.com")
        let event = AppState.demoLiveEvent(endingIn: 300)
        let requests = AsyncStream<[GoogleAccountConfig]>.makeStream()
        let calendar = DelayedCalendar { config in
            requests.continuation.yield(config.googleAccounts)
            return [event]
        }
        let (state, _, _, _, _, _) = recordingFixture(in: root, calendar: calendar)
        state.config.googleAccounts = [first, second, kept]
        state.disconnectGoogleAccount(first)
        state.disconnectGoogleAccount(second)
        try await expectSavedConfig(state.config, at: root.appendingPathComponent("config.json"))
        let deadline = ContinuousClock.now + .seconds(3)
        while state.upcomingEvents.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        requests.continuation.finish()
        var fetched: [[GoogleAccountConfig]] = []
        for await accounts in requests.stream { fetched.append(accounts) }
        #expect(fetched == [[kept]])
        #expect(state.upcomingEvents == [event])
    }
}
