import Foundation
import SedaCore
import SwiftUI
import Testing

@testable import SedaUI

// Prompt tests exercise the reminder, not the floating recording indicator.
@MainActor private func promptDemoState() -> AppState {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return isolatedMeetingState(
        in: root, store: MeetingStore(baseDirectory: root.appendingPathComponent("store")), demo: true)
}

@Suite("Meeting-starting prompt: banner actions and popover answers")
struct MeetingStartPromptTests {
    static let event = CalendarEventContext(
        eventId: "e1", accountEmail: "demo@example.com", calendarId: "primary", calendarName: "Work",
        title: "Design Review", startDate: Date().addingTimeInterval(120), endDate: Date().addingTimeInterval(1920)
    )

    @Test("Banner actions map to answers only for the two prompt categories")
    func answerParsing() {
        let start = SedaNotifications.startRecordingAction
        let skip = SedaNotifications.skipRecordingAction
        let meeting = SedaNotifications.meetingStartCategory
        let adHoc = SedaNotifications.adHocCallCategory
        #expect(
            RecordingPromptAnswer(actionIdentifier: start, categoryIdentifier: meeting, eventId: "e1")
                == .startScheduled(eventId: "e1"))
        #expect(
            RecordingPromptAnswer(actionIdentifier: skip, categoryIdentifier: meeting, eventId: "e1")
                == .skipScheduled(eventId: "e1"))
        #expect(RecordingPromptAnswer(actionIdentifier: start, categoryIdentifier: adHoc, eventId: nil) == .startAdHoc)
        #expect(RecordingPromptAnswer(actionIdentifier: skip, categoryIdentifier: adHoc, eventId: nil) == .skipAdHoc)
        #expect(RecordingPromptAnswer(actionIdentifier: start, categoryIdentifier: meeting, eventId: nil) == nil)
        #expect(
            RecordingPromptAnswer(
                actionIdentifier: start, categoryIdentifier: SedaNotifications.meetingOverCategory, eventId: "e1")
                == nil)
        #expect(
            RecordingPromptAnswer(
                actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier", categoryIdentifier: meeting,
                eventId: "e1") == nil)
    }

    @MainActor
    @Test("handleResponse routes prompt answers, and AppState wires itself as the receiver")
    func responseRouting() {
        var received: [RecordingPromptAnswer] = []
        SedaNotifications.onRecordingPromptAnswered = { received.append($0) }
        SedaNotifications.handleResponse(
            actionIdentifier: SedaNotifications.startRecordingAction,
            categoryIdentifier: SedaNotifications.meetingStartCategory, recordingId: nil, eventId: "e1")
        SedaNotifications.handleResponse(
            actionIdentifier: SedaNotifications.stopRecordingAction,
            categoryIdentifier: SedaNotifications.meetingStartCategory, recordingId: nil, eventId: "e1")
        #expect(received == [.startScheduled(eventId: "e1")])

        let state = promptDemoState()
        SedaNotifications.handleResponse(
            actionIdentifier: SedaNotifications.skipRecordingAction,
            categoryIdentifier: SedaNotifications.meetingStartCategory, recordingId: nil, eventId: "e1")
        #expect(received.count == 1)  // AppState replaced the receiver
        #expect(!state.isRecording)
        SedaNotifications.onRecordingPromptAnswered = nil

    }

    @MainActor
    @Test("Start recording on a stale banner does nothing; on the current one it records that meeting")
    func acceptScheduled() async {
        let state = promptDemoState()
        await state.handleDetectorAction(.promptAdHocCall(bundleId: "com.google.Chrome"))
        await state.handleDetectorAction(.promptScheduledRecording(Self.event))
        #expect(state.scheduledPromptEvent == Self.event)
        #expect(state.meetingReminder.panel?.hidesOnDeactivate == false)
        #expect(state.adHocPromptBundleId == nil)

        state.handlePromptAnswer(.startScheduled(eventId: "old"))
        #expect(!state.isRecording)
        #expect(state.scheduledPromptEvent == Self.event)

        state.handlePromptAnswer(.startScheduled(eventId: "e1"))
        #expect(state.isRecording)
        #expect(state.activeMeetingRecord?.calendarEvent == Self.event)
        #expect(state.scheduledPromptEvent == nil)
        #expect(state.meetingReminder.panel == nil)
        // A second click on the same banner does not start a second recording.
        let first = state.activeMeetingRecord?.id
        state.handlePromptAnswer(.startScheduled(eventId: "e1"))
        #expect(state.activeMeetingRecord?.id == first)
        state.stopRecording()
    }

    @MainActor
    @Test("Don't record, a cleared prompt, and ad-hoc answers take the prompt down without recording")
    func declineAndClear() async {
        let state = promptDemoState()
        await state.handleDetectorAction(.promptScheduledRecording(Self.event))
        state.handlePromptAnswer(.skipScheduled(eventId: "other"))
        #expect(state.scheduledPromptEvent == Self.event)
        state.declineScheduledPrompt()
        #expect(state.scheduledPromptEvent == nil)
        #expect(state.meetingReminder.panel == nil)
        state.declineScheduledPrompt()  // nothing pending: no-op
        #expect(!state.isRecording)

        await state.handleDetectorAction(.promptScheduledRecording(Self.event))
        await state.handleDetectorAction(.clearPrompt)
        #expect(state.scheduledPromptEvent == nil)
        #expect(state.meetingReminder.panel == nil)
        state.acceptScheduledPrompt()  // nothing pending: no-op
        #expect(!state.isRecording)

        // Ad-hoc answers only act while an ad-hoc prompt is up.
        state.handlePromptAnswer(.skipAdHoc)
        state.handlePromptAnswer(.startAdHoc)
        #expect(!state.isRecording)
        await state.handleDetectorAction(.promptAdHocCall(bundleId: "com.google.Chrome"))
        #expect(state.adHocPromptBundleId == "com.google.Chrome")
        state.handlePromptAnswer(.skipAdHoc)
        #expect(state.adHocPromptBundleId == nil)

        await state.showDemoMeetingPrompt()
        #expect(state.scheduledPromptEvent?.title == "Design Review")
        await state.handleDetectorAction(.expireScheduledPrompt)
        #expect(state.meetingReminder.panel != nil)
        #expect(state.scheduledPromptEvent == nil)
        state.acceptScheduledPrompt()
        #expect(!state.isRecording)
        let expired = state.meetingReminder.panel
        await state.handleDetectorAction(.promptAdHocCall(bundleId: "com.google.Chrome"))
        await state.handleDetectorAction(.clearPrompt)
        #expect(state.meetingReminder.panel === expired)
    }
}

