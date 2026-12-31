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

private actor SuspendedSTT: STTProvider {
    nonisolated let engineName = "suspended"
    private(set) var waiting = false
    private var finished = false

    func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult {
        guard !waiting else { throw STTError.emptyAudio }
        waiting = true
        for _ in 0..<500 {
            if finished { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard finished else { throw STTError.emptyAudio }
        return TranscriptResult(engineName: engineName, utterances: [], durationSeconds: 5)
    }

    func finish() { finished = true }
}

private final class RecordingHookRunner: PostExportHookRunning, @unchecked Sendable {
    private let lock = NSLock()
    var lastCommand: String?
    var lastEnv: [String: String]?

    func run(command: String, environment: [String: String], timeoutSeconds: TimeInterval) async throws
        -> HookExecutionResult
    {
        lock.withLock {
            lastCommand = command
            lastEnv = environment
        }
        return HookExecutionResult(exitCode: 0, stdout: "ok", stderr: "")
    }
}

@Suite("MeetingPipeline end-to-end orchestration")
struct MeetingPipelineTests {
    @Test("A second transcription cannot detach a live export from its audio")
    func concurrentRetry() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = MeetingStore(baseDirectory: dir.appendingPathComponent("store"))
        let stt = SuspendedSTT()
        let pipeline = MeetingPipeline(store: store, sttProvider: stt, llmProviderFactory: { _ in nil })
        let config = SedaConfig(defaultOutputFolder: dir.path)
        let input = dir.appendingPathComponent("input.m4a")
        let original = MeetingRecord(title: "Sync", startedAt: Date(), status: .recording, audioPath: input.path)
        try await store.save(original)
        try Data([42]).write(to: input)
        await #expect(throws: RecordingUpdateError.busy) {
            try await pipeline.retranscribe(meetingId: original.id, config: config)
        }
        async let first = pipeline.processCompletedRecording(meeting: original, recordedAudioURL: input, config: config)
        for _ in 0..<200 {
            if await stt.waiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await stt.waiting)
        await #expect(throws: RecordingUpdateError.busy) {
            _ = try await pipeline.processCompletedRecording(meeting: original, recordedAudioURL: input, config: config)
        }
        await #expect(throws: RecordingUpdateError.busy) {
            _ = try await pipeline.renameSpeaker(
                meetingId: original.id, speakerId: "local", newName: "Test", config: config)
        }
        await #expect(throws: RecordingUpdateError.busy) {
            try await pipeline.retranscribe(meetingId: original.id, config: config)
        }
        await stt.finish()
        let completed = try await first
        let audioPath = try #require(completed.audioPath)
        #expect(try Data(contentsOf: URL(fileURLWithPath: audioPath)) == Data([42]))
        #expect(try await store.load(id: original.id)?.audioPath == audioPath)
    }

    @Test("Older shared paths cannot overwrite another take on rename or re-transcription")
    func sharedPaths() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingStore(baseDirectory: dir.appendingPathComponent("store"))
        let pipeline = MeetingPipeline(
            store: store,
            sttProvider: MockSTT(
                result: TranscriptResult(
                    engineName: "test", utterances: [], durationSeconds: 1)), llmProviderFactory: { _ in nil })
        let first = MeetingRecord(
            title: "Sync", startedAt: Date(), status: .synced,
            audioPath: dir.appendingPathComponent("one.m4a").path,
            markdownPath: dir.appendingPathComponent("one.md").path)
        var other = MeetingRecord(title: "Sync", startedAt: Date(), status: .synced, markdownPath: first.markdownPath)
        try await store.save(first)
        try await store.save(other)
        await #expect(throws: RecordingUpdateError.sharedFiles) {
            try await pipeline.renameSpeaker(meetingId: first.id, speakerId: "a", newName: "B", config: SedaConfig())
        }
        other.markdownPath = nil
        other.audioPath = first.audioPath
        try await store.save(other)
        await #expect(throws: RecordingUpdateError.sharedFiles) {
            try await pipeline.retranscribe(meetingId: first.id, config: SedaConfig())
        }
        #expect(try await store.load(id: first.id)?.status == .synced)
    }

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
            sttProvider: MockSTT(
                result: TranscriptResult(
                    engineName: "test",
                    utterances: [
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
            _ = try await pipeline.renameSpeaker(
                meetingId: take.id, speakerId: "ch0_local", newName: "Test", config: config)
            #expect(try String(contentsOf: note, encoding: .utf8).contains(link))
            var changed = config
            changed.routingRules[0].outputFolder = dir.appendingPathComponent("different-vault").path
            let retry = try await pipeline.retranscribe(meetingId: take.id, config: changed)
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
                Attendee(email: "payam@ovou.com", displayName: "Payam", isSelf: false),
            ]
        )
        let meeting = MeetingRecord(title: "Sprint Review", startedAt: now, calendarEvent: event)

        let transcript = TranscriptResult(
            engineName: "mock-scribe-v2",
            languageCode: "fas",
            utterances: [
                Utterance(speakerId: "ch0_local", startTime: 5, endTime: 10, text: "بچه‌ها شروع کنیم", channel: 0),
                Utterance(speakerId: "ch1_speaker_0", startTime: 12, endTime: 18, text: "من آماده‌ام", channel: 1),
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
        #expect(
            URL(fileURLWithPath: audioPath).deletingLastPathComponent()
                == URL(fileURLWithPath: mdPath).deletingLastPathComponent())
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

extension MeetingPipelineTests {
    @Test("A remote recording cannot replace the local retry path or create a journal")
    func remoteRecordingRetry() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingStore(baseDirectory: dir.appendingPathComponent("store"))
        let local = dir.appendingPathComponent("original.m4a")
        let meeting = MeetingRecord(title: "Retry", startedAt: Date(), status: .failed, audioPath: local.path)
        try await store.save(meeting)
        try Data([42]).write(to: local)
        let config = SedaConfig(defaultOutputFolder: dir.path)
        let pipeline = MeetingPipeline(
            store: store,
            sttProvider: MockSTT(result: TranscriptResult(engineName: "test", utterances: [], durationSeconds: 1)),
            llmProviderFactory: { _ in nil })
        var parts = try #require(
            URLComponents(url: dir.appendingPathComponent("unused/other.m4a"), resolvingAgainstBaseURL: true))
        parts.host = "example.invalid"
        let remote = try #require(parts.url)
        await #expect(throws: CocoaError(.fileWriteInvalidFileName)) {
            try await pipeline.processCompletedRecording(meeting: meeting, recordedAudioURL: remote, config: config)
        }
        let saved = try #require(try await store.load(id: meeting.id))
        #expect(saved.audioPath == local.path)
        #expect(saved.status == .failed)
        #expect(saved.transcript == nil)
        #expect(throws: CocoaError(.fileWriteInvalidFileName)) {
            try DualChannelWriter(outputURL: remote)
        }
        #expect(!FileManager.default.fileExists(atPath: remote.deletingLastPathComponent().path))
        let retried = try await pipeline.retranscribe(meetingId: meeting.id, config: config)
        let path = try #require(retried.audioPath)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data([42]))
    }

    @Test("Recording cleanup never treats a remote URL as its local path")
    func cleanupRequiresLocalFileURL() throws {
        let fm = FileManager.default
        let file = fm.temporaryDirectory.appendingPathComponent("Seda test #\(UUID().uuidString).m4a")
        defer { try? fm.removeItem(at: file) }
        let bytes = Data("temporary recording".utf8)
        var parts = try #require(URLComponents(url: file, resolvingAgainstBaseURL: true))
        for (scheme, host) in [("https", "example.invalid"), ("https", "localhost"), ("file", "example.invalid")] {
            parts.host = host
            try bytes.write(to: file, options: .withoutOverwriting)
            parts.scheme = scheme
            let remote = try #require(parts.url)
            #expect(MeetingPipeline.audioIdentity(remote) == nil)
            #expect(throws: CocoaError(.fileWriteInvalidFileName)) {
                try removeSingleFileIfPresent(remote)
            }
            #expect(try Data(contentsOf: file) == bytes)
            parts.host = "localhost"
            parts.scheme = "file"
            let local = try #require(parts.url)
            let identity = try #require(MeetingPipeline.audioIdentity(file))
            #expect(MeetingPipeline.audioIdentity(local) == identity)
            try removeSingleFileIfPresent(local)
            #expect(!fm.fileExists(atPath: file.path))
        }
    }

    @Test(
        "A completed export survives a restart between audio deletion and the final metadata save",
        arguments: [RecordingStatus.synced, .needsReview, .transcribing, .failed])
    func interruptedCleanup(status: RecordingStatus) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let base = root.appendingPathComponent("store")
        let audio = root.appendingPathComponent("meeting.m4a")
        let note = root.appendingPathComponent("meeting.md")
        try Data("transcript".utf8).write(to: note)
        try Data("audio".utf8).write(to: audio)
        var meeting = MeetingRecord(
            title: "Fixture", startedAt: Date(), status: status,
            audioPath: audio.path, markdownPath: note.path)
        meeting.pendingAudioDeletion = MeetingPipeline.audioIdentity(audio)
        try #require(meeting.pendingAudioDeletion != nil)
        try await MeetingStore(baseDirectory: base).save(meeting)
        try removeSingleFileIfPresent(audio)
        #expect(MeetingPipeline.audioIdentity(audio) == nil)
        let store = MeetingStore(baseDirectory: base)
        let loaded = try #require(try await store.load(id: meeting.id))
        let listed = try #require(try await store.listAll().first)
        #expect(loaded == listed)
        #expect(loaded.status == status)
        #expect(loaded.markdownPath == note.path)
        if status == .synced || status == .needsReview {
            #expect(loaded.audioPath == nil)
            #expect(loaded.pendingAudioDeletion == nil)
            let pipeline = MeetingPipeline(
                store: store,
                sttProvider: MockSTT(
                    result: TranscriptResult(engineName: "fixture", utterances: [], durationSeconds: 1)),
                llmProviderFactory: { _ in nil })
            await #expect(throws: STTError.self) {
                _ = try await pipeline.retranscribe(meetingId: meeting.id, config: SedaConfig())
            }
            #expect(try await store.load(id: meeting.id)?.status == status)
        } else {
            #expect(loaded.audioPath == audio.path)
            #expect(loaded.pendingAudioDeletion == meeting.pendingAudioDeletion)
        }
    }
}

