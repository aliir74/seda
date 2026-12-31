import Foundation
import Testing

@testable import SedaCore

private struct FailingSTT: STTProvider {
    let engineName = "failing-stt"
    func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult {
        throw STTError.apiError(503, "unavailable")
    }
}

private struct SimpleSTT: STTProvider {
    let engineName = "simple-stt"
    func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult {
        TranscriptResult(
            engineName: engineName,
            utterances: [Utterance(speakerId: "ch0_local", startTime: 3665, endTime: 3670, text: "Hello", channel: 0)],
            durationSeconds: 3700
        )
    }
}

@Suite("Edge branches across Detector, Pipeline, Export, Config, and Errors")
struct CoreEdgeBranchesTests {
    @Test("MeetingDetector handles manual start/stop, ad-hoc accept/dismiss/snooze, and upgrade to scheduled")
    func detectorAllBranches() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5)
        let cfg = SedaConfig(scheduledMeetingStart: .autoStart, promptAdHocCalls: true, hangupSilenceTimeoutSeconds: 20)
        let t0 = Date(timeIntervalSince1970: 1_765_200_000)
        let proc = [ActiveCallProcess(pid: 99, bundleId: "com.google.Chrome")]
        let event = CalendarEventContext(
            eventId: "e1", accountEmail: "ali@ovou.com", calendarId: "primary",
            calendarName: "OVOU", title: "Standup", startDate: t0.addingTimeInterval(100),
            endDate: t0.addingTimeInterval(1900)
        )

        // Ad-hoc prompt then dismiss + snooze
        _ = await detector.tick(now: t0, activeProcesses: proc, calendarEvents: [], config: cfg)
        let p1 = await detector.tick(
            now: t0.addingTimeInterval(6), activeProcesses: proc, calendarEvents: [], config: cfg)
        #expect(p1 == [.promptAdHocCall(bundleId: "com.google.Chrome")])
        await detector.dismissAdHocPrompt(now: t0.addingTimeInterval(7), snoozeSeconds: 60)
        #expect(await detector.state == .idle)
        // Snoozed -> no prompt
        #expect(
            await detector.tick(now: t0.addingTimeInterval(20), activeProcesses: proc, calendarEvents: [], config: cfg)
                .isEmpty)

        // Ad-hoc prompt -> call ends -> idle
        _ = await detector.tick(now: t0.addingTimeInterval(80), activeProcesses: proc, calendarEvents: [], config: cfg)
        _ = await detector.tick(now: t0.addingTimeInterval(86), activeProcesses: proc, calendarEvents: [], config: cfg)
        _ = await detector.tick(now: t0.addingTimeInterval(87), activeProcesses: [], calendarEvents: [], config: cfg)
        #expect(await detector.state == .idle)

        // Ad-hoc prompt -> scheduled event enters window -> upgrades to recordingScheduled
        _ = await detector.tick(now: t0.addingTimeInterval(90), activeProcesses: proc, calendarEvents: [], config: cfg)
        _ = await detector.tick(now: t0.addingTimeInterval(96), activeProcesses: proc, calendarEvents: [], config: cfg)
        let upgraded = await detector.tick(
            now: t0.addingTimeInterval(97), activeProcesses: proc, calendarEvents: [event], config: cfg)
        #expect(upgraded == [.clearPrompt, .startScheduledRecording(event)])

        // Manual stop & manual start & acceptAdHoc
        await detector.manualStop()
        #expect(await detector.state == .idle)
        await detector.manualStart(title: "Custom", event: event)
        #expect(await detector.state == .recordingScheduled(event: event))
        await detector.manualStart(title: "Adhoc")
        #expect(await detector.state == .recordingAdHoc(title: "Adhoc"))
        await detector.acceptAdHocRecording(title: "Accepted")
        #expect(await detector.state == .recordingAdHoc(title: "Accepted"))

        // Read-only live CallAudioMonitor query executes cleanly
        _ = CallAudioMonitor().activeCallProcesses()
    }

    @Test("Pipeline handles deleteAfterTranscription, pinAudio, appSupport, retranscribe, and STT failures")
    func pipelineRetentionAndFailure() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let store = MeetingStore(baseDirectory: tmp.appendingPathComponent("store"))
        let vault = tmp.appendingPathComponent("vault")
        let appSupportDir = tmp.appendingPathComponent("appsupport-rec")
        let router = VaultRouter(appSupportRecordingsDir: appSupportDir)

        // 1. deleteAfterTranscription deletes unpinned audio
        let audio1 = tmp.appendingPathComponent("a1.m4a")
        try Data("audio1".utf8).write(to: audio1)
        let p1 = MeetingPipeline(
            store: store, router: router, sttProvider: SimpleSTT(), llmProviderFactory: { _ in nil })
        let cfgDelete = SedaConfig(
            userDisplayName: "Ali", defaultOutputFolder: vault.path, audioRetentionMode: .deleteAfterTranscription)
        let m1 = try await p1.processCompletedRecording(
            meeting: MeetingRecord(title: "Delete Test", startedAt: Date()),
            recordedAudioURL: audio1,
            config: cfgDelete
        )
        #expect(m1.audioPath == nil)
        #expect(!FileManager.default.fileExists(atPath: audio1.path))

        let id = UUID()
        let metadata = tmp.appendingPathComponent("store/\(id.uuidString).json")
        let directory = tmp.appendingPathComponent("directory.m4a")
        for folder in [directory, metadata] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: folder.appendingPathComponent("marker"))
        }
        await #expect(throws: NSError.self) { try await store.delete(id: id) }
        let retained = try await p1.processCompletedRecording(
            meeting: MeetingRecord(title: "Directory", startedAt: Date()),
            recordedAudioURL: directory, config: cfgDelete)
        let note = try #require(retained.markdownPath)
        #expect(FileManager.default.fileExists(atPath: note))
        #expect(retained.audioPath == directory.path)
        #expect(retained.notices?.last?.contains("could not be deleted") == true)
        let saved = try await store.load(id: retained.id)
        #expect(saved?.notices == retained.notices)
        #expect(saved?.audioPath == directory.path)
        #expect(saved?.pendingAudioDeletion != nil)
        let again = try await p1.retranscribe(meetingId: retained.id, config: cfgDelete)
        #expect(again.notices?.last?.contains("could not be deleted") == true)
        #expect(again.pendingAudioDeletion == saved?.pendingAudioDeletion)
        for folder in [directory, metadata] {
            #expect(try Data(contentsOf: folder.appendingPathComponent("marker")) == Data("keep".utf8))
        }

        let blocked = tmp.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        var badConfig = cfgDelete
        badConfig.defaultOutputFolder = blocked.path
        let retryAudio = tmp.appendingPathComponent("retry.m4a")
        let original = Data("retry audio".utf8)
        try original.write(to: retryAudio)
        let retryMeeting = MeetingRecord(title: "Retry", startedAt: Date())
        await #expect(throws: (any Error).self) {
            _ = try await p1.processCompletedRecording(
                meeting: retryMeeting, recordedAudioURL: retryAudio, config: badConfig)
        }
        let failedExport = try await store.load(id: retryMeeting.id)
        #expect(failedExport?.status == .failed)
        #expect(failedExport?.markdownPath == nil)
        #expect(failedExport?.audioPath == retryAudio.path)
        #expect(try Data(contentsOf: retryAudio) == original)
        let retried = try await p1.retranscribe(meetingId: retryMeeting.id, config: cfgDelete)
        #expect(retried.audioPath == nil)
        #expect(!FileManager.default.fileExists(atPath: retryAudio.path))
        #expect(try await store.load(id: retryMeeting.id)?.audioPath == nil)

        // 2. deleteAfterTranscription preserves pinned audio
        let audio2 = tmp.appendingPathComponent("a2.m4a")
        try Data("audio2".utf8).write(to: audio2)
        let m2 = try await p1.processCompletedRecording(
            meeting: MeetingRecord(title: "Pinned Test", startedAt: Date(), pinAudio: true),
            recordedAudioURL: audio2,
            config: cfgDelete
        )
        #expect(m2.audioPath == audio2.path)
        #expect(FileManager.default.fileExists(atPath: audio2.path))

        // 3. appSupport retention + retranscribe
        let audio3 = tmp.appendingPathComponent("a3.m4a")
        try Data("audio3".utf8).write(to: audio3)
        let cfgAppSup = SedaConfig(
            userDisplayName: "Ali", defaultOutputFolder: vault.path, audioRetentionMode: .appSupport(retentionDays: 30))
        let m3 = try await p1.processCompletedRecording(
            meeting: MeetingRecord(title: "AppSupport Test", startedAt: Date()),
            recordedAudioURL: audio3,
            config: cfgAppSup
        )
        #expect(m3.audioPath?.contains("appsupport-rec") == true)
        let retranscribed = try await p1.retranscribe(meetingId: m3.id, config: cfgAppSup)
        #expect(retranscribed.status == .synced)

        // 4. STT failure marks meeting .failed and preserves audio
        let audio4 = tmp.appendingPathComponent("a4.m4a")
        try Data("audio4".utf8).write(to: audio4)
        let failPipe = MeetingPipeline(
            store: store, router: router, sttProvider: FailingSTT(), llmProviderFactory: { _ in nil })
        let failMeeting = MeetingRecord(title: "Fail Test", startedAt: Date())
        await #expect(throws: Error.self) {
            _ = try await failPipe.processCompletedRecording(
                meeting: failMeeting, recordedAudioURL: audio4, config: cfgDelete)
        }
        let savedFailed = try await store.load(id: failMeeting.id)
        #expect(savedFailed?.status == .failed)
        #expect(FileManager.default.fileExists(atPath: audio4.path))
    }

    @Test(
        "AudioRetentionMode Codable, MarkdownExporter BOM/CRLF/missing-markers, VaultRouter subfolder, and error descriptions"
    )
    func miscEdgeCases() throws {
        // AudioRetentionMode Codable all variants
        let modes: [AudioRetentionMode] = [
            .nextToTranscript, .appSupport(retentionDays: 14), .deleteAfterTranscription,
        ]
        for mode in modes {
            let data = try JSONEncoder().encode(mode)
            let decoded = try JSONDecoder().decode(AudioRetentionMode.self, from: data)
            #expect(decoded == mode)
        }
        let unknown = try JSONDecoder().decode(AudioRetentionMode.self, from: Data(#"{"kind":"future"}"#.utf8))
        #expect(unknown == .nextToTranscript)

        // VaultRouter subfolder + empty slug + sanitizeFilename
        let router = VaultRouter()
        let rule = RoutingRule(
            name: "Sub", outputFolder: "/tmp/v", filenameTemplate: "{{title}}", audioSubfolder: "_attachments")
        let cfg = SedaConfig(routingRules: [rule], audioRetentionMode: .nextToTranscript)
        let target = router.resolve(meeting: MeetingRecord(title: "A/B:C", startedAt: Date()), config: cfg)
        #expect(target.audioWikilink?.hasPrefix("_attachments/") == true)
        #expect(VaultRouter.slugify("!!!") == "meeting")
        #expect(VaultRouter.sanitizeFilename("   ") == "Meeting")

        // MarkdownExporter BOM + CRLF + missing markers + >=1h timestamp
        let exporter = MarkdownExporter()
        #expect(exporter.formatTimestamp(3665) == "01:01:05")
        let m = MeetingRecord(
            title: "Agenda Note",
            startedAt: Date(),
            durationSeconds: 3700,
            transcript: TranscriptResult(engineName: "scribe", utterances: [], durationSeconds: 3700),
            summaryMarkdown: "- Bullet"
        )
        let updated = exporter.surgicalUpdate(
            existingMarkdown: "\u{FEFF}# Pre-existing Agenda\r\n- Item 1\r\n", meeting: m, audioWikilink: nil)
        #expect(updated.contains("# Pre-existing Agenda"))
        #expect(updated.contains("## Summary"))
        #expect(updated.contains("## Transcript"))

        // Error descriptions
        let sttErrors: [STTError] = [
            .missingAPIKey, .emptyAudio, .unauthorized, .rateLimited(retryAfterSeconds: 5), .apiError(500, "x"),
            .decodingFailed("y"),
        ]
        for e in sttErrors { #expect(e.errorDescription?.isEmpty == false) }

        let audioErrors: [AudioCaptureError] = [
            .writerInitializationFailed("a"), .assetWriterFailed("b"), .tapCreationFailed(-1),
            .aggregateDeviceFailed(-2), .ioProcFailed(-3), .engineAlreadyRunning, .notRecording,
        ]
        for e in audioErrors { #expect(e.errorDescription?.isEmpty == false) }

        #expect(KeychainError.unexpectedStatus(-25300).errorDescription?.contains("-25300") == true)
        #expect(KeychainError.invalidData.errorDescription?.isEmpty == false)
    }
}

extension CoreEdgeBranchesTests {
    @Test(
        "Re-transcription only deletes the original pending recording",
        arguments: ["retry", "pinned", "legacy", "replaced", "keep"])
    func pendingCleanup(scenario: String) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let store = MeetingStore(baseDirectory: root.appendingPathComponent("store"))
        let pipe = MeetingPipeline(store: store, sttProvider: SimpleSTT(), llmProviderFactory: { _ in nil })
        let audio = root.appendingPathComponent("meeting.m4a")
        let note = root.appendingPathComponent("note.md")
        try Data("original".utf8).write(to: audio)
        try Data("Note".utf8).write(to: note)
        var record = MeetingRecord(
            title: "Fixture", startedAt: Date(), status: .synced,
            audioPath: audio.path, markdownPath: note.path, pinAudio: scenario == "pinned")
        if scenario != "legacy" {
            record.pendingAudioDeletion = MeetingPipeline.audioIdentity(audio)
            try #require(record.pendingAudioDeletion != nil)
        }
        try await store.save(record)
        if scenario == "replaced" {
            try Data("different recording".utf8).write(to: audio, options: .atomic)
        }
        let config = SedaConfig(
            userDisplayName: "Ali", defaultOutputFolder: root.path,
            audioRetentionMode: scenario == "keep" ? .nextToTranscript : .deleteAfterTranscription)
        let result = try await pipe.retranscribe(meetingId: record.id, config: config)
        let saved = try #require(try await store.load(id: record.id))
        #expect(result.status == .synced)
        #expect(saved.audioPath == (scenario == "retry" ? nil : audio.path))
        #expect(fm.fileExists(atPath: audio.path) == (scenario != "retry"))
        if scenario == "replaced" {
            #expect(try Data(contentsOf: audio) == Data("different recording".utf8))
            #expect(saved.notices?.last?.contains("could not be deleted") == true)
            #expect(saved.pendingAudioDeletion == record.pendingAudioDeletion)
        } else {
            #expect(saved.pendingAudioDeletion == nil)
        }
    }

    @Test("Cleanup metadata failure keeps the completed export and prior notices")
    func cleanupSaveFailure() async throws {
        let fm = FileManager.default
        let blocked = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: blocked) }
        try Data().write(to: blocked)
        let meeting = MeetingRecord(
            title: "Saved", startedAt: Date(), status: .synced,
            markdownPath: "/fixture.md", notices: ["Existing"])
        let result = await MeetingPipeline.saveCleanup(meeting, store: MeetingStore(baseDirectory: blocked))
        #expect(result.status == .synced)
        #expect(result.markdownPath == meeting.markdownPath)
        #expect(result.notices?.first == "Existing")
        #expect(result.notices?.last?.contains("cleanup status") == true)
    }
}