extension MeetingStartPromptTests {
    @MainActor
    @Test("Only the current reminder can start, decline, or close a scheduled meeting")
    func reminderActions() async throws {
        try #require(!SedaNotifications.isRunningInsideAppBundle)
        let state = promptDemoState()
        defer {
            state.meetingReminder.dismiss()
            if state.isRecording { state.stopRecording() }
        }
        func reminder() throws -> MeetingReminderView {
            let panel = try #require(state.meetingReminder.panel)
            let host = try #require(panel.contentView as? NSHostingView<MeetingReminderView>)
            #expect(host.acceptsFirstMouse(for: nil))
            #expect(!panel.isVisible)
            return host.rootView
        }
        await state.handleDetectorAction(.promptScheduledRecording(Self.event))
        let original = try reminder()
        #expect(original.title == Self.event.title)
        await state.handleDetectorAction(.expireScheduledPrompt)
        let expired = try reminder()
        #expect(expired.expired)
        expired.dismiss()
        #expect(state.meetingReminder.panel == nil)

        await state.handleDetectorAction(.promptScheduledRecording(Self.event))
        let current = try reminder()
        let panel = try #require(state.meetingReminder.panel)
        expired.dismiss()
        #expect(state.meetingReminder.panel === panel)
        original.record()
        original.dismiss()
        #expect(!state.isRecording)
        #expect(state.scheduledPromptEvent == Self.event)
        current.dismiss()
        #expect(state.scheduledPromptEvent == nil)
        #expect(state.meetingReminder.panel == nil)
        try #require(!state.isRecording)

        await state.handleDetectorAction(.promptScheduledRecording(Self.event))
        try reminder().record()
        #expect(state.isRecording)
        #expect(state.activeMeetingRecord?.calendarEvent == Self.event)
        #expect(state.meetingReminder.panel == nil)
    }
}

