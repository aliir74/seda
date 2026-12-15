import Foundation
import Testing
@testable import SedaCore

@Suite("CallAudioMonitor and MeetingDetector")
struct MeetingDetectorTests {
    @Test("CallAudioMonitor matches browser helpers and Discord/Safari prefixes")
    func bundleMatching() {
        let monitor = CallAudioMonitor()
        #expect(monitor.matchesTargetBundle("com.google.Chrome"))
        #expect(monitor.matchesTargetBundle("com.google.Chrome.helper.renderer"))
        #expect(monitor.matchesTargetBundle("com.hnc.Discord.helper"))
        #expect(monitor.matchesTargetBundle("com.apple.Safari"))
        #expect(!monitor.matchesTargetBundle("com.apple.Siri"))
        #expect(!monitor.matchesTargetBundle("com.aliirani.seda"))
    }

    @Test("Auto-starts on scheduled calendar event + active Chrome mic and auto-stops after hangup timeout")
    func scheduledAutoStartAndHangupStop() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5, eventGraceSeconds: 300)
        let config = SedaConfig(scheduledMeetingStart: .autoStart, promptAdHocCalls: true, hangupSilenceTimeoutSeconds: 20)
        let t0 = Date(timeIntervalSince1970: 1_765_200_000)
        let event = CalendarEventContext(
            eventId: "e1",
            accountEmail: "ali@ovou.com",
            calendarId: "primary",
            calendarName: "OVOU",
            title: "1-1 with Reza",
            startDate: t0,
            endDate: t0.addingTimeInterval(1800)
        )
        let chrome = [ActiveCallProcess(pid: 4242, bundleId: "com.google.Chrome.helper")]

        let a1 = await detector.tick(now: t0.addingTimeInterval(10), activeProcesses: chrome, calendarEvents: [event], config: config)
        #expect(a1 == [.startScheduledRecording(event)])
        #expect(await detector.state == .recordingScheduled(event: event))

        // Chrome hangs up -> mic inactive starts timer
        let a2 = await detector.tick(now: t0.addingTimeInterval(100), activeProcesses: [], calendarEvents: [event], config: config)
        #expect(a2.isEmpty)

        // Still under 20s -> does not stop yet
        let a3 = await detector.tick(now: t0.addingTimeInterval(115), activeProcesses: [], calendarEvents: [event], config: config)
        #expect(a3.isEmpty)

        // Past 20s -> auto-stops
        let a4 = await detector.tick(now: t0.addingTimeInterval(121), activeProcesses: [], calendarEvents: [event], config: config)
        #expect(a4 == [.stopRecording])
        #expect(await detector.state == .idle)
    }

    @Test("Manual stop never re-records the same scheduled call, but a later event still auto-starts")
    func manualStopSuppressesSameCall() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5, eventGraceSeconds: 300)
        let config = SedaConfig(scheduledMeetingStart: .autoStart, promptAdHocCalls: true, hangupSilenceTimeoutSeconds: 20)
        let t0 = Date(timeIntervalSince1970: 1_765_200_000)
        let event = CalendarEventContext(eventId: "e1", accountEmail: "a@b.com", calendarId: "primary", calendarName: "Work", title: "Sync", startDate: t0, endDate: t0.addingTimeInterval(1800))
        let next = CalendarEventContext(eventId: "e2", accountEmail: "a@b.com", calendarId: "primary", calendarName: "Work", title: "Next", startDate: t0.addingTimeInterval(1800), endDate: t0.addingTimeInterval(3600))
        let chrome = [ActiveCallProcess(pid: 4242, bundleId: "com.google.Chrome.helper")]

        #expect(await detector.tick(now: t0.addingTimeInterval(10), activeProcesses: chrome, calendarEvents: [event], config: config) == [.startScheduledRecording(event)])
        await detector.manualStop()
        #expect(await detector.suppressedEventIds == ["e1"])

        // Call and event still active for a minute: no restart and no ad-hoc prompt.
        for sec in stride(from: 11.0, through: 70.0, by: 1.0) {
            #expect(await detector.tick(now: t0.addingTimeInterval(sec), activeProcesses: chrome, calendarEvents: [event], config: config).isEmpty)
        }
        #expect(await detector.state == .idle)

        // A different event in the same ongoing call still auto-starts.
        let a = await detector.tick(now: t0.addingTimeInterval(1810), activeProcesses: chrome, calendarEvents: [next], config: config)
        #expect(a == [.startScheduledRecording(next)])
    }

    @Test("Manual stop of an ad-hoc call silences prompts until that call ends")
    func manualStopAdHocUntilCallEnds() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5)
        let config = SedaConfig(scheduledMeetingStart: .autoStart, promptAdHocCalls: true)
        let t0 = Date(timeIntervalSince1970: 1_765_200_000)
        let chrome = [ActiveCallProcess(pid: 1, bundleId: "com.google.Chrome")]

        await detector.acceptAdHocRecording()
        await detector.manualStop()
        #expect(await detector.suppressedUntilCallEnds)
        for sec in stride(from: 0.0, through: 30.0, by: 1.0) {
            #expect(await detector.tick(now: t0.addingTimeInterval(sec), activeProcesses: chrome, calendarEvents: [], config: config).isEmpty)
        }

        // One empty poll mid-call is not a hang-up: suppression holds.
        #expect(await detector.tick(now: t0.addingTimeInterval(31), activeProcesses: [], calendarEvents: [], config: config).isEmpty)
        #expect(await detector.suppressedUntilCallEnds)
        for sec in stride(from: 32.0, through: 45.0, by: 1.0) {
            #expect(await detector.tick(now: t0.addingTimeInterval(sec), activeProcesses: chrome, calendarEvents: [], config: config).isEmpty)
        }

        // Call really ends (quiet for the hang-up timeout) -> suppression clears -> a new call prompts again.
        #expect(await detector.tick(now: t0.addingTimeInterval(50), activeProcesses: [], calendarEvents: [], config: config).isEmpty)
        #expect(await detector.tick(now: t0.addingTimeInterval(60), activeProcesses: [], calendarEvents: [], config: config).isEmpty)
        #expect(await detector.suppressedUntilCallEnds)
        #expect(await detector.tick(now: t0.addingTimeInterval(71), activeProcesses: [], calendarEvents: [], config: config).isEmpty)
        #expect(await !detector.suppressedUntilCallEnds)
        #expect(await detector.tick(now: t0.addingTimeInterval(80), activeProcesses: chrome, calendarEvents: [], config: config).isEmpty)
        #expect(await detector.tick(now: t0.addingTimeInterval(86), activeProcesses: chrome, calendarEvents: [], config: config) == [.promptAdHocCall(bundleId: "com.google.Chrome")])
    }

    @Test("A stopped event in its grace window never hides the next event in the same call")
    func suppressedEventDoesNotShadowNext() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5, eventGraceSeconds: 300)
        let config = SedaConfig(scheduledMeetingStart: .autoStart, promptAdHocCalls: true, hangupSilenceTimeoutSeconds: 20)
        let t0 = Date(timeIntervalSince1970: 1_765_200_000)
        let a = CalendarEventContext(eventId: "a", accountEmail: "a@b.com", calendarId: "primary", calendarName: "Work", title: "A", startDate: t0, endDate: t0.addingTimeInterval(1800))
        let b = CalendarEventContext(eventId: "b", accountEmail: "a@b.com", calendarId: "primary", calendarName: "Work", title: "B", startDate: t0.addingTimeInterval(1800), endDate: t0.addingTimeInterval(3600))
        let chrome = [ActiveCallProcess(pid: 1, bundleId: "com.google.Chrome")]

        #expect(await detector.tick(now: t0.addingTimeInterval(10), activeProcesses: chrome, calendarEvents: [a, b], config: config) == [.startScheduledRecording(a)])
        await detector.manualStop()
        // At B's start, A is still inside its 5-minute grace window and listed first.
        let r = await detector.tick(now: t0.addingTimeInterval(1801), activeProcesses: chrome, calendarEvents: [a, b], config: config)
        #expect(r == [.startScheduledRecording(b)])
    }

    @Test("A hang-up that auto-stops a later recording also clears earlier manual-stop suppression")
    func hangupDuringRecordingClearsSuppression() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5, eventGraceSeconds: 300)
        let config = SedaConfig(scheduledMeetingStart: .autoStart, promptAdHocCalls: true, hangupSilenceTimeoutSeconds: 20)
        let t0 = Date(timeIntervalSince1970: 1_765_200_000)
        let a = CalendarEventContext(eventId: "a", accountEmail: "a@b.com", calendarId: "primary", calendarName: "Work", title: "A", startDate: t0, endDate: t0.addingTimeInterval(3600))
        let chrome = [ActiveCallProcess(pid: 1, bundleId: "com.google.Chrome")]

        #expect(await detector.tick(now: t0.addingTimeInterval(10), activeProcesses: chrome, calendarEvents: [a], config: config) == [.startScheduledRecording(a)])
        await detector.manualStop()
        await detector.acceptAdHocRecording(title: "B")
        #expect(await detector.tick(now: t0.addingTimeInterval(20), activeProcesses: [], calendarEvents: [a], config: config).isEmpty)
        #expect(await detector.tick(now: t0.addingTimeInterval(41), activeProcesses: [], calendarEvents: [a], config: config) == [.stopRecording])
        #expect(await detector.suppressedEventIds.isEmpty)
        #expect(await !detector.suppressedUntilCallEnds)
        // Rejoin A right away: it auto-starts.
        #expect(await detector.tick(now: t0.addingTimeInterval(45), activeProcesses: chrome, calendarEvents: [a], config: config) == [.startScheduledRecording(a)])
    }

    @Test("activeEvent prefers the meeting in progress over one only inside its grace window")
    func activeEventPrefersInProgress() {
        let t0 = Date(timeIntervalSince1970: 1_765_200_000)
        let ended = CalendarEventContext(eventId: "a", accountEmail: "a@b.com", calendarId: "primary", calendarName: "Work", title: "A", startDate: t0.addingTimeInterval(-1800), endDate: t0.addingTimeInterval(-60))
        let current = CalendarEventContext(eventId: "b", accountEmail: "a@b.com", calendarId: "primary", calendarName: "Work", title: "B", startDate: t0, endDate: t0.addingTimeInterval(1800))
        let upcoming = CalendarEventContext(eventId: "c", accountEmail: "a@b.com", calendarId: "primary", calendarName: "Work", title: "C", startDate: t0.addingTimeInterval(240), endDate: t0.addingTimeInterval(2000))
        #expect(GoogleCalendarService.activeEvent(in: [ended, current], at: t0.addingTimeInterval(1), graceSeconds: 300)?.eventId == "b")
        #expect(GoogleCalendarService.activeEvent(in: [ended, upcoming], at: t0, graceSeconds: 300)?.eventId == "a") // 60 s past vs 240 s ahead
        #expect(GoogleCalendarService.activeEvent(in: [current, current], at: t0.addingTimeInterval(1), graceSeconds: 300)?.eventId == "b")
        #expect(GoogleCalendarService.activeEvent(in: [ended], at: t0.addingTimeInterval(400), graceSeconds: 300) == nil)
    }

    @Test("After a stop (or failed start), rejoining the same meeting auto-starts again once the call ended")
    func rejoinAfterCallEndsAutoStarts() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5, eventGraceSeconds: 300)
        let config = SedaConfig(scheduledMeetingStart: .autoStart, promptAdHocCalls: true, hangupSilenceTimeoutSeconds: 20)
        let t0 = Date(timeIntervalSince1970: 1_765_200_000)
        let event = CalendarEventContext(eventId: "e1", accountEmail: "a@b.com", calendarId: "primary", calendarName: "Work", title: "Sync", startDate: t0, endDate: t0.addingTimeInterval(1800))
        let chrome = [ActiveCallProcess(pid: 1, bundleId: "com.google.Chrome")]

        #expect(await detector.tick(now: t0.addingTimeInterval(10), activeProcesses: chrome, calendarEvents: [event], config: config) == [.startScheduledRecording(event)])
        await detector.manualStop()
        #expect(await detector.tick(now: t0.addingTimeInterval(20), activeProcesses: [], calendarEvents: [event], config: config).isEmpty)
        #expect(await detector.tick(now: t0.addingTimeInterval(41), activeProcesses: [], calendarEvents: [event], config: config).isEmpty)
        #expect(await detector.suppressedEventIds.isEmpty)
        #expect(await detector.tick(now: t0.addingTimeInterval(60), activeProcesses: chrome, calendarEvents: [event], config: config) == [.startScheduledRecording(event)])
    }

    @Test("Ignores brief ad-hoc mic blip and prompts after 5 seconds")
    func adHocBlipAndPrompt() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5)
        let config = SedaConfig(scheduledMeetingStart: .autoStart, promptAdHocCalls: true)
        let t0 = Date(timeIntervalSince1970: 1_765_200_000)
        let chrome = [ActiveCallProcess(pid: 4242, bundleId: "com.google.Chrome")]

        // Brief 2s blip
        #expect(await detector.tick(now: t0, activeProcesses: chrome, calendarEvents: [], config: config).isEmpty)
        #expect(await detector.tick(now: t0.addingTimeInterval(2), activeProcesses: [], calendarEvents: [], config: config).isEmpty)
        #expect(await detector.state == .idle)

        // Sustained >5s call
        #expect(await detector.tick(now: t0.addingTimeInterval(10), activeProcesses: chrome, calendarEvents: [], config: config).isEmpty)
        let prompt = await detector.tick(now: t0.addingTimeInterval(16), activeProcesses: chrome, calendarEvents: [], config: config)
        #expect(prompt == [.promptAdHocCall(bundleId: "com.google.Chrome")])
        #expect(await detector.state == .promptingAdHoc(bundleId: "com.google.Chrome"))
    }
}
