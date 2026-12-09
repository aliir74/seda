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
        let config = SedaConfig(autoStartScheduledMeetings: true, promptAdHocCalls: true, hangupSilenceTimeoutSeconds: 20)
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
        let config = SedaConfig(autoStartScheduledMeetings: true, promptAdHocCalls: true, hangupSilenceTimeoutSeconds: 20)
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
        let config = SedaConfig(autoStartScheduledMeetings: true, promptAdHocCalls: true)
        let t0 = Date(timeIntervalSince1970: 1_765_200_000)
        let chrome = [ActiveCallProcess(pid: 1, bundleId: "com.google.Chrome")]

        await detector.acceptAdHocRecording()
        await detector.manualStop()
        #expect(await detector.suppressedUntilCallEnds)
        for sec in stride(from: 0.0, through: 30.0, by: 1.0) {
            #expect(await detector.tick(now: t0.addingTimeInterval(sec), activeProcesses: chrome, calendarEvents: [], config: config).isEmpty)
        }

        // Call ends -> suppression clears -> a new call prompts again.
        #expect(await detector.tick(now: t0.addingTimeInterval(31), activeProcesses: [], calendarEvents: [], config: config).isEmpty)
        #expect(await !detector.suppressedUntilCallEnds)
        #expect(await detector.tick(now: t0.addingTimeInterval(40), activeProcesses: chrome, calendarEvents: [], config: config).isEmpty)
        #expect(await detector.tick(now: t0.addingTimeInterval(46), activeProcesses: chrome, calendarEvents: [], config: config) == [.promptAdHocCall(bundleId: "com.google.Chrome")])
    }

    @Test("Ignores brief ad-hoc mic blip and prompts after 5 seconds")
    func adHocBlipAndPrompt() async {
        let detector = MeetingDetector(adHocPromptDelaySeconds: 5)
        let config = SedaConfig(autoStartScheduledMeetings: true, promptAdHocCalls: true)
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
