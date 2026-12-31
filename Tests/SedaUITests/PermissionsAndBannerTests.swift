import AVFoundation
import Foundation
import NotificationFixtures
import SedaCore
import Testing
import UserNotifications
import os

@testable import SedaUI

private struct TestPreferences: NotificationPreferences {
    let authorizationStatus: UNAuthorizationStatus
    var alertSetting: UNNotificationSetting = .enabled
    var alertStyle: UNAlertStyle = .banner
}

private final class TestBannerCenter: BannerCenter, NotificationService, @unchecked Sendable {
    // Configuration runs on the main actor before any delivery tasks start.
    weak var delegate: (any UNUserNotificationCenterDelegate)?
    private(set) var registered = Set<String>()
    let status: AccessStatus
    let allow: Bool
    let prompts = OSAllocatedUnfairLock(initialState: [UNAuthorizationOptions]())
    let deliveries = OSAllocatedUnfairLock(initialState: [String]())

    init(status: AccessStatus, allow: Bool = false) {
        self.status = status
        self.allow = allow
    }

    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        registered = Set(categories.map(\.identifier))
    }

    func authorizationStatus() async -> AccessStatus { status }
    func notificationSettings() async -> TestPreferences { TestPreferences(authorizationStatus: .notDetermined) }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        prompts.withLock { $0.append(options) }
        return allow
    }

    func add(_ request: UNNotificationRequest) async throws {
        let body = request.content.body
        deliveries.withLock { $0.append(body) }
    }
}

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
                threadURL: link,
                open: {
                    opened.append($0)
                    return true
                })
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

private struct SampleTap: SystemAudioTap {
    let samples: [Float]?
    let stops = OSAllocatedUnfairLock(initialState: 0)

    func start(onMonoSamples: @escaping @Sendable ([Float]) -> Void) throws {
        guard let samples else { throw CocoaError(.fileReadUnknown) }
        onMonoSamples(samples)
    }

    func stop() { stops.withLock { $0 += 1 } }
}

extension PermissionsAndBannerTests {
    @Test func systemAudioProbe() async {
        let signal = SampleTap(samples: [0, -0.2])
        let ticks = OSAllocatedUnfairLock(initialState: 0)
        let detected = await SystemAudioCheck.run(tap: signal) { ticks.withLock { $0 += 1 } }
        #expect(detected == .detected)
        #expect(ticks.withLock { $0 } == 1)
        #expect(signal.stops.withLock { $0 } == 1)

        let quiet = SampleTap(samples: [0, 0.00001])
        ticks.withLock { $0 = 0 }
        let silent = await SystemAudioCheck.run(tap: quiet) { ticks.withLock { $0 += 1 } }
        #expect(silent == .silent)
        #expect(ticks.withLock { $0 } == 30)
        #expect(quiet.stops.withLock { $0 } == 1)
    }

    @Test func systemAudioProbeAlwaysStops() async {
        let cancelled = SampleTap(samples: [])
        let status = await SystemAudioCheck.run(tap: cancelled) { throw CancellationError() }
        #expect(status == .unknown)
        #expect(cancelled.stops.withLock { $0 } == 1)

        let unavailable = SampleTap(samples: nil)
        let failed = await SystemAudioCheck.run(tap: unavailable) { Issue.record("Waited after failed start") }
        #expect(failed == .failed)
        #expect(unavailable.stops.withLock { $0 } == 1)
    }
}

