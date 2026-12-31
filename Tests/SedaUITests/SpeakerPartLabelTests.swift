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

    @MainActor @Test("Grouping affects speaker colors but preserves each timestamp's fractional seek position")
    func transcriptRowActions() {
        var meeting = sample()
        let first = Utterance(speakerId: "one", startTime: 12.1, endTime: 12.6, text: "A", channel: 1)
        let second = Utterance(speakerId: "two", startTime: 12.8, endTime: 14, text: "B", channel: 1)
        var seeks: [TimeInterval] = []
        func key(_ id: String) -> String {
            let mapping = meeting.speakerMappings.first { $0.speakerId == id }
            return TranscriptView.colorKey(for: mapping, in: meeting.speakerGroups) ?? id
        }
        #expect(key("two") == "one")
        #expect(key("ch0_local") == "ch0_local")
        #expect(key("unmapped") == "unmapped")
        let original = TranscriptView(meeting: meeting) { seeks.append($0) }
        let seekFirst = original.seekAction(for: first)
        let seekSecond = original.seekAction(for: second)
        #expect(seeks.isEmpty)
        seekSecond()
        seekFirst()
        meeting.renameSpeakerGroup(containing: "two", to: "Sam", onlyThisId: true)
        #expect(key("one") == "one")
        #expect(key("two") == "two")
        meeting.speakerMappings.append(
            SpeakerMapping(speakerId: "two", displayName: "Lee", confidence: 1, source: .manual))
        #expect(key("two") == "two")
        let split = TranscriptView(meeting: meeting) { seeks.append($0) }
        split.seekAction(for: second)()
        #expect(seeks == [12.8, 12.1, 12.8])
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
        state.reportSpeakerEdit(UUID())
        let unrelated = try #require(SedaSnapshotRenderer.renderBitmap(review, size: size))
        #expect(unrelated.tiffRepresentation == clean.tiffRepresentation)
        state.reportSpeakerEdit(meeting.id)
        let conflict = try #require(SedaSnapshotRenderer.renderBitmap(review, size: size))
        #expect(conflict.tiffRepresentation != clean.tiffRepresentation)
        // Keep the hint and title line count identical so only the scope picker adds height.
        var single = meeting
        single.speakerMappings.remove(at: 1)
        single.speakerMappings[0].reason = "Shared mic"
        func popoverHeight(_ record: MeetingRecord) -> CGFloat {
            let picker = review.speakerRenamePopover(mapping: record.speakerMappings[0], meeting: record)()
            let host = NSHostingView(rootView: picker)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let singleHeight = popoverHeight(single)
        #expect(singleHeight > 0)
        #expect(popoverHeight(meeting) > singleHeight)
        single.speakerMappings[0].reason = nil
        #expect(popoverHeight(single) < singleHeight)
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
        let delayed = Edit.saveAction(old, in: state, name: "Old attendee")
        old.name.wrappedValue = "Initial"
        #expect(active.name == "Initial")
        active = Edit(meeting: meeting, mapping: replacement)
        let current = Edit.editor(source, meeting: meeting, mapping: replacement)
        current.name.wrappedValue = "Current"
        #expect(!prior.wrappedValue)
        prior.wrappedValue = false
        old.name.wrappedValue = "Delayed"
        delayed()
        #expect(active.name == "Current")
        #expect(state.selectedMeeting == meeting)
        Edit.saveAction(current, in: state)()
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

extension SpeakerPartLabelTests {
    @MainActor @Test("Inspector actions follow moved notes and reject deleted or deselected meetings")
    func delayedInspectorActions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = isolatedMeetingState(in: root, store: MeetingStore(baseDirectory: root), demo: false)
        var meeting = sample()
        meeting.audioPath = "first.m4a"
        meeting.markdownPath = "first.md"
        meeting.summaryMarkdown = "Summary"
        let other = sample()
        state.meetings = [meeting, other]
        state.selectedMeetingId = other.id
        let actions = ReviewWindowView.Actions(state: state, id: meeting.id)
        let workspace = NoteWorkspaceSpy()
        var opened: [String] { workspace.selections.flatMap { $0.map(\.lastPathComponent) } }
        var started: [UUID] = []
        var visible = true
        var edit = ReviewWindowView.SpeakerRename()
        let open = actions.openNote(workspace: workspace)
        let start = actions.retranscribe { started.append($0) }
        let toggle = actions.toggleSummary(Binding(get: { visible }, set: { visible = $0 }))
        let rename = actions.rename("one", editor: Binding(get: { edit }, set: { edit = $0 }))
        func clickAll() {
            open()
            start()
            toggle()
            rename()
        }
        clickAll()
        #expect(opened.isEmpty && started.isEmpty && visible && edit.name.isEmpty)
        actions.select()
        #expect(state.selectedMeetingId == meeting.id)
        state.meetings[0].markdownPath = "exported.md"
        state.meetings[0].speakerMappings[0].displayName = "Updated"
        clickAll()
        #expect(opened == ["exported.md"])
        #expect(started == [meeting.id])
        #expect(!visible)
        #expect(edit.name == "Updated")
        edit.name = "Keep"
        state.meetings[0].markdownPath = nil
        state.meetings[0].audioPath = nil
        state.meetings[0].speakerMappings = []
        state.meetings[0].summaryMarkdown = ""
        clickAll()
        #expect(!visible && edit.name == "Keep")
        state.meetings = [other]
        #expect(state.selectedMeetingId == meeting.id)
        #expect(state.selectedMeeting == nil)
        clickAll()
        #expect(opened == ["exported.md"])
        #expect(started == [meeting.id])
        #expect(!visible && edit.name == "Keep")
        state.selectedMeetingId = other.id
        actions.select()
        clickAll()
        #expect(state.selectedMeetingId == other.id)
        #expect(opened == ["exported.md"])
        #expect(started == [meeting.id])
        #expect(!visible && edit.name == "Keep")
        let demo = isolatedMeetingState(in: root, store: MeetingStore(baseDirectory: root), demo: true)
        demo.meetings = [meeting]
        demo.selectedMeetingId = meeting.id
        ReviewWindowView.Actions(state: demo, id: meeting.id).retranscribe { _ in Issue.record("Started in demo") }()
    }
}

extension SpeakerPartLabelTests {
    @MainActor @Test
    func refreshedGroup() {
        let state = AppState(isDemoMode: true)
        let original = sample()
        state.selectedMeetingId = original.id
        var expanded = original
        expanded.speakerMappings.append(
            SpeakerMapping(speakerId: "three", displayName: "lee", confidence: 1, source: .manual))
        var split = original
        split.speakerMappings[1].displayName = "Sam"
        var renamed = original
        renamed.renameSpeakerGroup(containing: "one", to: "Alex")
        var removed = original
        removed.speakerMappings.removeFirst()
        for record in [expanded, split, renamed, removed] {
            for part in [nil, "two"] {
                state.meetings = [record]
                var edit = ReviewWindowView.SpeakerRename(meeting: original, mapping: original.speakerMappings[0])
                edit.partId = part
                edit.save(in: state, name: "Stale")
                #expect(state.selectedMeeting == record)
                #expect(
                    state.speakerEditMessages[record.id] == "Speakers changed. Review the updated list and try again.")
                #expect(edit.name.isEmpty)
            }
        }
        state.meetings = [original]
        state.meetings[0].speakerMappings.reverse()
        var edit = ReviewWindowView.SpeakerRename(meeting: original, mapping: original.speakerMappings[0])
        edit.save(in: state, name: "Alex")
        #expect(state.speakerEditMessages.isEmpty)
        #expect(state.meetings[0].speakerMappings.map(\.displayName) == ["Lee", "Alex", "Alex"])
    }

    @MainActor @Test(arguments: [true, false])
    func persistedGroupChangedBeforeWrite(retranscribed: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(baseDirectory: root)
        let state = isolatedMeetingState(in: root, store: store, demo: false)
        func transcript() -> TranscriptResult {
            TranscriptResult(
                engineName: "test",
                utterances: [
                    Utterance(speakerId: "two", startTime: 0, endTime: 1, text: "Hello", channel: 1)
                ], durationSeconds: 1)
        }
        var original = sample()
        original.transcript = transcript()
        state.meetings = [original]
        state.selectedMeetingId = original.id
        var record = original
        if retranscribed { record.transcript = transcript() } else { record.speakerMappings[1].displayName = "Sam" }
        try await store.save(record)
        var edit = ReviewWindowView.SpeakerRename(meeting: original, mapping: original.speakerMappings[0])
        edit.partId = "two"
        edit.save(in: state, name: "Stale")
        for _ in 0..<200 {
            if state.statusBannerMessage != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.statusBannerMessage == "Speakers changed. Review the updated list and try again.")
        #expect(state.speakerEditMessages[record.id] == state.statusBannerMessage)
        let refreshed = try #require(state.selectedMeeting)
        #expect(refreshed.speakerMappings == record.speakerMappings)
        #expect(refreshed.transcript?.utterances == record.transcript?.utterances)
        #expect(try await store.load(id: record.id)?.speakerMappings == record.speakerMappings)
        edit = ReviewWindowView.SpeakerRename(meeting: refreshed, mapping: refreshed.speakerMappings[1])
        edit.partId = "two"
        edit.save(in: state, name: "Alex")
        for _ in 0..<200 {
            if state.selectedMeeting?.speakerMappings[1].displayName == "Alex" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.selectedMeeting?.speakerMappings.map(\.displayName) == ["Lee", "Alex", "Lee"])
        #expect(try await store.load(id: record.id)?.speakerMappings[1].displayName == "Alex")
        #expect(state.statusBannerMessage == nil)
    }
}

