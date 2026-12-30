import Foundation
import Testing

@testable import SedaCore

private final class ScriptedHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [(Int, Data, [String: String])]
    private(set) var bodies: [String] = []

    init(_ replies: [(Int, Data, [String: String])]) { self.replies = replies }

    convenience init(_ status: Int, _ body: String, headers: [String: String] = [:]) {
        self.init([(status, Data(body.utf8), headers)])
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (status, body, headers) = lock.withLock { replies.removeFirst() }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        return (body, response)
    }

    func upload(for request: URLRequest, fromFile fileURL: URL) async throws -> (Data, HTTPURLResponse) {
        let sent = try String(contentsOf: fileURL, encoding: .utf8)
        lock.withLock { bodies.append(sent) }
        return try await data(for: request)
    }
}

private struct FixedSplitter: AudioSplitting {
    let left: URL?
    let right: URL?

    func splitStereoToMonoTracks(audioURL: URL) async throws -> SplitAudioTracks {
        let work = audioURL.deletingLastPathComponent().appendingPathComponent("split")
        return SplitAudioTracks(leftURL: left, rightURL: right, durationSeconds: 5, tempDirectory: work)
    }
}

private struct FixedSTT: STTProvider {
    let engineName = "fixed"
    var micSilent = false

    func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult {
        TranscriptResult(
            engineName: engineName,
            utterances: [Utterance(speakerId: "ch1_speaker_0", startTime: 0, endTime: 1, text: "Hi", channel: 1)],
            durationSeconds: 5, micChannelSilent: micSilent)
    }
}

private func withTemporaryFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

@Suite("Failure and boundary paths")
struct FailurePathTests {
    private func scribe(_ http: ScriptedHTTP, left: URL?, right: URL? = nil, key: String? = "key", retries: Int = 1)
        -> ElevenLabsScribeClient
    {
        ElevenLabsScribeClient(
            http: http, secrets: InMemorySecretStore(initial: key.map { [.elevenLabsAPIKey: $0] } ?? [:]),
            splitter: FixedSplitter(left: left, right: right), maxRetries: retries)
    }

