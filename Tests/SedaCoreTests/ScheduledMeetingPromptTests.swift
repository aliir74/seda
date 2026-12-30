import Foundation
import Testing

@testable import SedaCore

@Suite("Scheduled meeting start: ask, auto-start or nothing")
struct ScheduledMeetingPromptTests {
    let t0 = Date(timeIntervalSince1970: 1_765_200_000)
    let chrome = [ActiveCallProcess(pid: 4242, bundleId: "com.google.Chrome.helper")]

    func event(_ id: String = "e1", startOffset: TimeInterval = 0) -> CalendarEventContext {
        CalendarEventContext(
            eventId: id, accountEmail: "a@b.com", calendarId: "primary", calendarName: "Work", title: "Sync \(id)",
            startDate: t0.addingTimeInterval(startOffset), endDate: t0.addingTimeInterval(startOffset + 1800))
    }

    @Test("A new config asks, and auto-start is off")
    func defaultIsAsk() {
        let config = SedaConfig()
        #expect(config.scheduledMeetingStart == .ask)
        #expect(config.autoStartScheduledMeetings == false)
        #expect(ScheduledMeetingStart.allCases.map(\.displayName) == ["Ask me", "Start recording", "Do nothing"])
    }

    @Test(
        "A stored legacy autoStartScheduledMeetings=true (the old default) now asks; the setter keeps the legacy key in step"
    )
    func legacyTrueNowAsks() throws {
        var legacy = SedaConfig()
        legacy.scheduledMeetingStartMode = nil
        legacy.autoStartScheduledMeetings = true
        let data = try JSONEncoder().encode(legacy)
        #expect(!String(decoding: data, as: UTF8.self).contains("scheduledMeetingStartMode"))
        var decoded = try JSONDecoder().decode(SedaConfig.self, from: data)
        #expect(decoded.scheduledMeetingStart == .ask)

        for mode in ScheduledMeetingStart.allCases {
            decoded.scheduledMeetingStart = mode
            #expect(decoded.autoStartScheduledMeetings == (mode == .autoStart))
            let again = try JSONDecoder().decode(SedaConfig.self, from: JSONEncoder().encode(decoded))
            #expect(again.scheduledMeetingStart == mode)
        }
    }

