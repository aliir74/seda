@preconcurrency import AVFoundation
import Foundation
import Testing

@testable import SedaCore

// Regression tests for the Eng Daily (2026-12-09) bugs: the local user was missing (mic channel
// recorded as zeros) and one remote person was split into two speakers.

/// Deinterleaved Float32 format; more than 2 channels needs an explicit layout (like the VP tap).
private func pcmFormat(channels: AVAudioChannelCount, sampleRate: Double) -> AVAudioFormat {
    if channels <= 2 {
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: channels, interleaved: false)!
    }
    let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))!
    return AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false, channelLayout: layout)
}

private func sineBuffer(channels: AVAudioChannelCount, sampleRate: Double, frames: AVAudioFrameCount)
    -> AVAudioPCMBuffer
{
    let format = pcmFormat(channels: channels, sampleRate: sampleRate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for ch in 0..<Int(channels) {
        let data = buffer.floatChannelData![ch]
        for i in 0..<Int(frames) {
            data[i] = 0.5 * Float(sin(2 * Double.pi * 440 * Double(i) / sampleRate))
        }
    }
    return buffer
}

private func rms(_ samples: [Float]) -> Float {
    guard !samples.isEmpty else { return 0 }
    return sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
}

private struct ThrowingLLM: LLMProvider {
    func complete(systemPrompt: String, userPrompt: String) async throws -> String {
        throw LLMError.apiError(404, "models/gemini-2.5-flash is no longer available")
    }
}

private final class PromptCapturingLLM: LLMProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var prompts: [String] = []
    let response: String
    init(response: String) { self.response = response }
    var lastPrompt: String? { lock.withLock { prompts.last } }
    func complete(systemPrompt: String, userPrompt: String) async throws -> String {
        lock.withLock { prompts.append(systemPrompt + "\n" + userPrompt) }
        return response
    }
}

private struct FixedSTT: STTProvider {
    let engineName = "fixed"
    let result: TranscriptResult
    func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult { result }
}

private let engDaily: CalendarEventContext = {
    let now = Date(timeIntervalSince1970: 1_765_200_000)
    return CalendarEventContext(
        eventId: "eng-daily",
        accountEmail: "ali@ovou.com",
        calendarId: "primary",
        calendarName: "ali@ovou.com",
        title: "Eng Daily",
        startDate: now,
        endDate: now.addingTimeInterval(1800),
        attendees: [
            Attendee(email: "ali@ovou.com", isSelf: true),
            Attendee(email: "zahra@ovou.com", isSelf: false),
            Attendee(email: "amir.zare@novaan.studio", isSelf: false),
            Attendee(email: "reza@ovou.com", isSelf: false),
        ]
    )
}()

private let splitTranscript = TranscriptResult(
    engineName: "elevenlabs-scribe-v2",
    utterances: [
        Utterance(
            speakerId: "ch1_speaker_1", startTime: 7, endTime: 9, text: "Salam, Zahra. How is everything?", channel: 1),
        Utterance(speakerId: "ch1_speaker_0", startTime: 9, endTime: 10, text: "You good?", channel: 1),
        Utterance(speakerId: "ch1_speaker_2", startTime: 370, endTime: 372, text: "This is an old user", channel: 1),
        Utterance(
            speakerId: "ch1_speaker_1", startTime: 493, endTime: 495, text: "Zahra, do you mind if you explain-",
            channel: 1),
        Utterance(speakerId: "ch1_speaker_2", startTime: 498, endTime: 500, text: "I have two questions.", channel: 1),
    ],
    durationSeconds: 1147
)

@Suite("Speaker identification fixes")
struct SpeakerIdentificationFixTests {
    // MARK: Mic channel