    @Test("Scribe needs a key and an audible channel before it uploads anything")
    func scribePreconditions() async throws {
        try await withTemporaryFolder { folder in
            let audio = folder.appendingPathComponent("a.m4a")
            try Data("audio".utf8).write(to: audio)
            let http = ScriptedHTTP([])
            for key in [nil, ""] {
                await #expect(throws: STTError.missingAPIKey) {
                    try await scribe(http, left: audio, key: key).transcribe(audioURL: audio, hints: .init())
                }
            }
            await #expect(throws: STTError.emptyAudio) {
                try await scribe(http, left: nil).transcribe(audioURL: audio, hints: .init())
            }
            #expect(http.bodies.isEmpty)
        }
    }

    @Test("Scribe retries a rate limit, then reports the server's wait")
    func scribeRateLimit() async throws {
        try await withTemporaryFolder { folder in
            let audio = folder.appendingPathComponent("a.m4a")
            try Data("audio".utf8).write(to: audio)
            let limited = (429, Data(), ["Retry-After": "0"])
            let recovers = ScriptedHTTP([limited, (200, Data(#"{"language_code":"eng"}"#.utf8), [:])])
            let result = try await scribe(recovers, left: audio).transcribe(audioURL: audio, hints: .init())
            #expect(result.utterances.isEmpty)
            #expect(result.languageCode == "eng")
            #expect(recovers.bodies.count == 2)

            let exhausted = ScriptedHTTP([limited, limited])
            await #expect(throws: STTError.rateLimited(retryAfterSeconds: 0)) {
                try await scribe(exhausted, left: audio).transcribe(audioURL: audio, hints: .init())
            }
            #expect(exhausted.bodies.count == 2)
        }
    }

    @Test("Scribe reports server errors and malformed replies")
    func scribeBadReplies() async throws {
        try await withTemporaryFolder { folder in
            let audio = folder.appendingPathComponent("a.m4a")
            try Data("audio".utf8).write(to: audio)
            await #expect(throws: STTError.apiError(503, "down")) {
                try await scribe(ScriptedHTTP(503, "down"), left: audio).transcribe(audioURL: audio, hints: .init())
            }
            await #expect(throws: STTError.apiError(500, "")) {
                try await scribe(ScriptedHTTP([(500, Data([0xFF]), [:])]), left: audio)
                    .transcribe(audioURL: audio, hints: .init())
            }
            let error = await #expect(throws: STTError.self) {
                try await scribe(ScriptedHTTP(200, "not json"), left: audio).transcribe(audioURL: audio, hints: .init())
            }
            guard case .decodingFailed = error else {
                Issue.record("Expected decodingFailed, got \(String(describing: error))")
                return
            }
        }
    }

    @Test("Scribe fills missing word fields and sends a forced language")
    func scribeSparseWords() async throws {
        try await withTemporaryFolder { folder in
            let audio = folder.appendingPathComponent("a.m4a")
            try Data("audio".utf8).write(to: audio)
            let sparse = Data(#"{"words":[{"text":"hello"},{"text":" ","type":"spacing"},{"text":"there"}]}"#.utf8)
            let http = ScriptedHTTP([(200, sparse, [:])])
            let result = try await scribe(http, left: nil, right: audio)
                .transcribe(audioURL: audio, hints: .init(forceLanguageCode: "fas"))
            #expect(http.bodies[0].contains("name=\"language_code\"\r\n\r\nfas"))
            #expect(result.utterances.map(\.text) == ["hello there"])
            #expect(result.utterances.map(\.speakerId) == ["ch1_speaker_0"])
            #expect(result.utterances.first?.startTime == 0)
        }
    }

    @Test("Words that start together keep the microphone first, and no words give no utterances")
    func wordOrder() {
        func word(_ id: String, _ channel: Int) -> TimedWord {
            TimedWord(speakerId: id, channel: channel, start: 1, end: 2, text: id)
        }
        let merged = ElevenLabsScribeClient.mergeWordsIntoUtterances([word("remote", 1), word("mic", 0)])
        #expect(merged.map(\.speakerId) == ["mic", "remote"])
        #expect(ElevenLabsScribeClient.mergeWordsIntoUtterances([]).isEmpty)
    }

    @Test("A reply that is not HTTP is an error")
    func nonHTTPReply() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appendingPathComponent("reply.txt")
            try Data("x".utf8).write(to: file)
            let error = await #expect(throws: HTTPClientError.self) {
                try await URLSessionHTTPClient().data(for: URLRequest(url: file))
            }
            #expect(error?.errorDescription == "Expected HTTPURLResponse")
        }
    }

    @Test("Every AI provider reports an unreadable error body as empty text")
    func unreadableErrorBodies() async {
        let bad = [(502, Data([0xFF]), [String: String]())]
        let providers: [any LLMProvider] = [
            AnthropicLLMProvider(http: ScriptedHTTP(bad), apiKey: "k", model: "m"),
            OpenAICompatibleLLMProvider(http: ScriptedHTTP(bad), apiKey: "k", model: "m"),
            GeminiLLMProvider(http: ScriptedHTTP(bad), apiKey: "k", model: "m"),
        ]
        for provider in providers {
            await #expect(throws: LLMError.apiError(502, "")) {
                try await provider.complete(systemPrompt: "s", userPrompt: "u")
            }
        }
    }

    @Test("A routing rule needs its account, calendar and a valid title pattern to match")
    func routingMismatches() {
        let start = Date(timeIntervalSince1970: 1_765_200_000)
        let event = CalendarEventContext(
            eventId: "e", accountEmail: "me@example.com", calendarId: "primary", calendarName: "Work",
            title: "Sync", startDate: start, endDate: start.addingTimeInterval(60))
        let meeting = MeetingRecord(title: "Sync", startedAt: start, calendarEvent: event)
        func matched(_ rule: RoutingRule, _ record: MeetingRecord) -> String? {
            VaultRouter().resolve(
                meeting: record, config: SedaConfig(defaultOutputFolder: "/tmp/v", routingRules: [rule])
            ).matchedRuleName
        }
        func rule(account: String? = nil, calendar: String? = nil, title: String? = nil) -> RoutingRule {
            RoutingRule(
                name: "R", accountEmail: account, calendarId: calendar, titleRegex: title, outputFolder: "/tmp/r")
        }
        #expect(matched(rule(account: "ME@example.com", calendar: "Primary", title: "^sync$"), meeting) == "R")
        #expect(matched(rule(account: "other@example.com"), meeting) == nil)
        #expect(matched(rule(calendar: "team"), meeting) == nil)
        #expect(matched(rule(title: "("), meeting) == nil)
        #expect(matched(rule(title: "standup"), meeting) == nil)
        #expect(matched(rule(account: "me@example.com"), MeetingRecord(title: "Sync", startedAt: start)) == nil)
    }

    @Test("Unclosed frontmatter keeps the user's text, and a summary lands above the transcript")
    func markdownRepairs() throws {
        let exporter = MarkdownExporter()
        let meeting = MeetingRecord(
            title: "Sync", startedAt: Date(timeIntervalSince1970: 1_765_200_000), summaryMarkdown: "- Decision")
        let unclosed = exporter.surgicalUpdate(
            existingMarkdown: "---\ntags: work\nMy notes", meeting: meeting, audioWikilink: nil)
        #expect(unclosed.contains("---\ntags: work\nMy notes"))

        let transcriptOnly = "# Sync\n\n\(MarkdownExporter.transcriptStart)\nold\n\(MarkdownExporter.transcriptEnd)\n"
        let updated = exporter.surgicalUpdate(existingMarkdown: transcriptOnly, meeting: meeting, audioWikilink: nil)
        let summary = try #require(updated.range(of: MarkdownExporter.summaryStart))
        let transcript = try #require(updated.range(of: MarkdownExporter.transcriptStart))
        #expect(summary.lowerBound < transcript.lowerBound)
        #expect(!updated.contains("\nold\n"))
    }

    @Test("The pipeline reports missing meetings and audio, and notes a broken AI provider")
    func pipelineMissingData() async throws {
        try await withTemporaryFolder { folder in
            let store = MeetingStore(baseDirectory: folder.appendingPathComponent("store"))
            let config = SedaConfig(userDisplayName: "Sam", defaultOutputFolder: folder.path)
            let pipeline = MeetingPipeline(
                store: store, sttProvider: FixedSTT(micSilent: true),
                llmProviderFactory: { _ in throw LLMError.emptyResponse })
            let renamed = try await pipeline.renameSpeaker(
                meetingId: UUID(), speakerId: "ch1_speaker_0", newName: "Lee", config: config)
            #expect(renamed == nil)
            await #expect(throws: STTError.emptyAudio) {
                try await pipeline.retranscribe(meetingId: UUID(), config: config)
            }

            let lost = MeetingRecord(title: "Lost", startedAt: Date())
            await #expect(throws: STTError.emptyAudio) {
                try await pipeline.processCompletedRecording(
                    meeting: lost, recordedAudioURL: folder.appendingPathComponent("gone.m4a"), config: config)
            }
            #expect(try await store.load(id: lost.id)?.status == .failed)

            let audio = folder.appendingPathComponent("in.m4a")
            try Data("audio".utf8).write(to: audio)
            let done = try await pipeline.processCompletedRecording(
                meeting: MeetingRecord(title: "Kept", startedAt: Date()), recordedAudioURL: audio, config: config)
            let notices = try #require(done.notices)
            #expect(notices.contains { $0.contains("Sam is missing from this transcript") })
            #expect(notices.contains { $0.contains("LLM returned an empty response.") })
        }
        #expect(RecordingUpdateError.busy.errorDescription?.contains("still in progress") == true)
        #expect(RecordingUpdateError.sharedFiles.errorDescription?.contains("Another recording") == true)
    }

    @Test("Recovery deletes journals too short to hold audio and ignores other files")
    func shortJournals() async throws {
        try await withTemporaryFolder { folder in
            let store = MeetingStore(baseDirectory: folder.appendingPathComponent("store"))
            let staging = folder.appendingPathComponent("staging")
            func recover() async -> [RecoveredRecording] {
                await RecordingRecovery.recoverInterruptedRecordings(stagingDirectory: staging, store: store)
            }
            #expect(await recover().isEmpty)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let note = staging.appendingPathComponent("notes.txt")
            try Data("keep".utf8).write(to: note)
            #expect(await recover().isEmpty)
            let journal = staging.appendingPathComponent("short.\(DualChannelWriter.journalExtension)")
            try Data(count: 100).write(to: journal)
            let stale = RecordingRecovery.rebuildURL(for: journal)
            let other = RecordingRecovery.rebuildURL(for: staging.appendingPathComponent("other.seda-pcm"))
            try Data([1]).write(to: stale)
            try Data([2]).write(to: other)
            #expect(await recover().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: stale.path))
            #expect(try Data(contentsOf: other) == Data([2]))
            #expect(!FileManager.default.fileExists(atPath: journal.path))
            #expect(FileManager.default.fileExists(atPath: note.path))
        }
    }

    @Test("Turning scheduled starts off clears an open reminder")
    func reminderTurnedOff() async {
        let start = Date(timeIntervalSince1970: 1_765_200_000)
        let event = CalendarEventContext(
            eventId: "e", accountEmail: "me@example.com", calendarId: "primary", calendarName: "Work",
            title: "Sync", startDate: start, endDate: start.addingTimeInterval(1800))
        let call = [ActiveCallProcess(pid: 9, bundleId: "us.zoom.xos")]
        let detector = MeetingDetector()
        _ = await detector.tick(
            now: start, activeProcesses: call, calendarEvents: [event], config: .init(scheduledMeetingStart: .ask))
        #expect(await detector.state == .promptingScheduled(event: event))
        let actions = await detector.tick(
            now: start.addingTimeInterval(1), activeProcesses: call, calendarEvents: [event],
            config: .init(scheduledMeetingStart: .off))
        #expect(actions == [.clearPrompt])
        #expect(await detector.state == .idle)
    }

    @Test("Calendar lists load with the account token, and a refusal is reported")
    func calendarList() async throws {
        func service(_ status: Int, _ body: Data) -> GoogleCalendarService {
            let token = Data(#"{"access_token":"t","expires_in":3600}"#.utf8)
            let http = ScriptedHTTP([(200, token, [:]), (status, body, [:])])
            let secrets = InMemorySecretStore(initial: [
                .googleClientSecret: "s", .googleRefreshToken(accountEmail: "me@example.com"): "r",
            ])
            return GoogleCalendarService(
                http: http, oauth: GoogleOAuthClient(http: http, secrets: secrets), secrets: secrets)
        }
        let list = Data(#"{"items":[{"id":"primary","summary":"Work","primary":true}]}"#.utf8)
        let items = try await service(200, list).listCalendars(for: "me@example.com", clientId: "c")
        #expect(items == [GoogleCalendarListItem(id: "primary", summary: "Work", primary: true)])
        #expect(items.first?.id == "primary")
        #expect(try await service(200, Data("{}".utf8)).listCalendars(for: "me@example.com", clientId: "c").isEmpty)
        for (body, text) in [(Data("no".utf8), "HTTP 403: no"), (Data([0xFF]), "HTTP 403: ")] {
            let error = await #expect(throws: HTTPClientError.self) {
                try await service(403, body).listCalendars(for: "me@example.com", clientId: "c")
            }
            #expect(error?.errorDescription == text)
        }
    }
}