    @Test("Ask: the call joined 2 min early prompts once, then accept records that event")
    func askPromptsOnceThenAccept() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5)
        let config = SedaConfig(scheduledMeetingStart: .ask)
        let e = event()
        #expect(
            await detector.tick(
                now: t0.addingTimeInterval(-120), activeProcesses: chrome, calendarEvents: [e], config: config) == [
                    .promptScheduledRecording(e)
                ])
        #expect(await detector.state == .promptingScheduled(event: e))
        // No repeat prompt and no ad-hoc prompt while waiting for an answer.
        for sec in stride(from: -119.0, through: -60.0, by: 1.0) {
            #expect(
                await detector.tick(
                    now: t0.addingTimeInterval(sec), activeProcesses: chrome, calendarEvents: [e], config: config
                ).isEmpty)
        }
        await detector.manualStart(title: e.title, event: e)
        #expect(await detector.state == .recordingScheduled(event: e))
    }

    @Test("Don't record: no prompt again and no ad-hoc prompt until the call ends; the next call prompts again")
    func declineSilencesUntilCallEnds() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5)
        let config = SedaConfig(scheduledMeetingStart: .ask, promptAdHocCalls: true, hangupSilenceTimeoutSeconds: 20)
        let e = event()
        #expect(
            await detector.tick(now: t0, activeProcesses: chrome, calendarEvents: [e], config: config) == [
                .promptScheduledRecording(e)
            ])
        await detector.declineScheduledRecording(eventId: "e1")
        #expect(await detector.state == .idle)
        for sec in stride(from: 1.0, through: 60.0, by: 1.0) {
            #expect(
                await detector.tick(
                    now: t0.addingTimeInterval(sec), activeProcesses: chrome, calendarEvents: [e], config: config
                ).isEmpty)
        }
        // The call ends (quiet for the hang-up window), then the user rejoins: ask again.
        for sec in stride(from: 61.0, through: 82.0, by: 1.0) {
            _ = await detector.tick(
                now: t0.addingTimeInterval(sec), activeProcesses: [], calendarEvents: [e], config: config)
        }
        #expect(
            await detector.tick(
                now: t0.addingTimeInterval(90), activeProcesses: chrome, calendarEvents: [e], config: config) == [
                    .promptScheduledRecording(e)
                ])
    }

    @Test("A late Don't record for another event leaves the current prompt up")
    func staleDeclineKeepsPrompt() async {
        let detector = MeetingDetector()
        let e = event()
        _ = await detector.tick(now: t0, activeProcesses: chrome, calendarEvents: [e], config: SedaConfig())
        await detector.declineScheduledRecording(eventId: "old")
        #expect(await detector.suppressedUntilCallEnds == false)
        #expect(await detector.suppressedEventIds.isEmpty)
        #expect(await detector.state == .promptingScheduled(event: e))
    }

    @Test("The reminder survives silence and calendar expiry until answered or disabled")
    func promptClears() async {
        let e = event()
        let ask = SedaConfig(scheduledMeetingStart: .ask)

        let d1 = MeetingDetector()
        _ = await d1.tick(now: t0, activeProcesses: chrome, calendarEvents: [e], config: ask)
        #expect(
            await d1.tick(now: t0.addingTimeInterval(1), activeProcesses: [], calendarEvents: [e], config: ask) == [])
        #expect(await d1.state == .promptingScheduled(event: e))

        let d2 = MeetingDetector()
        _ = await d2.tick(now: t0, activeProcesses: chrome, calendarEvents: [e], config: ask)
        #expect(
            await d2.tick(
                now: t0.addingTimeInterval(1800 + 301), activeProcesses: chrome, calendarEvents: [e], config: ask) == [
                    .expireScheduledPrompt
                ])

        #expect(await d2.state == .idle)
        #expect(
            await d2.tick(now: t0.addingTimeInterval(2110), activeProcesses: chrome, calendarEvents: [], config: ask)
                == [.promptAdHocCall(bundleId: chrome[0].bundleId)])
        let next = event("next", startOffset: 2200)
        #expect(
            await d2.tick(
                now: t0.addingTimeInterval(2200), activeProcesses: chrome, calendarEvents: [next], config: ask) == [
                    .clearPrompt, .promptScheduledRecording(next),
                ])

        let d3 = MeetingDetector()
        _ = await d3.tick(now: t0, activeProcesses: chrome, calendarEvents: [e], config: ask)
        #expect(
            await d3.tick(
                now: t0.addingTimeInterval(1), activeProcesses: chrome, calendarEvents: [e],
                config: SedaConfig(scheduledMeetingStart: .off)) == [.clearPrompt])
    }

    @Test("Switching to auto-start while asking starts the recording")
    func switchToAutoStartWhileAsking() async {
        let detector = MeetingDetector()
        let e = event()
        _ = await detector.tick(now: t0, activeProcesses: chrome, calendarEvents: [e], config: SedaConfig())
        let a = await detector.tick(
            now: t0.addingTimeInterval(1), activeProcesses: chrome, calendarEvents: [e],
            config: SedaConfig(scheduledMeetingStart: .autoStart))
        #expect(a == [.clearPrompt, .startScheduledRecording(e)])
        #expect(await detector.state == .recordingScheduled(event: e))
    }

    @Test("An event coming into its window replaces the ad-hoc prompt")
    func eventReplacesAdHocPrompt() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5)
        let config = SedaConfig(scheduledMeetingStart: .ask, promptAdHocCalls: true)
        let e = event(startOffset: 310)  // window opens at t0+10
        _ = await detector.tick(now: t0, activeProcesses: chrome, calendarEvents: [e], config: config)
        #expect(
            await detector.tick(
                now: t0.addingTimeInterval(5), activeProcesses: chrome, calendarEvents: [e], config: config) == [
                    .promptAdHocCall(bundleId: "com.google.Chrome.helper")
                ])
        #expect(
            await detector.tick(
                now: t0.addingTimeInterval(11), activeProcesses: chrome, calendarEvents: [e], config: config) == [
                    .clearPrompt, .promptScheduledRecording(e),
                ])
    }

    @Test("Do nothing: a scheduled call is treated like any call (ad-hoc prompt if enabled)")
    func offFallsThroughToAdHoc() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5)
        let config = SedaConfig(scheduledMeetingStart: .off, promptAdHocCalls: true)
        let e = event()
        #expect(await detector.tick(now: t0, activeProcesses: chrome, calendarEvents: [e], config: config).isEmpty)
        #expect(
            await detector.tick(
                now: t0.addingTimeInterval(5), activeProcesses: chrome, calendarEvents: [e], config: config) == [
                    .promptAdHocCall(bundleId: "com.google.Chrome.helper")
                ])
        #expect(
            await detector.tick(now: t0.addingTimeInterval(6), activeProcesses: [], calendarEvents: [e], config: config)
                == [.clearPrompt])
    }
}
