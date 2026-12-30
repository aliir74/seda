import AVFoundation
import Foundation
import SedaCore
import Testing
import UserNotifications

@testable import SedaUI

struct PermissionsAndBannerTests {
    @Test @MainActor func automationBannerOnlyOpensOnClick() async throws {
        let link = "http://127.0.0.1:3773/\(UUID())/\(UUID())"
        let banner = AutomationBanner(meetingTitle: "Design review", result: .init(target: .t3Code, output: link))
        #expect(banner.title == "Sent to T3 Code thread")
        #expect(banner.body == "Design review")
        let destination = try #require(banner.threadURL)
        #expect(destination.absoluteString == link)
        let ipv6 = "http://[::1]:3773/env/thread"
        #expect(AutomationBanner.destination(ipv6)?.absoluteString == ipv6)
        var opened: [URL] = []
        for action in [UNNotificationDismissActionIdentifier, UNNotificationDefaultActionIdentifier] {
            SedaNotifications.handleResponse(
                actionIdentifier: action, recordingId: nil,
                threadURL: link, open: { opened.append($0) })
        }
        #expect(opened == [destination])
        for target in MeetingAutomationTarget.allCases {
            for output in [
                "", "some output", "file:///private/file", "javascript:alert(1)", "http://example.org",
                "https://a:b@example.org", link + "\nlog message",
            ] {
                let result = AutomationBanner(meetingTitle: "Review", result: .init(target: target, output: output))
                #expect(result.threadURL == nil)
                #expect(result.body == "Review")
            }
            let result = AutomationBanner(
                meetingTitle: "Review", result: .init(target: target, output: "https://example.org/t"))
            #expect((result.threadURL != nil) == (target == .t3Code))
        }
        #expect(await AccessStatus.currentNotifications() == .unavailable)
        #expect(await SedaNotifications.requestAuthorization() == false)
    }

    @Test func accessStates() {
        #expect(AccessStatus.microphone(.authorized) == .allowed)
        #expect(AccessStatus.microphone(.denied) == .denied)
        #expect(AccessStatus.microphone(.restricted) == .restricted)
        #expect(AccessStatus.microphone(.notDetermined) == .unrequested)
        #expect(AccessStatus.notifications(.authorized) == .allowed)
        #expect(AccessStatus.notifications(.notDetermined) == .unrequested)
        #expect(AccessStatus.notifications(.denied) == .denied)
        #expect(AccessStatus.notifications(.authorized, showsAlerts: false) == .quiet)
        #expect(AccessStatus.notifications(.denied, showsAlerts: false) == .denied)
        #expect(AccessStatus.notifications(.provisional) == .quiet)
        #expect(!SystemAudioCheck.hasSignal([0, 0, 0]))
        #expect(SystemAudioCheck.hasSignal([0, -0.1, 0]))
    }

    @Test func folderChecks() throws {
        let temp = FileManager.default.temporaryDirectory
        var config = SedaConfig(
            defaultOutputFolder: "~/Notes",
            routingRules: [
                RoutingRule(name: "Same", outputFolder: NSHomeDirectory() + "/Notes/"),
                RoutingRule(name: "Fallback", outputFolder: " "),
                RoutingRule(name: "Other", outputFolder: temp.path),
            ])
        config.automation.workingDirectory = temp.appendingPathComponent(UUID().uuidString).path
        let targets = PermissionFolder.configured(in: config)
        #expect(targets.map(\.name) == ["Default vault", "Other"])
        #expect(try #require(targets.last).check() == .allowed)
        config.automation.enabled = true
        let folder = try #require(PermissionFolder.configured(in: config).last)
        #expect(folder.name == "Automation")
        #expect(folder.check() == .missing)
        #expect(!FileManager.default.fileExists(atPath: folder.id))
        #expect(PermissionFolder.configured(in: SedaConfig()).isEmpty)
    }
}