extension FailurePathTests {
    @Test(
        "Malformed retry headers never produce negative wait times",
        arguments: ["-5", "later", "9999999999999999999999999999"])
    func invalidRetryHeader(_ header: String) async throws {
        try await withTemporaryFolder { folder in
            let audio = folder.appendingPathComponent("fixture.m4a")
            try Data("audio".utf8).write(to: audio)
            let http = ScriptedHTTP(429, "", headers: ["Retry-After": header])
            await #expect(throws: STTError.rateLimited(retryAfterSeconds: nil)) {
                try await scribe(http, left: audio, retries: 0).transcribe(audioURL: audio, hints: .init())
            }
            #expect(http.bodies.count == 1)
        }
    }
}

extension FailurePathTests {
    @Test("A negative server delay falls back to normal retry and preserves untimed microphone words")
    func malformedRetryRecovers() async throws {
        try await withTemporaryFolder { folder in
            let audio = folder.appendingPathComponent("fixture.m4a")
            try Data("audio".utf8).write(to: audio)
            let words = Data(#"{"words":[{"text":"hello"},{"text":"again","start":1.5}]}"#.utf8)
            let http = ScriptedHTTP([
                (429, Data(), ["Retry-After": "-5"]), (200, words, [:]), (200, Data("{}".utf8), [:]),
            ])
            let result = try await scribe(http, left: audio, right: audio).transcribe(audioURL: audio, hints: .init())
            #expect(http.bodies.count == 3)
            #expect(http.bodies.first == http.bodies.dropFirst().first)
            #expect(result.utterances.map(\.text) == ["hello again"])
            #expect(result.utterances.first?.startTime == 0)
            #expect(result.utterances.first?.endTime == 1.5)
            #expect(result.utterances.first?.speakerId == "ch0_local")
            #expect(
                STTError.rateLimited(retryAfterSeconds: nil).errorDescription == "ElevenLabs rate limit hit (HTTP 429)."
            )
        }
    }

