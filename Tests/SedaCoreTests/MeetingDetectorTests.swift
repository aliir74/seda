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