extension SpeakerPartLabelTests {
    @MainActor @Test
    func failedExportCanRetryWithSavedName() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(baseDirectory: root)
        let state = isolatedMeetingState(in: root, store: store, demo: false)
        var record = sample()
        record.transcript = TranscriptResult(
            engineName: "test",
            utterances: [
                Utterance(speakerId: "one", startTime: 0, endTime: 1, text: "Hello", channel: 1)
            ], durationSeconds: 1)
        let note = root.appendingPathComponent("demo.md")
        record.markdownPath = note.path
        try await store.save(record)
        try FileManager.default.createDirectory(at: note, withIntermediateDirectories: false)
        state.meetings = [record]
        state.selectedMeetingId = record.id
        func save() {
            let current = state.meetings[0]
            var edit = ReviewWindowView.SpeakerRename(meeting: current, mapping: current.speakerMappings[0])
            edit.save(in: state, name: "Alex")
        }
        save()
        for _ in 0..<200 {
            if state.statusBannerMessage != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(
            state.statusBannerMessage == "Name saved, but the note could not be updated. Save the name again to retry.")
        #expect(state.speakerEditMessages[record.id] == state.statusBannerMessage)
        #expect(try await store.load(id: record.id)?.speakerMappings.first?.displayName == "Alex")
        #expect(state.selectedMeeting?.speakerMappings.first?.displayName == "Alex")
        try FileManager.default.removeItem(at: note)
        save()
        for _ in 0..<200 {
            if state.statusBannerMessage == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.statusBannerMessage == nil)
        #expect(state.speakerEditMessages.isEmpty)
        #expect(try String(contentsOf: note, encoding: .utf8).contains("Alex"))
    }
}

