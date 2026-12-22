import Foundation
import Testing
@testable import SedaCore

private struct MockSTT: STTProvider {
    let engineName = "mock-scribe-v2"
    let result: TranscriptResult

    func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult {
        result
    }
}

private struct MockLLM: LLMProvider {
    let response: String
    func complete(systemPrompt: String, userPrompt: String) async throws -> String { response }
}

private final class RecordingHookRunner: PostExportHookRunning, @unchecked Sendable {
    private let lock = NSLock()
    var lastCommand: String?
    var lastEnv: [String: String]?

    func run(command: String, environment: [String: String], timeoutSeconds: TimeInterval) async throws -> HookExecutionResult {
        lock.withLock {
            lastCommand = command
            lastEnv = environment
        }
        return HookExecutionResult(exitCode: 0, stdout: "ok", stderr: "")
    }
}

@Suite("MeetingPipeline end-to-end orchestration")
struct MeetingPipelineTests {
    @Test("An existing note or audio file alone reserves the name, but a prep note can receive its first transcript")
    func collisionsWithoutBothFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let config = SedaConfig(defaultOutputFolder: dir.path, defaultFilenameTemplate: "{{slug}}.md")
        let take = MeetingRecord(title: "Sync", startedAt: Date())
        let route = VaultRouter().resolve(meeting: take, config: config)
        try Data("my prep".utf8).write(to: route.markdownURL)
        #expect(try route.availableForRecording(take) == route)
        let audio = try #require(route.audioTargetURL)
        try Data([1]).write(to: audio)
        let second = try route.availableForRecording(take)
        #expect(second.audioWikilink == "sync-2.m4a")
        try MarkdownExporter().export(meeting: take, to: second.markdownURL, audioWikilink: nil)
        let third = try route.availableForRecording(take)
        #expect(third.markdownURL.lastPathComponent == "sync-3.md")
        #expect(third.audioWikilink == "sync-3.m4a")
        #expect(try Data(contentsOf: audio) == Data([1]))
    }

    @Test("Repeated starts keep each audio file, transcript, and link through rename and re-transcription")
    func repeatedStarts() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let config = SedaConfig(routingRules: [
            RoutingRule(name: "Test", outputFolder: dir.path, filenameTemplate: "{{slug}}.md", audioSubfolder: "Audio")
        ])
        let pipeline = MeetingPipeline(
            store: MeetingStore(baseDirectory: dir.appendingPathComponent("store")),
            sttProvider: MockSTT(result: TranscriptResult(engineName: "test", utterances: [
                Utterance(speakerId: "ch0_local", startTime: 0, endTime: 1, text: "hi", channel: 0)
            ], durationSeconds: 1)), llmProviderFactory: { _ in nil }
        )
        var recordings: [MeetingRecord] = []
        for i in 1...3 {
            let audio = dir.appendingPathComponent("take\(i).m4a")
            try Data([UInt8(i)]).write(to: audio)
            let take = try await pipeline.processCompletedRecording(
                meeting: MeetingRecord(title: "Standup", startedAt: Date()), recordedAudioURL: audio, config: config
            )
            recordings.append(take)
        }
        #expect(Set(recordings.compactMap(\.audioPath)).count == 3)
        #expect(Set(recordings.compactMap(\.markdownPath)).count == 3)
        #expect(recordings[0].markdownPath?.hasSuffix("/standup.md") == true)
        for (index, take) in recordings.enumerated() {
            let audio = URL(fileURLWithPath: try #require(take.audioPath))
            let note = URL(fileURLWithPath: try #require(take.markdownPath))
            #expect(try Data(contentsOf: audio) == Data([UInt8(index + 1)]))
            let link = "[[Audio/\(audio.lastPathComponent)]]"
            let text = try String(contentsOf: note, encoding: .utf8)
            #expect(text.contains(take.id.uuidString))
            #expect(text.contains(link))
            _ = try await pipeline.renameSpeaker(meetingId: take.id, speakerId: "ch0_local", newName: "Test", config: config)
            #expect(try String(contentsOf: note, encoding: .utf8).contains(link))
            let retry = try await pipeline.retranscribe(meetingId: take.id, config: config)
            #expect(retry.markdownPath == take.markdownPath)
            #expect(retry.audioPath == take.audioPath)
        }
    }

    @Test("Processes recording -> co-locates .m4a in vault -> runs hook -> surgical speaker rename updates .md")
    func endToEndPipelineAndSurgicalRename() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let vaultDir = tmpDir.appendingPathComponent("Vault/OVOU Meetings", isDirectory: true)
        let storeDir = tmpDir.appendingPathComponent("Store", isDirectory: true)
        let tempAudio = tmpDir.appendingPathComponent("raw-recording.m4a")
        try Data("fake-m4a-bytes".utf8).write(to: tempAudio)

        let config = SedaConfig(
            userDisplayName: "Ali",
            defaultOutputFolder: vaultDir.path,
            audioRetentionMode: .nextToTranscript,
            postExportHookCommand: "echo exported"
        )

        let now = Date(timeIntervalSince1970: 1_765_200_000)
        let event = CalendarEventContext(
            eventId: "e1",
            accountEmail: "ali@ovou.com",
            calendarId: "primary",
            calendarName: "OVOU",
            title: "Sprint Review",
            startDate: now,
            endDate: now.addingTimeInterval(1800),
            attendees: [
                Attendee(email: "ali@ovou.com", displayName: "Ali", isSelf: true),
                Attendee(email: "zahra@ovou.com", displayName: "Zahra", isSelf: false),
                Attendee(email: "payam@ovou.com", displayName: "Payam", isSelf: false)
            ]
        )
        let meeting = MeetingRecord(title: "Sprint Review", startedAt: now, calendarEvent: event)

        let transcript = TranscriptResult(
            engineName: "mock-scribe-v2",
            languageCode: "fas",
            utterances: [
                Utterance(speakerId: "ch0_local", startTime: 5, endTime: 10, text: "بچه‌ها شروع کنیم", channel: 0),
                Utterance(speakerId: "ch1_speaker_0", startTime: 12, endTime: 18, text: "من آماده‌ام", channel: 1)
            ],
            durationSeconds: 1800
        )

        let llmJSON = #"{"ch1_speaker_0": {"name": "Payam", "confidence": 0.80, "reason": "Guess"}}"#
        let hook = RecordingHookRunner()
        let store = MeetingStore(baseDirectory: storeDir)
        let pipeline = MeetingPipeline(
            store: store,
            sttProvider: MockSTT(result: transcript),
            llmProviderFactory: { _ in MockLLM(response: llmJSON) },
            hookRunner: hook
        )

        let processed = try await pipeline.processCompletedRecording(
            meeting: meeting,
            recordedAudioURL: tempAudio,
            config: config
        )

        #expect(processed.status == .needsReview)
        let mdPath = try #require(processed.markdownPath)
        let audioPath = try #require(processed.audioPath)
        #expect(FileManager.default.fileExists(atPath: mdPath))
        #expect(FileManager.default.fileExists(atPath: audioPath))
        #expect(URL(fileURLWithPath: audioPath).deletingLastPathComponent() == URL(fileURLWithPath: mdPath).deletingLastPathComponent())
        #expect(hook.lastCommand == "echo exported")
        #expect(hook.lastEnv?["SEDA_MARKDOWN_PATH"] == mdPath)

        // Add manual note inside vault markdown
        let mdURL = URL(fileURLWithPath: mdPath)
        var mdText = try String(contentsOf: mdURL, encoding: .utf8)
        mdText += "\n## My Notes\n- Keep this line untouched\n"
        try mdText.write(to: mdURL, atomically: true, encoding: .utf8)

        // Rename speaker in Review UI -> should clear needsReview and surgically update markdown
        let renamed = try await pipeline.renameSpeaker(
            meetingId: processed.id,
            speakerId: "ch1_speaker_0",
            newName: "Zahra",
            config: config
        )
        #expect(renamed?.status == .synced)

        let updatedMD = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(updatedMD.contains("**[00:12] Zahra**\nمن آماده‌ام"))
        #expect(updatedMD.contains("- Keep this line untouched"))
    }
}