    @Test("An unreadable track leaves no partial multipart file behind")
    func incompleteUploadCleanup() async throws {
        try await withTemporaryFolder { folder in
            let missing = folder.appendingPathComponent("missing.m4a")
            let client = scribe(ScriptedHTTP([]), left: missing)
            #expect(throws: CocoaError.self) {
                try client.buildMultipartFile(
                    fileURL: missing, boundary: "fixture", diarize: false, hints: .init(), directory: folder)
            }
            let entries = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(entries.isEmpty)
        }
    }
}

extension FailurePathTests {
    private actor CancelAtRateLimit: HTTPClient {
        private(set) var uploads: [URL] = []

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            Issue.record("Expected a file upload")
            throw URLError(.badURL)
        }

        func upload(for request: URLRequest, fromFile fileURL: URL) async throws -> (Data, HTTPURLResponse) {
            uploads.append(fileURL)
            #expect(FileManager.default.fileExists(atPath: fileURL.path))
            // Cancel at the retry boundary without racing a timer or cancelling the test itself.
            withUnsafeCurrentTask { $0?.cancel() }
            let response = HTTPURLResponse(
                url: try #require(request.url), statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "15"])
            return (Data(), try #require(response))
        }
    }

    @Test("Cancelling at the rate limit stops retries and cleans up both temporary files")
    func cancelTranscriptionRetry() async throws {
        try await withTemporaryFolder { folder in
            let source = folder.appendingPathComponent("original.m4a")
            let split = folder.appendingPathComponent("split")
            let track = split.appendingPathComponent("mic.m4a")
            try FileManager.default.createDirectory(at: split, withIntermediateDirectories: false)
            try Data("source".utf8).write(to: source)
            try Data("track".utf8).write(to: track)
            let http = CancelAtRateLimit()
            let client = ElevenLabsScribeClient(
                http: http, secrets: InMemorySecretStore(initial: [.elevenLabsAPIKey: "fixture"]),
                splitter: FixedSplitter(left: track, right: nil), maxRetries: 1)
            let job = Task { try await client.transcribe(audioURL: source, hints: .init()) }
            await #expect(throws: CancellationError.self) { try await job.value }
            let uploads = await http.uploads
            #expect(uploads.count == 1)
            let multipart = try #require(uploads.first)
            #expect(!FileManager.default.fileExists(atPath: multipart.path))
            #expect(!FileManager.default.fileExists(atPath: split.path))
            #expect(try Data(contentsOf: source) == Data("source".utf8))
        }
    }
}