extension PermissionsAndBannerTests {
    @Test @MainActor func notificationPermissionDecisions() async {
        // Keep the shared static request in this single test so other permission cases cannot race it.
        let (prompts, opened) = AsyncStream<CheckedContinuation<Bool, Never>>.makeStream()
        let first = Task { @MainActor in
            defer { opened.finish() }
            return await SedaNotifications.authorize(
                status: { .unrequested },
                prompt: {
                    await withCheckedContinuation { reply in
                        opened.yield(reply)
                    }
                })
        }
        var count = 0
        for await reply in prompts {
            count += 1
            // The queued reply cannot run until this main-actor call suspends on the pending request.
            Task { @MainActor in reply.resume(returning: true) }
            let joined = await SedaNotifications.authorize(
                status: {
                    Issue.record("A simultaneous request checked permission again")
                    return .unrequested
                },
                prompt: {
                    Issue.record("A simultaneous request opened a second prompt")
                    return false
                })
            #expect(joined)
        }
        #expect(count == 1)
        #expect(await first.value)
        let fresh = await SedaNotifications.authorize(status: { .denied }, prompt: { true })
        #expect(!fresh)

        for state in [AccessStatus.allowed, .quiet, .denied, .unavailable] {
            let granted = await SedaNotifications.authorize(
                status: { state },
                prompt: {
                    Issue.record("Only an unrequested permission should ask")
                    return false
                })
            #expect(granted == (state == .allowed || state == .quiet))
        }
        for answer in [true, false] {
            let granted = await SedaNotifications.authorize(status: { .unrequested }, prompt: { answer })
            #expect(granted == answer)
        }
        let failed = await SedaNotifications.authorize(status: { .unrequested }, prompt: { throw CancellationError() })
        #expect(!failed)

        // Use this same test for the delivery path because it shares the in-flight permission request.
        let center = TestBannerCenter(status: .unrequested, allow: true)
        SedaNotifications.configure(center)
        #expect(center.delegate != nil)
        #expect(
            center.registered == [
                SedaNotifications.meetingOverCategory, SedaNotifications.meetingStartCategory,
                SedaNotifications.adHocCallCategory,
            ])
        let build = SedaNotifications.requestBuilder(identifier: "meeting", title: "Meeting", body: "Review")
        #expect(SedaNotifications.post(build, using: nil) == nil)
        await SedaNotifications.post(build, using: center)?.value
        #expect(center.prompts.withLock { $0 } == [[.alert, .sound]])
        #expect(center.deliveries.withLock { $0 } == ["Review"])

        for state in [AccessStatus.unrequested, .denied, .allowed, .quiet] {
            let other = TestBannerCenter(status: state)
            await SedaNotifications.post(build, using: other)?.value
            let expected = state == .allowed || state == .quiet
            #expect(other.deliveries.withLock { $0 } == (expected ? ["Review"] : []))
            #expect(other.prompts.withLock { $0.count } == (state == .unrequested ? 1 : 0))
            let expired = SedaNotifications.requestBuilder(
                identifier: "expired", title: "Meeting", body: "Stale", stillRelevant: { false })
            await SedaNotifications.post(expired, using: other)?.value
            #expect(other.deliveries.withLock { $0.count } == (expected ? 1 : 0))
        }
    }

    @Test func notificationRoutes() {
        let actions = Dictionary(
            uniqueKeysWithValues: SedaNotifications.categories().map {
                ($0.identifier, $0.actions.map(\.identifier))
            })
        let prompt = [SedaNotifications.startRecordingAction, SedaNotifications.skipRecordingAction]
        #expect(
            actions == [
                SedaNotifications.meetingOverCategory: [SedaNotifications.stopRecordingAction],
                SedaNotifications.meetingStartCategory: prompt,
                SedaNotifications.adHocCallCategory: prompt,
            ])
    }

    @Test func notificationPayloads() async throws {
        let denied = await SedaNotifications.makeRequest(
            identifier: "call", title: "Call", body: "Test", authorized: false,
            stillRelevant: {
                Issue.record("Checked relevance after denial")
                return true
            })
        #expect(denied == nil)
        let stale = await SedaNotifications.makeRequest(
            identifier: "call", title: "Call", body: "Test", authorized: true, stillRelevant: { false })
        #expect(stale == nil)
        let url = try #require(URL(string: "https://example.com/thread"))
        let result = await SedaNotifications.makeRequest(
            identifier: "call", title: "Call", body: "Test", categoryIdentifier: SedaNotifications.meetingOverCategory,
            recordingId: "r", eventId: "e", threadURL: url, authorized: true, stillRelevant: { true })
        let request = try #require(result)
        #expect(request.identifier.hasPrefix("call-"))
        #expect(request.trigger == nil)
        #expect(request.content.title == "Call")
        #expect(request.content.body == "Test")
        #expect(request.content.categoryIdentifier == SedaNotifications.meetingOverCategory)
        #expect(
            request.content.userInfo as? [String: String] == [
                "recordingId": "r", "eventId": "e", "threadURL": url.absoluteString,
            ])
        let plain = await SedaNotifications.makeRequest(
            identifier: "call", title: "Call", body: "Test", authorized: true)
        #expect(plain?.content.userInfo.isEmpty == true)
        #expect(plain?.content.categoryIdentifier == "")
        #expect(plain?.identifier != request.identifier)
    }
}