extension MeetingStartPromptTests {
    @MainActor
    @Test("An old ad-hoc banner cannot start or dismiss a newer call in the same app")
    func staleCallBanner() throws {
        let previousID = SedaNotifications.currentAdHocPromptID
        let previousAnswer = SedaNotifications.onRecordingPromptAnswered
        defer {
            SedaNotifications.currentAdHocPromptID = previousID
            SedaNotifications.onRecordingPromptAnswered = previousAnswer
        }
        let state = promptDemoState()
        let bundle = "test.fixture"
        func respond(_ action: String, _ id: String?) {
            SedaNotifications.handleResponse(
                actionIdentifier: action, categoryIdentifier: SedaNotifications.adHocCallCategory,
                recordingId: nil, eventId: id)
        }
        state.adHocPromptBundleId = bundle
        let old = try #require(state.adHocPromptID)
        state.adHocPromptBundleId = nil
        #expect(state.adHocPromptID == nil)
        state.adHocPromptBundleId = bundle
        let current = try #require(state.adHocPromptID)
        #expect(old != current)
        for action in [SedaNotifications.skipRecordingAction, SedaNotifications.startRecordingAction] {
            respond(action, old)
            respond(action, nil)
            #expect(state.adHocPromptID == current)
            #expect(!state.isRecording)
        }
        respond(SedaNotifications.skipRecordingAction, current)
        #expect(state.adHocPromptBundleId == nil)
        state.adHocPromptBundleId = bundle
        let next = try #require(state.adHocPromptID)
        respond(SedaNotifications.startRecordingAction, next)
        #expect(state.isRecording)
        #expect(state.adHocPromptID == nil)
        state.stopRecording()
        respond(SedaNotifications.startRecordingAction, next)
        #expect(!state.isRecording)
    }
}

extension MeetingStartPromptTests {
    // Older SDKs do not mark UNNotificationRequest as Sendable. Only return the fields we assert.
    private static func bannerFields(
        _ build: SedaNotifications.RequestBuilder, authorized: Bool
    ) async -> (category: String, eventID: String?, body: String)? {
        guard let content = await build(authorized)?.content else { return nil }
        return (content.categoryIdentifier, content.userInfo[SedaNotifications.eventIdKey] as? String, content.body)
    }

    @MainActor
    @Test("A delayed authorization only builds the banner for the current call")
    func delayedCallBanner() async throws {
        let state = promptDemoState()
        let first = state.beginAdHocPrompt(bundleId: "test.fixture")
        let firstID = try #require(state.adHocPromptID)
        let second = state.beginAdHocPrompt(bundleId: "test.fixture")
        let secondID = try #require(state.adHocPromptID)
        #expect(secondID != firstID)
        #expect(await Self.bannerFields(first, authorized: true) == nil)
        #expect(await Self.bannerFields(second, authorized: false) == nil)
        let result = await Self.bannerFields(second, authorized: true)
        let fields = try #require(result)
        #expect(fields.category == SedaNotifications.adHocCallCategory)
        #expect(fields.eventID == secondID)
        #expect(fields.body.contains("test.fixture"))
        await state.handleDetectorAction(.clearPrompt)
        #expect(await Self.bannerFields(second, authorized: true) == nil)
    }
}

extension MeetingStartPromptTests {
    @MainActor @Test(arguments: [true, false])
    func popoverOnlyAnswersDisplayedMeeting(accept: Bool) throws {
        let state = promptDemoState()
        defer { if state.isRecording { state.stopRecording() } }
        let view = MenuBarPopoverView(appState: state)
        state.scheduledPromptEvent = Self.event
        let old = try #require(view.recordingPrompt)
        #expect(old.detail == Self.event.title)
        let next = AppState.demoLiveEvent(endingIn: 60)
        state.scheduledPromptEvent = next
        old.accept()
        old.skip()
        #expect(state.scheduledPromptEvent == next)
        #expect(!state.isRecording)
        let current = try #require(view.recordingPrompt)
        if accept { current.accept() } else { current.skip() }
        #expect(state.scheduledPromptEvent == nil)
        #expect(state.isRecording == accept)
        if accept { #expect(state.activeMeetingRecord?.calendarEvent == next) }
    }

    @MainActor @Test(arguments: [true, false])
    func popoverDistinguishesCallsInSameApp(accept: Bool) throws {
        let state = promptDemoState()
        defer { if state.isRecording { state.stopRecording() } }
        let view = MenuBarPopoverView(appState: state)
        let bundle = "com.example.calls"
        state.adHocPromptBundleId = bundle
        let old = try #require(view.recordingPrompt)
        #expect(old.detail == bundle)
        state.adHocPromptBundleId = bundle
        let id = try #require(state.adHocPromptID)
        old.accept()
        old.skip()
        #expect(!state.isRecording)
        #expect(state.adHocPromptID == id)
        let current = try #require(view.recordingPrompt)
        if accept { current.accept() } else { current.skip() }
        #expect(state.adHocPromptID == nil)
        #expect(state.isRecording == accept)
        #expect(view.recordingPrompt == nil)
    }
}

extension MeetingStartPromptTests {
    @MainActor @Test("A stale Record click cannot switch meetings or clear a new prompt")
    func delayedRecord() throws {
        let state = promptDemoState()
        defer { if state.isRecording { state.stopRecording() } }
        let menu = MenuBarPopoverView(appState: state)
        state.upcomingEvents = []
        let ready = menu.recordAction(for: nil)
        state.upcomingEvents = [Self.event]
        ready()
        #expect(!state.isRecording)
        let old = menu.recordAction(for: Self.event)
        let next = AppState.demoLiveEvent(endingIn: 600)
        state.upcomingEvents = [next]
        old()
        #expect(!state.isRecording)
        let current = menu.recordAction(for: next)
        state.scheduledPromptEvent = next
        current()
        #expect(!state.isRecording)
        #expect(state.scheduledPromptEvent == next)
        state.scheduledPromptEvent = nil
        state.adHocPromptBundleId = "com.example.call"
        let prompt = try #require(state.adHocPromptID)
        current()
        #expect(!state.isRecording)
        #expect(state.adHocPromptID == prompt)
        state.adHocPromptBundleId = nil
        menu.recordAction(for: next)()
        #expect(state.isRecording)
        #expect(state.activeMeetingRecord?.calendarEvent == next)
    }

