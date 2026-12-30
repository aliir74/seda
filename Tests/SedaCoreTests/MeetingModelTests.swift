import Foundation
import Testing

@testable import SedaCore

@Suite("Meeting domain models")
struct MeetingModelTests {
    @Test("MeetingRecord JSON round-trip preserves Persian + English utterances and speakers")
    func roundTripMeetingRecord() throws {
        let now = Date(timeIntervalSince1970: 1_765_200_000)
        let event = CalendarEventContext(
            eventId: "evt_123",
            accountEmail: "ali@ovou.com",
            calendarId: "primary",
            calendarName: "OVOU",
            title: "1-1 with Reza",
            startDate: now,
            endDate: now.addingTimeInterval(2400),
            conferenceURL: "https://meet.google.com/abc-defg-hij",
            attendees: [
                Attendee(email: "ali@ovou.com", displayName: "Ali", isSelf: true, responseStatus: "accepted"),
                Attendee(email: "reza@ovou.com", displayName: "Reza", isSelf: false, responseStatus: "accepted"),
            ]
        )

        let utterances = [
            Utterance(
                speakerId: "ch0_local",
                startTime: 4.2,
                endTime: 11.5,
                text: "برای k8s-deployment باید اول تگ deploy رو بزنیم.",
                channel: 0
            ),
            Utterance(
                speakerId: "ch1_speaker_0",
                startTime: 12.0,
                endTime: 18.4,
                text: "آره موافقم، staging رو هم چک کنیم.",
                channel: 1
            ),
        ]

        let record = MeetingRecord(
            title: "1-1 with Reza",
            startedAt: now,
            endedAt: now.addingTimeInterval(2400),
            durationSeconds: 2400,
            status: .needsReview,
            calendarEvent: event,
            audioPath: "/tmp/2026-12-08-1-1-with-reza.m4a",
            markdownPath: "/tmp/2026-12-08-1-1-with-reza.md",
            transcript: TranscriptResult(
                engineName: "elevenlabs-scribe-v2",
                languageCode: "fas",
                utterances: utterances,
                durationSeconds: 2400
            ),
            speakerMappings: [
                SpeakerMapping(speakerId: "ch0_local", displayName: "Ali", confidence: 1.0, source: .deterministic),
                SpeakerMapping(
                    speakerId: "ch1_speaker_0", displayName: "Reza", confidence: 0.84, source: .llm,
                    reason: "Greeting context"),
            ],
            updatedAt: now
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(record)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(MeetingRecord.self, from: data)

        #expect(decoded == record)
        #expect(decoded.resolvedSpeakerName(for: "ch0_local") == "Ali")
        #expect(decoded.resolvedSpeakerName(for: "ch1_speaker_0") == "Reza")
        #expect(decoded.unconfirmedSpeakerCount == 1)
        #expect(event.remoteAttendees.count == 1)
        #expect(event.remoteAttendees.first?.bestName == "Reza")
    }
}