    @Test("Voice-processing 3-channel mic buffer downmixes to audible 48 kHz mono, not zeros")
    func threeChannelDownmixIsAudible() {
        let downmixer = MicDownmixer(
            sourceFormat: pcmFormat(channels: 3, sampleRate: 44_100),
            targetSampleRate: 48_000
        )
        var output: [Float] = []
        for _ in 0..<10 {
            output += downmixer.downmix(sineBuffer(channels: 3, sampleRate: 44_100, frames: 4410))
        }
        // 1 s of 44.1 kHz input becomes about 1 s at 48 kHz (minus converter latency).
        #expect(output.count > 46_000)
        #expect(rms(output) > 0.2)
    }

    @Test("Mono mic at the target rate passes through unchanged")
    func monoSameRatePassThrough() {
        let downmixer = MicDownmixer(
            sourceFormat: AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!,
            targetSampleRate: 48_000
        )
        let buffer = sineBuffer(channels: 1, sampleRate: 48_000, frames: 2048)
        let out = downmixer.downmix(buffer)
        #expect(out.count == 2048)
        #expect(out == Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 2048)))
    }

    @Test("Empty buffer yields no samples")
    func emptyBuffer() {
        let format = pcmFormat(channels: 3, sampleRate: 44_100)
        let downmixer = MicDownmixer(sourceFormat: format, targetSampleRate: 48_000)
        let empty = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16)!
        #expect(downmixer.downmix(empty).isEmpty)
    }

    // MARK: STT hints

    @Test("Pipeline no longer sends the invitee count as num_speakers")
    func pipelineSendsNoSpeakerCountHint() async throws {
        final class HintRecorder: STTProvider, @unchecked Sendable {
            let engineName = "recorder"
            private let lock = NSLock()
            private var seen: [TranscriptionHints] = []
            var hints: TranscriptionHints? { lock.withLock { seen.first } }
            func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult {
                lock.withLock { seen.append(hints) }
                return splitTranscript
            }
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let audio = tmp.appendingPathComponent("a.m4a")
        try Data("x".utf8).write(to: audio)

        let recorder = HintRecorder()
        let pipeline = MeetingPipeline(
            store: MeetingStore(baseDirectory: tmp.appendingPathComponent("store")),
            sttProvider: recorder,
            llmProviderFactory: { _ in nil }
        )
        let config = SedaConfig(userDisplayName: "Ali", defaultOutputFolder: tmp.appendingPathComponent("vault").path)
        _ = try await pipeline.processCompletedRecording(
            meeting: MeetingRecord(title: "Eng Daily", startedAt: Date(), calendarEvent: engDaily),
            recordedAudioURL: audio,
            config: config
        )
        #expect(recorder.hints != nil)
        #expect(recorder.hints?.expectedSpeakerCount == nil)
    }

    // MARK: Attribution

    @Test("LLM can give two diarized IDs the same name; they show as one speaker")
    func splitPersonMergesIntoOneGroup() async {
        let llm = PromptCapturingLLM(
            response: """
                {"ch1_speaker_0": {"name": "zahra", "confidence": 0.95, "reason": "Greeted as Zahra"},
                 "ch1_speaker_1": {"name": "amir.zare", "confidence": 0.9, "reason": "Runs the meeting"},
                 "ch1_speaker_2": {"name": "Zahra", "confidence": 0.95, "reason": "Answers 'Zahra, do you mind'"}}
                """)
        let result = await SpeakerAttributor().attributeWithDiagnostics(
            transcript: splitTranscript, calendarEvent: engDaily, userDisplayName: "Ali", llm: llm
        )
        #expect(result.warning == nil)

        var record = MeetingRecord(title: "Eng Daily", startedAt: Date(), speakerMappings: result.mappings)
        record.status = .needsReview
        #expect(record.speakerGroups.count == 2)
        #expect(record.speakerGroups[0].speakerIds == ["ch1_speaker_1"])
        #expect(Set(record.speakerGroups[1].speakerIds) == ["ch1_speaker_0", "ch1_speaker_2"])
        #expect(record.resolvedSpeakerNames == ["amir.zare", "zahra"])
        #expect(record.unconfirmedSpeakerCount == 0)

        // The prompt carries the full conversation, so names said aloud are evidence.
        let prompt = llm.lastPrompt ?? ""
        #expect(prompt.contains("[08:13] ch1_speaker_1: Zahra, do you mind if you explain-"))
        #expect(prompt.contains("split ONE person into several speaker IDs"))
    }

    @Test("A failing LLM call surfaces a warning instead of vanishing")
    func llmFailureSurfacesWarning() async {
        let result = await SpeakerAttributor().attributeWithDiagnostics(
            transcript: splitTranscript, calendarEvent: engDaily, userDisplayName: "Ali", llm: ThrowingLLM()
        )
        #expect(result.mappings.map(\.displayName) == ["Speaker 1", "Speaker 2", "Speaker 3"])
        #expect(result.warning?.contains("HTTP 404") == true)
    }

    @Test("Invalid JSON from the LLM surfaces a warning")
    func invalidJSONSurfacesWarning() async {
        let result = await SpeakerAttributor().attributeWithDiagnostics(
            transcript: splitTranscript, calendarEvent: engDaily, userDisplayName: "Ali",
            llm: PromptCapturingLLM(response: "sorry, no idea")
        )
        #expect(result.warning?.contains("valid JSON") == true)
    }

    @Test("Long transcripts are truncated but keep excerpts for every speaker")
    func longTranscriptKeepsEverySpeaker() {
        var utterances: [Utterance] = []
        for i in 0..<2000 {
            utterances.append(
                Utterance(
                    speakerId: "ch1_speaker_0", startTime: Double(i), endTime: Double(i) + 1,
                    text: String(repeating: "word ", count: 20), channel: 1))
        }
        utterances.append(
            Utterance(speakerId: "ch1_speaker_9", startTime: 5000, endTime: 5001, text: "late joiner", channel: 1))
        utterances.append(
            Utterance(speakerId: "ch0_local", startTime: 5002, endTime: 5003, text: "welcome", channel: 0))
        let text = SpeakerAttributor.transcriptForPrompt(
            TranscriptResult(engineName: "t", utterances: utterances, durationSeconds: 5003),
            userDisplayName: "Ali"
        )
        #expect(text.count <= SpeakerAttributor.transcriptCharacterBudget + 200)
        #expect(text.contains("[... transcript truncated ...]"))
        #expect(text.contains("ch1_speaker_9: late joiner"))
        #expect(text.contains("ch0_local (Ali): welcome"))
    }

    // MARK: Grouping and rename

    @Test("Renaming a guessed speaker to an existing name merges it; renaming the group renames all IDs")
    func manualRenameMergesAndGroupRename() {
        var record = MeetingRecord(
            title: "Eng Daily",
            startedAt: Date(),
            status: .needsReview,
            speakerMappings: [
                SpeakerMapping(speakerId: "ch1_speaker_0", displayName: "zahra", confidence: 1, source: .manual),
                SpeakerMapping(speakerId: "ch1_speaker_1", displayName: "amir.zare", confidence: 1, source: .manual),
                SpeakerMapping(speakerId: "ch1_speaker_2", displayName: "Speaker 3", confidence: 0, source: .llm),
            ]
        )
        #expect(record.speakerGroups.count == 3)
        #expect(record.unconfirmedSpeakerCount == 1)

        record.renameSpeakerGroup(containing: "ch1_speaker_2", to: "zahra")
        #expect(record.speakerGroups.count == 2)
        #expect(record.status == .synced)

        record.renameSpeakerGroup(containing: "ch1_speaker_0", to: "Zahra Ahmadi")
        #expect(record.resolvedSpeakerName(for: "ch1_speaker_2") == "Zahra Ahmadi")
        #expect(record.resolvedSpeakerName(for: "ch1_speaker_1") == "amir.zare")

        record.renameSpeakerGroup(containing: "ch1_unknown", to: "Reza")
        #expect(record.resolvedSpeakerName(for: "ch1_unknown") == "Reza")
    }

    @Test("A group stays unconfirmed while any of its IDs is still a guess")
    func groupWithGuessNeedsConfirmation() {
        let record = MeetingRecord(
            title: "x",
            startedAt: Date(),
            speakerMappings: [
                SpeakerMapping(speakerId: "a", displayName: "zahra", confidence: 0.95, source: .llm),
                SpeakerMapping(speakerId: "b", displayName: "zahra", confidence: 0.5, source: .llm, reason: "weak"),
            ]
        )
        let group = record.speakerGroups[0]
        #expect(group.needsConfirmation)
        #expect(group.confidence == SpeakerAttributor.offListConfidenceCap)
        #expect(group.reason == "weak")
        #expect(group.id == "a")
        #expect(!group.isLocal)
    }

    // MARK: Notices

    @Test("Silent mic and failed attribution both become notices on the meeting")
    func pipelineRecordsNotices() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let audio = tmp.appendingPathComponent("a.m4a")
        try Data("x".utf8).write(to: audio)

        let silentMic = TranscriptResult(
            engineName: "elevenlabs-scribe-v2",
            utterances: splitTranscript.utterances,
            durationSeconds: 1147,
            micChannelSilent: true
        )
        let pipeline = MeetingPipeline(
            store: MeetingStore(baseDirectory: tmp.appendingPathComponent("store")),
            sttProvider: FixedSTT(result: silentMic),
            llmProviderFactory: { _ in ThrowingLLM() }
        )
        let config = SedaConfig(userDisplayName: "Ali", defaultOutputFolder: tmp.appendingPathComponent("vault").path)
        let processed = try await pipeline.processCompletedRecording(
            meeting: MeetingRecord(title: "Eng Daily", startedAt: Date(), calendarEvent: engDaily),
            recordedAudioURL: audio,
            config: config
        )
        let notices = processed.notices ?? []
        #expect(notices.count == 2)
        #expect(notices[0].contains("microphone channel was silent"))
        #expect(notices[1].contains("HTTP 404"))
    }

    @Test("Records saved before notices/micChannelSilent existed still decode")
    func legacyRecordDecodes() throws {
        let legacy = """
            {"id":"CA6B40D4-E152-49A8-B48A-1959EBE5B58B","title":"Eng Daily","startedAt":0,"durationSeconds":0,
             "status":"needsReview","speakerMappings":[],"pinAudio":false,"updatedAt":0,
             "transcript":{"engineName":"x","utterances":[],"durationSeconds":1}}
            """
        let record = try JSONDecoder().decode(MeetingRecord.self, from: Data(legacy.utf8))
        #expect(record.notices == nil)
        #expect(record.transcript?.micChannelSilent == nil)
    }

    // MARK: Cross-model review fixes

    @Test("R1: renaming only one ID splits a wrong merge without touching the other ID")
    func renameOnlyThisIdSplitsMerge() {
        var record = MeetingRecord(
            title: "x",
            startedAt: Date(),
            speakerMappings: [
                SpeakerMapping(speakerId: "a", displayName: "Lee", confidence: 0.95, source: .llm),
                SpeakerMapping(speakerId: "b", displayName: "Lee", confidence: 0.95, source: .llm),
            ]
        )
        record.renameSpeakerGroup(containing: "b", to: "Jules", onlyThisId: true)
        #expect(record.resolvedSpeakerName(for: "a") == "Lee")
        #expect(record.speakerMappings[0].source == .llm)
        #expect(record.resolvedSpeakerName(for: "b") == "Jules")
        #expect(record.speakerGroups.count == 2)
    }

    @Test("R2: one huge utterance cannot push the prompt past the budget")
    func hugeUtteranceStaysInBudget() {
        let huge = Utterance(
            speakerId: "ch1_speaker_0", startTime: 0, endTime: 1,
            text: String(repeating: "x", count: 70_000), channel: 1)
        let small = Utterance(speakerId: "ch1_speaker_1", startTime: 2, endTime: 3, text: "hello", channel: 1)
        let text = SpeakerAttributor.transcriptForPrompt(
            TranscriptResult(engineName: "t", utterances: [huge, small], durationSeconds: 3),
            userDisplayName: "Ali"
        )
        #expect(text.count <= SpeakerAttributor.transcriptCharacterBudget)
        #expect(text.contains("ch1_speaker_1: hello"))
    }

    @Test("R3: valid JSON with no usable guesses is a failure with a notice")
    func emptyGuessesSurfaceWarning() async {
        let result = await SpeakerAttributor().attributeWithDiagnostics(
            transcript: splitTranscript, calendarEvent: engDaily, userDisplayName: "Ali",
            llm: PromptCapturingLLM(response: "{}")
        )
        #expect(result.warning?.contains("no speaker guesses") == true)
        let allGuesses = result.mappings.allSatisfy { $0.needsConfirmation }
        #expect(allGuesses)
    }

    @Test("R4: a name off the invite list is never auto-confirmed")
    func offListNameNeedsConfirmation() async {
        let llm = PromptCapturingLLM(
            response: """
                {"ch1_speaker_0": {"name": "Bob", "confidence": 0.99, "reason": "guess"},
                 "ch1_speaker_1": {"name": "amir.zare", "confidence": 0.95, "reason": "runs it"},
                 "ch1_speaker_2": {"name": "ZAHRA@ovou.com", "confidence": 0.95, "reason": "email"}}
                """)
        let result = await SpeakerAttributor().attributeWithDiagnostics(
            transcript: splitTranscript, calendarEvent: engDaily, userDisplayName: "Ali", llm: llm
        )
        let byId = Dictionary(uniqueKeysWithValues: result.mappings.map { ($0.speakerId, $0) })
        #expect(byId["ch1_speaker_0"]?.needsConfirmation == true)
        #expect(byId["ch1_speaker_0"]?.confidence == SpeakerAttributor.offListConfidenceCap)
        #expect(byId["ch1_speaker_0"]?.reason?.hasPrefix("Not on the invite list") == true)
        #expect(byId["ch1_speaker_1"]?.needsConfirmation == false)
        #expect(byId["ch1_speaker_2"]?.needsConfirmation == false)
    }

    @Test("R5: interleaved stereo buffer takes channel 0 only")
    func interleavedTakesChannelZero() {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64)!
        buffer.frameLength = 64
        let data = buffer.floatChannelData![0]
        for i in 0..<64 {
            data[i * 2] = 0.125
            data[i * 2 + 1] = 0.75
        }
        let out = MicDownmixer(sourceFormat: format, targetSampleRate: 48_000).downmix(buffer)
        #expect(out.count == 64)
        let allChannelZero = out.allSatisfy { $0 == 0.125 }
        #expect(allChannelZero)
    }

    @Test("Empty meetings produce no speaker group and the first mapping owns the group identity")
    func speakerGroupIdentity() throws {
        var record = MeetingRecord(title: "Fixture", startedAt: Date())
        #expect(record.speakerGroups.isEmpty)
        let first = SpeakerMapping(speakerId: "b", displayName: "Sam", confidence: 1, source: .manual)
        let later = SpeakerMapping(speakerId: "a", displayName: "SAM", confidence: 0.4, source: .llm)
        record.speakerMappings = [first, later]
        let groups = record.speakerGroups
        #expect(groups.count == 1)
        let group = try #require(groups.first)
        #expect(group.primary == first)
        #expect(group.id == first.speakerId)
        #expect(group.displayName == first.displayName)
        #expect(group.speakerIds == ["b", "a"])
        #expect(group.confidence == later.confidence)
        record.speakerMappings = []
        #expect(record.speakerGroups.isEmpty)
    }

    @Test("Confidence and reason come from the first weakest mapping, even on a tie")
    func weakestSpeakerEvidence() {
        let first = SpeakerMapping(speakerId: "a", displayName: "Sam", confidence: 0.6, source: .llm, reason: "First")
        let second = SpeakerMapping(speakerId: "b", displayName: "Sam", confidence: 0.6, source: .llm, reason: "Second")
        let single = SpeakerGroup(mappings: [first])
        #expect(single.confidence == 0.6)
        #expect(single.reason == "First")
        let tied = SpeakerGroup(mappings: [first, second])
        #expect(tied.confidence == 0.6)
        #expect(tied.reason == "First")
    }

    // MARK: Gemini review fixes

    @Test("G2: one person prints one spelling everywhere, and a merge adopts the existing spelling")
    func groupNameIsCanonical() {
        var record = MeetingRecord(
            title: "x",
            startedAt: Date(),
            speakerMappings: [
                SpeakerMapping(speakerId: "ch1_speaker_0", displayName: "zahra", confidence: 0.95, source: .llm),
                SpeakerMapping(speakerId: "ch1_speaker_2", displayName: "Zahra", confidence: 0.95, source: .llm),
                SpeakerMapping(speakerId: "ch1_speaker_3", displayName: "Speaker 3", confidence: 0, source: .llm),
            ]
        )
        #expect(record.resolvedSpeakerName(for: "ch1_speaker_2") == "zahra")
        #expect(record.resolvedSpeakerName(for: "ch1_speaker_3") == "Speaker 3")
        #expect(record.resolvedSpeakerName(for: "missing") == "missing")
        record.renameSpeakerGroup(containing: "ch1_speaker_3", to: "ZAHRA")
        #expect(record.speakerMappings[2].displayName == "zahra")
        #expect(record.speakerGroups.count == 1)
    }

    @Test("G3: the local mic never merges with a remote speaker of the same name")
    func localNeverMergesWithRemote() {
        var record = MeetingRecord(
            title: "x",
            startedAt: Date(),
            speakerMappings: [
                SpeakerMapping(speakerId: "ch0_local", displayName: "Ali", confidence: 1, source: .deterministic),
                SpeakerMapping(speakerId: "ch1_speaker_0", displayName: "Ali", confidence: 0.4, source: .llm),
            ]
        )
        #expect(record.speakerGroups.count == 2)
        #expect(record.speakerGroups[0].isLocal)
        #expect(!record.speakerGroups[1].isLocal)
        record.renameSpeakerGroup(containing: "ch1_speaker_0", to: "Reza")
        #expect(record.resolvedSpeakerName(for: "ch0_local") == "Ali")
        #expect(record.resolvedSpeakerName(for: "ch1_speaker_0") == "Reza")
    }

    @Test("G7: a group's hint comes from its least confident member")
    func groupReasonFromShakiestMember() {
        let record = MeetingRecord(
            title: "x",
            startedAt: Date(),
            speakerMappings: [
                SpeakerMapping(
                    speakerId: "a", displayName: "Zahra", confidence: 0.95, source: .llm, reason: "Greeted as Zahra"),
                SpeakerMapping(
                    speakerId: "b", displayName: "Zahra", confidence: 0.5, source: .llm, reason: "Uncertain match"),
            ]
        )
        #expect(record.speakerGroups[0].reason == "Uncertain match")
    }

    @Test("G6: a 0 Hz source format yields no samples instead of trapping")
    func zeroSampleRateIsSafe() {
        let good = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        var asbd = good.streamDescription.pointee
        asbd.mSampleRate = 0
        guard let zero = AVAudioFormat(streamDescription: &asbd) else { return }
        let downmixer = MicDownmixer(sourceFormat: zero, targetSampleRate: 48_000)
        #expect(downmixer.downmix(sineBuffer(channels: 1, sampleRate: 48_000, frames: 256)).isEmpty)
    }

    @Test("G8: an LLM provider setup error becomes a notice")
    func providerSetupErrorBecomesNotice() async throws {
        struct SetupError: LocalizedError { var errorDescription: String? { "keychain locked" } }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let audio = tmp.appendingPathComponent("a.m4a")
        try Data("x".utf8).write(to: audio)
        let pipeline = MeetingPipeline(
            store: MeetingStore(baseDirectory: tmp.appendingPathComponent("store")),
            sttProvider: FixedSTT(result: splitTranscript),
            llmProviderFactory: { _ in throw SetupError() }
        )
        let config = SedaConfig(userDisplayName: "Ali", defaultOutputFolder: tmp.appendingPathComponent("vault").path)
        let processed = try await pipeline.processCompletedRecording(
            meeting: MeetingRecord(title: "Eng Daily", startedAt: Date(), calendarEvent: engDaily),
            recordedAudioURL: audio,
            config: config
        )
        #expect(processed.notices?.contains { $0.contains("keychain locked") } == true)
    }

    // MARK: Re-review fixes

    @Test("RR3: name and email spellings of one invitee become the same name")
    func inviteeSpellingsCanonicalized() async {
        let llm = PromptCapturingLLM(
            response: """
                {"ch1_speaker_0": {"name": "zahra", "confidence": 0.95, "reason": "a"},
                 "ch1_speaker_1": {"name": "amir.zare@novaan.studio", "confidence": 0.95, "reason": "b"},
                 "ch1_speaker_2": {"name": "ZAHRA@ovou.com", "confidence": 0.95, "reason": "c"}}
                """)
        let result = await SpeakerAttributor().attributeWithDiagnostics(
            transcript: splitTranscript, calendarEvent: engDaily, userDisplayName: "Ali", llm: llm
        )
        let names = result.mappings.map(\.displayName)
        #expect(names == ["amir.zare", "zahra", "zahra"])
        let confirmed = result.mappings.allSatisfy { !$0.needsConfirmation }
        #expect(confirmed)
    }

    @Test("RR4: 'Unknown' or zero-confidence answers are not guesses")
    func abstentionIsNotAGuess() async {
        let llm = PromptCapturingLLM(
            response: """
                {"ch1_speaker_0": {"name": "Unknown", "confidence": 0.3, "reason": "?"},
                 "ch1_speaker_1": {"name": "zahra", "confidence": 0.0, "reason": "?"},
                 "ch1_speaker_2": {"name": "unsure", "confidence": 0.2, "reason": "?"}}
                """)
        let result = await SpeakerAttributor().attributeWithDiagnostics(
            transcript: splitTranscript, calendarEvent: engDaily, userDisplayName: "Ali", llm: llm
        )
        #expect(result.warning?.contains("no speaker guesses") == true)
        let record = MeetingRecord(title: "x", startedAt: Date(), speakerMappings: result.mappings)
        #expect(record.speakerGroups.count == 3)
    }

    @Test("RR5: a group never borrows a confident member's hint")
    func groupReasonNotBorrowed() {
        let record = MeetingRecord(
            title: "x",
            startedAt: Date(),
            speakerMappings: [
                SpeakerMapping(
                    speakerId: "a", displayName: "Lee", confidence: 0.97, source: .llm, reason: "Greeted as Lee"),
                SpeakerMapping(speakerId: "b", displayName: "Lee", confidence: 0.4, source: .llm),
            ]
        )
        #expect(record.speakerGroups[0].reason == nil)
    }

    @Test("RR7: one oversized opening line does not hide later short lines")
    func oversizedLineIsSkipped() {
        var utterances = [
            Utterance(
                speakerId: "ch1_speaker_0", startTime: 0, endTime: 1,
                text: String(repeating: "x", count: 60_001), channel: 1)
        ]
        for i in 1...9 {
            utterances.append(
                Utterance(
                    speakerId: "ch1_speaker_1", startTime: Double(i), endTime: Double(i),
                    text: i == 9 ? "I'm Jules, by the way" : "ok \(i)", channel: 1))
        }
        let text = SpeakerAttributor.transcriptForPrompt(
            TranscriptResult(engineName: "t", utterances: utterances, durationSeconds: 10),
            userDisplayName: "Ali"
        )
        #expect(text.contains("I'm Jules, by the way"))
        #expect(text.count <= SpeakerAttributor.transcriptCharacterBudget)
    }

    @Test("RR1: the 0 Hz capture error has a readable message")
    func micFormatErrorMessage() {
        #expect(AudioCaptureError.micFormatUnavailable.errorDescription?.contains("0 Hz") == true)
    }
}