extension MeetingPipelineTests {
    @Test("Summary and hook use the saved note and final audio location", arguments: [true, false])
    func summaryAndRetentionHook(delete: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let store = MeetingStore(baseDirectory: root.appendingPathComponent("store"))
        let hook = RecordingHookRunner()
        let router = VaultRouter(appSupportRecordingsDir: root)
        let transcript = TranscriptResult(
            engineName: "test",
            utterances: [
                Utterance(speakerId: "ch0_local", startTime: 0, endTime: 1, text: "Test", channel: 0)
            ], durationSeconds: 1)
        let pipeline = MeetingPipeline(
            store: store, router: router, sttProvider: MockSTT(result: transcript),
            llmProviderFactory: { _ in MockLLM(response: "Fixture summary") }, hookRunner: hook)
        var config = SedaConfig(
            defaultOutputFolder: root.path,
            audioRetentionMode: delete ? .deleteAfterTranscription : .nextToTranscript,
            postExportHookCommand: "fixture")
        config.llm.enableSummaryByDefault = true
        var meeting = MeetingRecord(title: "Summary", startedAt: Date())
        let target = router.resolve(meeting: meeting, config: config)
        let audio = target.audioTargetURL ?? root.appendingPathComponent("input.m4a")
        meeting.audioPath = audio.path
        try Data("recording".utf8).write(to: audio)
        let result = try await pipeline.processCompletedRecording(
            meeting: meeting, recordedAudioURL: audio, config: config)
        #expect(result.summaryMarkdown == "Fixture summary")
        #expect(hook.lastCommand == "fixture")
        #expect(hook.lastEnv?["SEDA_MARKDOWN_PATH"] == target.markdownURL.path)
        #expect(hook.lastEnv?["SEDA_AUDIO_PATH"] == (delete ? "" : audio.path))
        #expect(fm.fileExists(atPath: audio.path) == !delete)
        #expect(try String(contentsOf: target.markdownURL, encoding: .utf8).contains("Fixture summary"))
    }
}

extension MeetingPipelineTests {
    @Test("A missing recording folder is not proof of deletion")
    func offlinePendingCleanup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let base = root.appendingPathComponent("store")
        let store = MeetingStore(baseDirectory: base)
        var record = MeetingRecord(
            title: "Offline", startedAt: Date(), status: .synced,
            audioPath: root.appendingPathComponent("offline/audio.m4a").path,
            markdownPath: root.appendingPathComponent("meeting.md").path)
        record.pendingAudioDeletion = "fixture"
        try await store.save(record)
        let saved = try #require(try await store.load(id: record.id))
        #expect(saved.audioPath == record.audioPath)
        #expect(saved.pendingAudioDeletion == record.pendingAudioDeletion)
        let blocked = root.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let result = await MeetingPipeline.saveCleanup(record, store: MeetingStore(baseDirectory: blocked))
        #expect(result.status == .synced)
        #expect(result.notices?.count == 1)
    }
}
