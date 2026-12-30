import Foundation
import Testing

@testable import SedaCore

private final class StubLLMProvider: LLMProvider, @unchecked Sendable {
    private let lock = NSLock()
    var callCount = 0
    let response: String

    init(response: String) {
        self.response = response
    }

    func complete(systemPrompt: String, userPrompt: String) async throws -> String {
        lock.withLock { callCount += 1 }
        return response
    }
}

@Suite("SpeakerAttributor deterministic and LLM paths")
struct SpeakerAttributorTests {
    @Test("1-1 meeting maps Ch0 to user and Ch1 to remote attendee deterministically with 0 LLM calls")
    func deterministicOneOnOne() async {
        let now = Date()
        let event = CalendarEventContext(
            eventId: "e1",
            accountEmail: "ali@ovou.com",
            calendarId: "primary",
            calendarName: "OVOU",
            title: "1-1 with Reza",
            startDate: now,
            endDate: now.addingTimeInterval(1800),
            attendees: [
                Attendee(email: "ali@ovou.com", displayName: "Ali", isSelf: true),
                Attendee(email: "reza@ovou.com", displayName: "Reza", isSelf: false),
            ]
        )
        let transcript = TranscriptResult(
            engineName: "elevenlabs-scribe-v2",
            utterances: [
                Utterance(speakerId: "ch0_local", startTime: 0, endTime: 3, text: "سلام رضا", channel: 0),
                Utterance(speakerId: "ch1_speaker_0", startTime: 4, endTime: 7, text: "سلام علی", channel: 1),
            ],
            durationSeconds: 10
        )

        let llm = StubLLMProvider(response: "{}")
        let mappings = await SpeakerAttributor().attribute(
            transcript: transcript,
            calendarEvent: event,
            userDisplayName: "Ali",
            llm: llm
        )

        #expect(llm.callCount == 0)
        #expect(mappings.count == 2)
        #expect(mappings[0].displayName == "Ali")
        #expect(mappings[0].source == .deterministic)
        #expect(mappings[1].displayName == "Reza")
        #expect(mappings[1].source == .deterministic)
        #expect(mappings[1].confidence == 1.0)
    }

    @Test("3+ speaker group call parses LLM JSON guesses and flags low-confidence speaker for review")
    func groupCallLLMInference() async {
        let now = Date()
        let event = CalendarEventContext(
            eventId: "e2",
            accountEmail: "ali@ovou.com",
            calendarId: "primary",
            calendarName: "OVOU",
            title: "Sprint Review",
            startDate: now,
            endDate: now.addingTimeInterval(3600),
            attendees: [
                Attendee(email: "ali@ovou.com", displayName: "Ali", isSelf: true),
                Attendee(email: "zahra@ovou.com", displayName: "Zahra", isSelf: false),
                Attendee(email: "payam@ovou.com", displayName: "Payam", isSelf: false),
            ]
        )
        let transcript = TranscriptResult(
            engineName: "elevenlabs-scribe-v2",
            utterances: [
                Utterance(speakerId: "ch0_local", startTime: 0, endTime: 3, text: "شروع کنیم", channel: 0),
                Utterance(
                    speakerId: "ch1_speaker_0", startTime: 4, endTime: 8, text: "من staging رو چک کردم", channel: 1),
                Utterance(speakerId: "ch1_speaker_1", startTime: 9, endTime: 13, text: "موافقم", channel: 1),
            ],
            durationSeconds: 15
        )

        let llmJSON = """
            ```json
            {
              "ch1_speaker_0": {"name": "Zahra", "confidence": 0.95, "reason": "Owns staging check"},
              "ch1_speaker_1": {"name": "Payam", "confidence": 0.78, "reason": "Remaining attendee"}
            }
            ```
            """
        let llm = StubLLMProvider(response: llmJSON)
        let mappings = await SpeakerAttributor().attribute(
            transcript: transcript,
            calendarEvent: event,
            userDisplayName: "Ali",
            llm: llm
        )

        #expect(llm.callCount == 1)
        #expect(mappings.first(where: { $0.speakerId == "ch1_speaker_0" })?.displayName == "Zahra")
        #expect(mappings.first(where: { $0.speakerId == "ch1_speaker_0" })?.needsConfirmation == false)
        #expect(mappings.first(where: { $0.speakerId == "ch1_speaker_1" })?.displayName == "Payam")
        #expect(mappings.first(where: { $0.speakerId == "ch1_speaker_1" })?.needsConfirmation == true)
    }