extension SpeakerPartLabelTests {
    @MainActor @Test("Calendar search keeps the recording and exported note available when the summary collapses")
    func reviewCalendarSearch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let state = isolatedMeetingState(in: root, store: MeetingStore(baseDirectory: root), demo: false)
        var record = sample()
        record.calendarEvent = AppState.demoLiveEvent(endingIn: 300)
        record.audioPath = root.appendingPathComponent("fixture.m4a").path
        record.markdownPath = root.appendingPathComponent("fixture.md").path
        record.summaryMarkdown = "**Decisions** and action items"
        state.meetings = [record]
        state.selectedMeetingId = record.id
        func image(_ query: String, expanded: Bool) throws -> Data {
            let view = ReviewWindowView(appState: state, initialSearchText: query, showSummary: expanded)
            let bitmap = try #require(SedaSnapshotRenderer.renderBitmap(view, size: CGSize(width: 960, height: 620)))
            return try #require(bitmap.tiffRepresentation)
        }
        let collapsed = try image("work", expanded: false)
        #expect(try image("work", expanded: true) != collapsed)
        #expect(ReviewWindowView.filter([record], searchText: "work") == [record])
        record.calendarEvent = nil
        #expect(ReviewWindowView.filter([record], searchText: "work").isEmpty)
        #expect(state.selectedMeetingId == record.id)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor @Test("Summary parsing preserves the original text if Markdown decoding fails")
    func summaryFallback() {
        let text = "**Decisions**\nNext steps"
        let parsed = ReviewWindowView.attributedSummary(text)
        #expect(String(parsed.characters) == "Decisions\nNext steps")
        let fallback = ReviewWindowView.attributedSummary(text) { _, _, _ in throw CocoaError(.fileReadCorruptFile) }
        #expect(String(fallback.characters) == text)
    }
}
