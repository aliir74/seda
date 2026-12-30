import Foundation
import SedaCore
import SwiftUI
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

extension SpeakerPartLabelTests {
    private func sample() -> MeetingRecord {
        MeetingRecord(
            title: "Demo", startedAt: Date(), status: .needsReview,
            speakerMappings: [
                SpeakerMapping(speakerId: "one", displayName: "Lee", confidence: 1, source: .manual),
                SpeakerMapping(
                    speakerId: "two", displayName: "Lee", confidence: 0.5, source: .llm, reason: "Shared mic"),
                SpeakerMapping(speakerId: "ch0_local", displayName: "Lee", confidence: 1, source: .deterministic),
            ], notices: ["Quiet microphone", "Speaker names need review"])
    }

    @MainActor @Test
    func renameGroupThenSplitOnePart() throws {
        let state = AppState(isDemoMode: true)
        let meeting = sample()
        state.meetings = [meeting]
        state.selectedMeetingId = meeting.id
        let mapping = meeting.speakerMappings[0]
        var edit = ReviewWindowView.SpeakerRename(meeting: meeting, mapping: mapping)
        #expect(edit.matches(meeting: meeting, mapping: mapping))
        #expect(edit.name == "Lee")
        edit.name = "  Alex  "
        edit.save(in: state)
        let updated = try #require(state.selectedMeeting)
        #expect(updated.speakerMappings.map(\.displayName) == ["Alex", "Alex", "Lee"])
        #expect(!edit.matches(meeting: meeting, mapping: mapping))
        edit = ReviewWindowView.SpeakerRename(meeting: updated, mapping: updated.speakerMappings[0])
        edit.partId = "two"
        edit.save(in: state, name: "Sam")
        #expect(state.selectedMeeting?.speakerMappings.map(\.displayName) == ["Alex", "Sam", "Lee"])
        #expect(edit.partId == nil)
    }

    @MainActor @Test
    func staleEditsCannotCrossMeetingsOrSpeakerGroups() {
        let state = AppState(isDemoMode: true)
        let first = sample()
        let second = sample()
        state.meetings = [first, second]
        state.selectedMeetingId = second.id
        let mapping = first.speakerMappings[0]
        var edit = ReviewWindowView.SpeakerRename(meeting: first, mapping: mapping)
        #expect(!edit.matches(meeting: second, mapping: mapping))
        edit.save(in: state, name: "Wrong meeting")
        state.selectedMeetingId = first.id
        edit = ReviewWindowView.SpeakerRename(meeting: first, mapping: mapping)
        edit.partId = "ch0_local"
        edit.save(in: state, name: "Wrong group")
        #expect(state.meetings == [first, second])
    }

    @MainActor @Test
    func renderNoticesAndGroupedSpeakerPicker() throws {
        let state = AppState(isDemoMode: true)
        let meeting = sample()
        state.meetings = [meeting]
        state.selectedMeetingId = meeting.id
        let review = ReviewWindowView(appState: state)
        let size = CGSize(width: 960, height: 620)
        let warnings = try #require(SedaSnapshotRenderer.renderBitmap(review, size: size))
        state.meetings[0].notices = []
        let clean = try #require(SedaSnapshotRenderer.renderBitmap(review, size: size))
        #expect(warnings.tiffRepresentation != clean.tiffRepresentation)
        // Keep the hint and title line count identical so only the scope picker adds height.
        var single = meeting
        single.speakerMappings.remove(at: 1)
        single.speakerMappings[0].reason = "Shared mic"
        func popoverHeight(_ record: MeetingRecord) -> CGFloat {
            let picker = review.speakerRenamePopover(mapping: record.speakerMappings[0], meeting: record)
            let host = NSHostingView(rootView: picker)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let singleHeight = popoverHeight(single)
        #expect(singleHeight > 0)
        #expect(popoverHeight(meeting) > singleHeight)
    }
}

extension SpeakerPartLabelTests {
    @MainActor @Test("Delayed popover edits cannot rename a different or reopened speaker", arguments: [true, false])
    func stalePopover(reopen: Bool) throws {
        typealias Edit = ReviewWindowView.SpeakerRename
        let state = AppState(isDemoMode: true)
        let meeting = sample()
        state.meetings = [meeting]
        state.selectedMeetingId = meeting.id
        let original = meeting.speakerMappings[0]
        let replacement = meeting.speakerMappings[reopen ? 0 : 2]
        var active = Edit(meeting: meeting, mapping: original)
        let source = Binding(get: { active }, set: { active = $0 })
        let prior = Edit.presentation(source, meeting: meeting, mapping: original)
        #expect(prior.wrappedValue)
        let old = Edit.editor(source, meeting: meeting, mapping: original)
        old.name.wrappedValue = "Initial"
        #expect(active.name == "Initial")
        active = Edit(meeting: meeting, mapping: replacement)
        let current = Edit.editor(source, meeting: meeting, mapping: replacement)
        current.name.wrappedValue = "Current"
        #expect(!prior.wrappedValue)
        prior.wrappedValue = false
        old.name.wrappedValue = "Delayed"
        old.wrappedValue.save(in: state, name: "Old attendee")
        #expect(active.name == "Current")
        #expect(state.selectedMeeting == meeting)
        current.wrappedValue.save(in: state)
        let updated = try #require(state.selectedMeeting)
        #expect(
            updated.speakerMappings.map(\.displayName)
                == (reopen ? ["Current", "Current", "Lee"] : ["Lee", "Lee", "Current"]))
        #expect(!active.matches(meeting: meeting, mapping: replacement))
        active = Edit(meeting: updated, mapping: replacement)
        let presented = Edit.presentation(source, meeting: updated, mapping: replacement)
        presented.wrappedValue = true
        #expect(presented.wrappedValue)
        presented.wrappedValue = false
        #expect(!presented.wrappedValue)
        #expect(!active.matches(meeting: updated, mapping: replacement))
    }
}