extension PermissionsAndBannerTests {
    @Test func deliveryChecksPermissionBeforeBuildingAndDropsStaleBanners() async {
        let denied = SedaNotifications.requestBuilder(
            identifier: "denied", title: "Denied", body: "Call",
            stillRelevant: {
                Issue.record("Checked relevance after denial")
                return true
            })
        await SedaNotifications.deliver(
            denied, authorize: { false },
            add: { _ in Issue.record("Delivered a denied notification") })
        let stale = SedaNotifications.requestBuilder(
            identifier: "expired", title: "Expired", body: "Call", stillRelevant: { false })
        await SedaNotifications.deliver(
            stale, authorize: { true },
            add: { _ in
                Issue.record("Delivered a stale notification")
            })
    }

    @Test func meetingBannerSurvivesDeliveryAndRoutesStop() async throws {
        let url = try #require(URL(string: "https://example.com/meeting"))
        let build = SedaNotifications.requestBuilder(
            identifier: "meeting", title: "Over", body: "Review",
            categoryIdentifier: SedaNotifications.meetingOverCategory,
            recordingId: "recording-1", eventId: "event-2", threadURL: url)
        var answers: [BannerResponse] = []
        await SedaNotifications.deliver(
            build, authorize: { true },
            add: { request in
                #expect(request.identifier.hasPrefix("meeting-"))
                #expect(request.content.title == "Over")
                #expect(request.content.body == "Review")
                answers.append(BannerResponse(action: SedaNotifications.stopRecordingAction, content: request.content))
                throw CancellationError()
            })
        #expect(answers.count == 1)
        let answer = try #require(answers.first)
        #expect(answer.eventId == "event-2")
        #expect(answer.category == SedaNotifications.meetingOverCategory)
        #expect(answer.threadURL == url.absoluteString)
        await MainActor.run {
            let previous = SedaNotifications.onStopRecordingRequested
            defer { SedaNotifications.onStopRecordingRequested = previous }
            var stopped: [String] = []
            SedaNotifications.onStopRecordingRequested = { stopped.append($0) }
            answer.route()
            let invalid = UNMutableNotificationContent()
            invalid.userInfo = [SedaNotifications.recordingIdKey: 42]
            BannerResponse(action: SedaNotifications.stopRecordingAction, content: invalid).route()
            #expect(stopped == ["recording-1"])
        }
    }
}