    @Test("Malformed LLM response falls back gracefully to Speaker 1 / Speaker 2")
    func malformedLLMFallback() async {
        let now = Date()
        let event = CalendarEventContext(
            eventId: "e3",
            accountEmail: "ali@ovou.com",
            calendarId: "primary",
            calendarName: "OVOU",
            title: "Sync",
            startDate: now,
            endDate: now.addingTimeInterval(1800),
            attendees: [
                Attendee(email: "a@ovou.com", displayName: "A", isSelf: false),
                Attendee(email: "b@ovou.com", displayName: "B", isSelf: false),
            ]
        )
        let transcript = TranscriptResult(
            engineName: "elevenlabs-scribe-v2",
            utterances: [
                Utterance(speakerId: "ch1_speaker_0", startTime: 1, endTime: 2, text: "hi", channel: 1),
                Utterance(speakerId: "ch1_speaker_1", startTime: 3, endTime: 4, text: "hello", channel: 1),
            ],
            durationSeconds: 5
        )

        let llm = StubLLMProvider(response: "not json at all")
        let mappings = await SpeakerAttributor().attribute(
            transcript: transcript,
            calendarEvent: event,
            userDisplayName: "Ali",
            llm: llm
        )

        #expect(mappings.map(\.displayName) == ["Speaker 1", "Speaker 2"])
        #expect(mappings.allSatisfy { $0.needsConfirmation })
    }
}

extension SpeakerAttributorTests {
    @Test("Blank attendee names fall back to email and an unnamed guest stays unconfirmed")
    func attendeeFallbacks() async throws {
        let attendee = Attendee(email: "Sam@example.test", displayName: " \n")
        #expect(attendee.bestName == "Sam")
        #expect(Attendee(email: "").bestName == "")
        let event = CalendarEventContext(
            eventId: "1", accountEmail: "me@example.test", calendarId: "a", calendarName: "Calendar", title: "Call",
            startDate: .distantPast, endDate: .distantFuture, attendees: [attendee, Attendee(email: "")])
        let transcript = TranscriptResult(
            engineName: "test",
            utterances: ["first", "second", "guest"].map {
                Utterance(speakerId: $0, startTime: 0, endTime: 1, text: "Hello", channel: 1)
            }, durationSeconds: 1)
        let llm = StubLLMProvider(
            response:
                #"{"first":{"name":"SAM","confidence":1},"second":{"name":"sam@example.test","confidence":0.4},"guest":{"name":"Jo","confidence":1}}"#
        )
        let result = await SpeakerAttributor().attributeWithDiagnostics(
            transcript: transcript, calendarEvent: event, userDisplayName: "Host", llm: llm)
        #expect(result.warning == nil)
        #expect(result.mappings.map(\.id) == ["first", "second", "guest"])
        #expect(result.mappings.map(\.displayName) == ["Sam", "Sam", "Jo"])
        let group = SpeakerGroup(mappings: Array(result.mappings.prefix(2)))
        #expect(group.confidence == 0.4)
        #expect(group.needsConfirmation)
        let guest = try #require(result.mappings.last)
        #expect(guest.needsConfirmation)
        #expect(guest.reason?.contains("Not on the invite list") == true)
    }

    @Test("Crowded meetings keep one clipped excerpt per speaker in first appearance order")
    func crowdedMeeting() {
        let utterances = (0..<120).flatMap { i in
            ["first", "second"].map { word in
                Utterance(
                    speakerId: "id\(i)", startTime: 0, endTime: 1, text: word + String(repeating: "文", count: 350),
                    channel: 1)
            }
        }
        let prompt = SpeakerAttributor.transcriptForPrompt(
            TranscriptResult(engineName: "test", utterances: utterances, durationSeconds: 1), userDisplayName: "Host")
        #expect(prompt.count <= SpeakerAttributor.transcriptCharacterBudget)
        let excerpts =
            prompt.components(separatedBy: "Additional excerpts per speaker:\n").last?.split(separator: "\n") ?? []
        #expect(excerpts.count == 120)
        for (index, excerpt) in excerpts.enumerated() {
            #expect(excerpt.hasPrefix("[00:00] id\(index): first"))
            #expect(excerpt.hasSuffix("…"))
        }
    }
}

extension SpeakerAttributorTests {
    @Test("A malformed transcript with a different ID for every word cannot exceed the prompt budget")
    func excessiveSpeakerIDs() {
        let words = (0..<30_000).map { index in
            Utterance(speakerId: "id\(index)", startTime: 0, endTime: 1, text: "word", channel: 1)
        }
        let prompt = SpeakerAttributor.transcriptForPrompt(
            TranscriptResult(engineName: "test", utterances: words, durationSeconds: 1), userDisplayName: "Host")
        #expect(prompt.contains("[... transcript truncated ...]"))
        #expect(prompt.count <= SpeakerAttributor.transcriptCharacterBudget)
    }
}
