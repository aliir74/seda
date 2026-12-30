import Foundation
import SedaCore
import Testing

@testable import SedaUI

@Suite("Split picker labels")
struct SpeakerPartLabelTests {
    @MainActor
    @Test("Two parts starting in the same second get different labels")
    func labelsAreDistinct() {
        let record = MeetingRecord(
            title: "x",
            startedAt: Date(),
            transcript: TranscriptResult(
                engineName: "t",
                utterances: [
                    Utterance(speakerId: "ch1_speaker_0", startTime: 12.1, endTime: 13, text: "a", channel: 1),
                    Utterance(speakerId: "ch1_speaker_2", startTime: 12.8, endTime: 14, text: "b", channel: 1),
                ],
                durationSeconds: 14
            )
        )
        let first = ReviewWindowView.partLabel("ch1_speaker_0", meeting: record)
        let second = ReviewWindowView.partLabel("ch1_speaker_2", meeting: record)
        #expect(first == "Only the part from 00:12 (speaker_0)")
        #expect(first != second)
        #expect(ReviewWindowView.partLabel("missing", meeting: record) == "Only missing")
    }
}