    @MainActor @Test("An idle Record click without a calendar event starts an ad-hoc meeting")
    func idleRecord() {
        let state = promptDemoState()
        defer { if state.isRecording { state.stopRecording() } }
        state.upcomingEvents = []
        MenuBarPopoverView(appState: state).recordAction(for: nil)()
        #expect(state.isRecording)
        #expect(state.activeMeetingRecord?.calendarEvent == nil)
    }

    @MainActor @Test("Inspector selects before activation and ignores retired rows")
    func popoverWindows() throws {
        let state = promptDemoState()
        let first = try #require(state.meetings.first).id
        let second = try #require(state.meetings.dropFirst().first).id
        state.selectedMeetingId = first
        var calls: [String] = []
        let actions = MenuBarPopoverView.WindowActions(
            state: state,
            activate: {
                #expect(state.selectedMeetingId == second)
                calls.append("activate")
            }, open: { calls.append($0) }, showSettings: { calls.append("settings") })
        let retired = actions.inspector(first)
        actions.inspector(second)()
        state.meetings.removeAll { $0.id == first }
        retired()
        actions.inspector()()
        actions.settings()
        #expect(state.selectedMeetingId == second)
        #expect(calls == ["activate", "review", "activate", "review", "activate", "settings"])
    }
}

extension MeetingStartPromptTests {
    @MainActor
    @Test(
        "The open menu advances through cached meetings at their end dates without a calendar refresh",
        arguments: [true, false])
    func cachedMeetingExpiry(hasNext: Bool) throws {
        let state = promptDemoState()
        defer { if state.isRecording { state.stopRecording() } }
        let menu = MenuBarPopoverView(appState: state)
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func event(_ id: String, _ offset: TimeInterval) -> CalendarEventContext {
            CalendarEventContext(
                eventId: id, accountEmail: "test@example.com", calendarId: "work",
                calendarName: "Work", title: id, startDate: start.addingTimeInterval(offset),
                endDate: start.addingTimeInterval(offset + 1800))
        }
        let first = event("First", 0)
        let second = event("Second", 1800)
        let cached = [event("Past", -1800), first] + (hasNext ? [second] : [])
        state.upcomingEvents = cached
        let dates = menu.headerDates(from: start)
        #expect(dates == [start, first.endDate] + (hasNext ? [second.endDate] : []))
        let boundary = try #require(dates.dropFirst().first)
        let displayed = state.nextUpcomingEvent(at: boundary.addingTimeInterval(-1))
        #expect(displayed == first)
        menu.recordAction(for: displayed, now: { boundary })()
        #expect(!state.isRecording)
        let refreshed = state.nextUpcomingEvent(at: boundary)
        #expect(refreshed == (hasNext ? second : nil))
        menu.recordAction(for: refreshed, now: { boundary })()
        #expect(state.isRecording)
        #expect(state.activeMeetingRecord?.calendarEvent == refreshed)
        #expect(state.upcomingEvents == cached)
    }
}

extension MeetingStartPromptTests {
    @MainActor @Test("Only bundled launches present a reminder and an expired prompt cannot reopen it")
    func reminderVisibility() async throws {
        let state = promptDemoState()
        defer { state.meetingReminder.dismiss() }
        await state.handleDetectorAction(.promptScheduledRecording(Self.event))
        let panel = try #require(state.meetingReminder.panel)
        try #require(!panel.isVisible)
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        MeetingReminder.present(panel, bundled: true)
        #expect(panel.isVisible)
        #expect(!panel.isKeyWindow)
        await state.handleDetectorAction(.clearPrompt)
        #expect(!panel.isVisible)
        await state.handleDetectorAction(.expireScheduledPrompt)
        #expect(state.meetingReminder.panel == nil)
        #expect(!state.isRecording)
    }
}