extension PermissionsAndBannerTests {
    @Test("Folder access follows the opened directory and distinguishes read errors from end of directory")
    func directoryProbe() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let readOnly = root.appendingPathComponent("read-only", isDirectory: true)
        try manager.createDirectory(at: readOnly, withIntermediateDirectories: false)
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readOnly.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: readOnly.path) }
        let restricted = PermissionFolder(name: "Read only", url: readOnly)
        try #require(manager.isReadableFile(atPath: readOnly.path))
        #expect(restricted.check() == .inaccessible)

        let alias = root.appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: root)
        let folder = PermissionFolder(name: "Vault", url: alias)
        #expect(
            folder.check { _ in
                errno = EIO
                return nil
            } == .inaccessible)
        #expect(
            folder.check { _ in
                errno = 0
                return nil
            } == .allowed)
        let result = folder.check { directory in
            let entry = readdir(directory)
            if unlink(alias.path) != 0 { Issue.record("Failed to retire temporary alias") }
            return entry
        }
        #expect(result == .allowed)
        #expect(folder.check() == .missing)
        try manager.createSymbolicLink(at: alias, withDestinationURL: alias)
        #expect(folder.check() == .inaccessible)
    }

    @Test("Cancellation before audio testing never starts a tap, and cancellation during the wait discards signal")
    func cancelledTapProbe() async {
        let skipped = SampleTap(samples: [1])
        let early = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await SystemAudioCheck.run(tap: skipped) { Issue.record("Waited after cancellation") }
        }.value
        #expect(early == .unknown)
        #expect(skipped.stops.withLock { $0 } == 0)
        let active = SampleTap(samples: [1])
        let late = await Task {
            await SystemAudioCheck.run(tap: active) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }.value
        #expect(late == .unknown)
        #expect(active.stops.withLock { $0 } == 1)
        #expect(!SystemAudioCheck.hasSignal([.infinity, -.infinity, .nan, -0.00001]))
        #expect(SystemAudioCheck.hasSignal([.nan, -0.001]))
    }
}

extension PermissionsAndBannerTests {
    @Test("Unknown system authorization values never count as access")
    func unknownAuthorizationValues() throws {
        let mic = try #require(AVAuthorizationStatus(rawValue: 999))
        let alerts = try #require(UNAuthorizationStatus(rawValue: 999))
        #expect(AccessStatus.microphone(mic) == .unavailable)
        #expect(AccessStatus.notifications(alerts) == .unavailable)
    }

    @MainActor @Test("Permission actions request audio only and refresh the final status")
    func permissionAdapters() async throws {
        try #require(!SedaNotifications.isRunningInsideAppBundle)
        enum Device: MicrophoneAuthorization {
            static let status = OSAllocatedUnfairLock(initialState: AVAuthorizationStatus.notDetermined)
            static func authorizationStatus(for mediaType: AVMediaType) -> AVAuthorizationStatus {
                #expect(mediaType == .audio)
                return status.withLock { $0 }
            }
            static func requestAccess(for mediaType: AVMediaType) async -> Bool {
                #expect(mediaType == .audio)
                status.withLock { $0 = .denied }
                return false
            }
        }
        Device.status.withLock { $0 = .notDetermined }
        let checks = PermissionChecks(device: Device.self)
        await checks.refresh(demo: false, live: true)
        #expect(checks.microphone == .unrequested)
        #expect(checks.notifications == .unavailable)
        await checks.requestMicrophoneAccess()
        #expect(checks.microphone == .denied)
        let notifications = PermissionChecks(microphoneStatus: { .denied }, notificationStatus: { .unrequested })
        await notifications.refresh(demo: false, live: true)
        await notifications.requestNotifications()
        #expect(notifications.notifications == .unrequested)
        struct BlockedTap: PermissionAudioTap {
            init() { Issue.record("Created an audio tap during a recording") }
            func start(onMonoSamples: @escaping @Sendable ([Float]) -> Void) {}
            func stop() {}
        }
        struct SignalTap: PermissionAudioTap {
            func start(onMonoSamples: @escaping @Sendable ([Float]) -> Void) { onMonoSamples([0.25]) }
            func stop() {}
        }
        checks.beginAudioTest()
        await checks.runSystemAudioTest(recording: true, tapType: BlockedTap.self)
        #expect(checks.audio == .unknown)
        checks.beginAudioTest()
        await checks.runSystemAudioTest(recording: false, tapType: SignalTap.self)
        #expect(checks.audio == .detected)
        #expect(!checks.testingAudio)
    }
}

