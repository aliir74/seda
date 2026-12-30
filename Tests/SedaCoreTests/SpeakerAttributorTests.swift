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