extension PermissionsAndBannerTests {
    @MainActor @Test("An app bundle registers categories and delivers through the offline service")
    func systemBannerAdapter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).app")
        let contents = root.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let info = ["CFBundleIdentifier": "org.example.fixture", "CFBundlePackageType": "APPL"]
        try PropertyListEncoder().encode(info).write(to: contents.appendingPathComponent("Info.plist"))
        let bundle = try #require(Bundle(url: root))
        enum FixtureProvider: NotificationProvider {
            static let service = TestBannerCenter(status: .unrequested, allow: true)
            static func current() -> TestBannerCenter { service }
        }
        let service = FixtureProvider.service
        let adapter = SedaNotifications.center(for: bundle, provider: FixtureProvider.self)
        let center = try #require(adapter)
        SedaNotifications.configure(center)
        let delegate = try #require(center.delegate)
        #expect(service.registered == Set(SedaNotifications.categories().map(\.identifier)))
        let build = SedaNotifications.requestBuilder(
            identifier: "fixture", title: "Ended", body: "Fixture",
            categoryIdentifier: SedaNotifications.meetingOverCategory, recordingId: "recording")
        await SedaNotifications.post(build, using: center)?.value
        #expect(service.prompts.withLock { $0 } == [[.alert, .sound]])
        #expect(service.deliveries.withLock { $0 } == ["Fixture"])
        #expect(delegate === service.delegate)
    }

    @MainActor @Test("Foreground presentation returns the banner, list and sound options", .timeLimit(.minutes(1)))
    func foregroundPresentation() async throws {
        let service = TestBannerCenter(status: .allowed)
        SedaNotifications.configure(service)
        let delegate = try #require(service.delegate)
        // Older SDKs can infer MainActor for an unannotated Objective-C completion.
        // The delegate may complete on any executor. Only capture the continuation.
        let (options, onMain): (UNNotificationPresentationOptions, Bool) = await withCheckedContinuation { reply in
            BannerFixture.present(to: delegate) { @Sendable options in
                reply.resume(returning: (options, Thread.isMainThread))
            }
        }
        #expect(!onMain)
        #expect(options == [.banner, .list, .sound])
    }

    @MainActor @Test("A notification response routes Stop before completing", .timeLimit(.minutes(1)))
    func foregroundResponse() async throws {
        let service = TestBannerCenter(status: .allowed)
        SedaNotifications.configure(service)
        let delegate = try #require(service.delegate)
        let previous = SedaNotifications.onStopRecordingRequested
        defer { SedaNotifications.onStopRecordingRequested = previous }
        var stopped: [String] = []
        SedaNotifications.onStopRecordingRequested = { stopped.append($0) }
        let content = UNMutableNotificationContent()
        content.userInfo = [SedaNotifications.recordingIdKey: "recording"]
        let request = UNNotificationRequest(identifier: "fixture", content: content, trigger: nil)
        let onMain: Bool = await withCheckedContinuation { reply in
            BannerFixture.respond(to: delegate, action: SedaNotifications.stopRecordingAction, request: request) {
                @Sendable in
                reply.resume(returning: Thread.isMainThread)
            }
        }
        #expect(!onMain)
        #expect(stopped == ["recording"])
    }

    @Test("System banners need both alert permission and a visible style")
    func systemBannerPreferences() {
        for (preferences, expected) in [
            (TestPreferences(authorizationStatus: .authorized), AccessStatus.allowed),
            (TestPreferences(authorizationStatus: .authorized, alertSetting: .disabled), .quiet),
            (TestPreferences(authorizationStatus: .authorized, alertStyle: .none), .quiet),
            (TestPreferences(authorizationStatus: .denied), .denied),
        ] {
            #expect(preferences.accessStatus == expected)
        }
    }
}
