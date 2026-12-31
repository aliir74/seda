import AVFoundation
import AppKit
import Foundation
import SedaCore
import SwiftUI
import Testing

@testable import SedaUI

@MainActor
struct PermissionChecksTests {
    @Test func previewAndUnbundledChecksNeverPrompt() async {
        let checks = PermissionChecks(
            microphoneStatus: {
                Issue.record("Read microphone permission")
                return .denied
            },
            notificationStatus: {
                Issue.record("Read notification permission")
                return .denied
            })
        for demo in [true, false] {
            await checks.refresh(demo: demo, live: false)
            await checks.requestMicrophone { Issue.record("Prompted for microphone access") }
            await checks.requestNotifications { Issue.record("Prompted for notifications") }
            checks.beginAudioTest()
            await checks.runAudioTest(recording: false) {
                Issue.record("Probed system audio")
                return .failed
            }
            await checks.check(PermissionFolder(name: "Demo", url: FileManager.default.temporaryDirectory))
            #expect(checks.microphone == (demo ? .allowed : .unavailable))
            #expect(checks.notifications == (demo ? .unrequested : .unavailable))
            #expect(!checks.testingAudio)
            #expect(checks.audio == .unknown)
            #expect(checks.folders.isEmpty)
        }
    }

    @Test func recordingInvalidatesTheOutstandingProbe() async {
        let checks = PermissionChecks(microphoneStatus: { .authorized }, notificationStatus: { .allowed })
        await checks.refresh(demo: false, live: true)
        for restart in [false, true] {
            checks.beginAudioTest()
            // Suspend exactly where the system probe would yield to the recording change.
            await checks.runAudioTest(recording: false) {
                await checks.runAudioTest(recording: true) {
                    Issue.record("Started another probe while recording")
                    return .failed
                }
                #expect(checks.audio == .unknown)
                #expect(!checks.testingAudio)
                if restart { checks.beginAudioTest() }
                return .detected
            }
            #expect(checks.audio == (restart ? .checking : .unknown))
            #expect(checks.testingAudio == restart)
            if restart {
                await checks.runAudioTest(recording: false) { .silent }
                #expect(checks.audio == .silent)
            }
        }
    }

    @Test func cancelledAudioTestDiscardsLateSignal() async {
        let checks = PermissionChecks(microphoneStatus: { .authorized }, notificationStatus: { .allowed })
        await checks.refresh(demo: false, live: true)
        for cancelBeforeStart in [true, false] {
            checks.beginAudioTest()
            let task = Task { @MainActor in
                if cancelBeforeStart { withUnsafeCurrentTask { $0?.cancel() } }
                await checks.runAudioTest(recording: false) {
                    #expect(!cancelBeforeStart)
                    withUnsafeCurrentTask { $0?.cancel() }
                    return .detected
                }
            }
            await task.value
            #expect(checks.audio == .unknown)
            #expect(!checks.testingAudio)
        }
    }

    @Test func requestsRefreshBothStatuses() async {
        var mic = AVAuthorizationStatus.notDetermined
        var alerts = AccessStatus.unrequested
        let checks = PermissionChecks(microphoneStatus: { mic }, notificationStatus: { alerts })
        await checks.refresh(demo: false, live: true)
        #expect(checks.microphone == .unrequested)
        await checks.requestMicrophone {
            #expect(checks.microphone == .checking)
            mic = .authorized
        }
        #expect(checks.microphone == .allowed)
        await checks.requestNotifications {
            #expect(checks.notifications == .checking)
            alerts = .quiet
            mic = .restricted
        }
        #expect(checks.notifications == .quiet)
        #expect(checks.microphone == .restricted)
        await checks.requestMicrophone { Issue.record("Repeated microphone prompt") }
        await checks.requestNotifications { Issue.record("Repeated notification prompt") }
        mic = .notDetermined
        await checks.refresh(demo: false, live: true)
        mic = .denied
        await checks.requestMicrophone { Issue.record("Permission was already decided") }
        #expect(checks.microphone == .denied)
    }

    @Test func audioTestRespectsRecordingAndReportsResults() async {
        let checks = PermissionChecks(microphoneStatus: { .authorized }, notificationStatus: { .allowed })
        await checks.refresh(demo: false, live: true)
        await checks.runAudioTest(recording: false) {
            Issue.record("Unrequested probe")
            return .failed
        }
        checks.beginAudioTest()
        #expect(checks.testingAudio)
        #expect(checks.audio == .checking)
        await checks.runAudioTest(recording: true) {
            Issue.record("Probed during recording")
            return .failed
        }
        #expect(!checks.testingAudio)
        #expect(checks.audio == .unknown)
        #expect(checks.audioHint(recording: true).contains("Finish the recording"))
        for result in [AccessStatus.silent, .failed, .detected] {
            checks.beginAudioTest()
            await checks.runAudioTest(recording: false) { result }
            #expect(!checks.testingAudio)
            #expect(checks.audio == result)
            let hint = checks.audioHint(recording: false)
            #expect(hint.contains(result == .detected ? "Nothing is saved" : "System Settings"))
        }
    }

    @Test func folderChecksIgnoreDuplicateClicksAndExpiredSessions() async {
        let checks = PermissionChecks(microphoneStatus: { .denied }, notificationStatus: { .denied })
        let vault = PermissionFolder(name: "Vault", url: FileManager.default.temporaryDirectory)
        let alias = PermissionFolder(name: "Rule", url: vault.url)
        await checks.refresh(demo: false, live: true)
        await checks.check(vault) { folder in
            #expect(folder == vault)
            #expect(checks.folders[vault.id] == .checking)
            await checks.refresh(demo: false, live: true)
            await checks.check(alias) { _ in
                Issue.record("A second access check started for the same path")
                return .missing
            }
            #expect(checks.folders[vault.id] == .checking)
            let other = PermissionFolder(name: "Other", url: vault.url.appendingPathComponent("other"))
            await checks.check(other) { _ in .missing }
            #expect(checks.folders[other.id] == .missing)
            return .allowed
        }
        #expect(checks.folders[vault.id] == .allowed)
        await checks.check(alias) { _ in
            await checks.refresh(demo: true, live: false)
            #expect(checks.folders.isEmpty)
            await checks.refresh(demo: false, live: true)
            await checks.check(vault) { _ in .inaccessible }
            return .allowed
        }
        #expect(checks.folders == [vault.id: .inaccessible])
    }

    @Test func explicitFolderChecksKeepSeparateResults() async throws {
        let checks = PermissionChecks(microphoneStatus: { .denied }, notificationStatus: { .denied })
        await checks.refresh(demo: false, live: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = PermissionFolder(name: "Vault", url: root)
        let other = PermissionFolder(name: "Other", url: root.appendingPathComponent("missing"))
        await checks.check(vault)
        await checks.check(other)
        #expect(checks.folders == [vault.id: .allowed, other.id: .missing])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func statusColors() {
        for status in [AccessStatus.allowed, .detected] { #expect(status.color == SedaTheme.mintText) }
        for status in [AccessStatus.denied, .restricted, .inaccessible, .failed] {
            #expect(status.color == SedaTheme.dangerText)
        }
        for status in [AccessStatus.missing, .silent, .quiet] { #expect(status.color == SedaTheme.amberText) }
        #expect(AccessStatus.checking.color == SedaTheme.textSecondary)
    }
}

extension PermissionChecksTests {
    @Test("A delayed notification read cannot replace a newer permission result")
    func newestRefreshWins() async {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (responses, reply) = AsyncStream<AccessStatus>.makeStream()
        var first = true
        let checks = PermissionChecks(
            microphoneStatus: { .authorized },
            notificationStatus: {
                if first {
                    first = false
                    signal.yield(())
                    signal.finish()
                    for await response in responses { return response }
                    return .unknown
                }
                return .denied
            })
        let pending = Task { await checks.refresh(demo: false, live: true) }
        for await _ in started { break }
        await checks.refresh(demo: false, live: true)
        #expect(checks.notifications == .denied)
        reply.yield(.allowed)
        reply.finish()
        await pending.value
        #expect(checks.notifications == .denied)
    }

    @Test("Leaving live mode during a permission request cannot enable live checks again", arguments: [true, false])
    func latePermissionAnswer(microphone: Bool) async {
        let checks = PermissionChecks(microphoneStatus: { .notDetermined }, notificationStatus: { .unrequested })
        await checks.refresh(demo: false, live: true)
        if microphone {
            await checks.requestMicrophone { await checks.refresh(demo: true, live: false) }
        } else {
            await checks.requestNotifications { await checks.refresh(demo: true, live: false) }
        }
        #expect(checks.microphone == .allowed)
        #expect(checks.notifications == .unrequested)
        checks.beginAudioTest()
        #expect(!checks.testingAudio)
    }
}

extension PermissionChecksTests {
    @Test("Leaving live mode clears folder results and drops a suspended audio probe")
    func invalidatesLiveResults() async throws {
        let checks = PermissionChecks(microphoneStatus: { .authorized }, notificationStatus: { .allowed })
        await checks.refresh(demo: false, live: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = PermissionFolder(name: "Not a directory", url: root)
        await checks.check(folder)
        #expect(checks.folders[folder.id] == .missing)
        checks.beginAudioTest()
        await checks.runAudioTest(recording: false) {
            await checks.refresh(demo: false, live: false)
            return .detected
        }
        #expect(checks.audio == .unknown)
        #expect(!checks.testingAudio)
        #expect(checks.folders.isEmpty)
        #expect(checks.notifications == .unavailable)
    }
}

extension PermissionChecksTests {
    @Test("Refreshing during a permission prompt cannot reopen it", arguments: [true, false])
    func refreshDuringPrompt(microphone: Bool) async {
        var mic = AVAuthorizationStatus.notDetermined
        var alerts = AccessStatus.unrequested
        let checks = PermissionChecks(microphoneStatus: { mic }, notificationStatus: { alerts })
        await checks.refresh(demo: false, live: true)
        var prompts = 0
        if microphone {
            await checks.requestMicrophone {
                prompts += 1
                await checks.refresh(demo: false, live: true)
                #expect(checks.microphone == .checking)
                await checks.requestMicrophone { prompts += 1 }
                mic = .authorized
            }
            #expect(checks.microphone == .allowed)
        } else {
            await checks.requestNotifications {
                prompts += 1
                await checks.refresh(demo: false, live: true)
                #expect(checks.notifications == .checking)
                await checks.requestNotifications { prompts += 1 }
                alerts = .quiet
            }
            #expect(checks.notifications == .quiet)
        }
        #expect(prompts == 1)
    }
}

extension PermissionChecksTests {
    @Test("Permissions refreshes on activation without reading live settings in demo mode")
    func activationRefreshesDemo() async throws {
        _ = NSApplication.shared
        let state = AppState(isDemoMode: true)
        state.config.defaultOutputFolder = ""
        state.config.routingRules = []
        state.config.automation.enabled = false
        let center = NotificationCenter()
        let checks = PermissionChecks(
            microphoneStatus: {
                Issue.record("Read live microphone status")
                return .denied
            },
            notificationStatus: {
                Issue.record("Read live notification status")
                return .denied
            })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 500),
            styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = NSHostingView(rootView: PermissionsView(appState: state, checks: checks, center: center))
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        func expectDemo() async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while checks.microphone != .allowed && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(checks.microphone == .allowed)
            #expect(checks.notifications == .unrequested)
            #expect(!window.isVisible)
        }
        try await expectDemo()
        await checks.refresh(demo: false, live: false)
        #expect(checks.microphone == .unavailable)
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await expectDemo()
    }
}

extension PermissionChecksTests {
    @Test("Settings buttons route to their own panes only in live mode")
    func permissionPanes() {
        let folder = PermissionFolder(name: "Fixture", url: FileManager.default.temporaryDirectory)
        let actions: [PermissionAction] = [.microphone, .audio, .notifications, .folder(folder)]
        var opened: [String] = []
        for live in [false, true] {
            for action in actions {
                action.settings(live: live, bundleID: "org.example.Seda") {
                    opened.append($0.absoluteString)
                    return true
                }()
            }
            if !live { #expect(opened.isEmpty) }
        }
        #expect(
            opened == [
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
                "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=org.example.Seda",
                "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders",
            ])
    }

    @Test("Delayed permission actions respect recording and routing changes")
    func delayedPermissionActions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = isolatedMeetingState(in: root, store: MeetingStore(baseDirectory: root), demo: false)
        let checks = PermissionChecks(microphoneStatus: { .denied }, notificationStatus: { .denied })
        await checks.refresh(demo: false, live: true)
        state.config.defaultOutputFolder = root.path
        let folder = try #require(PermissionFolder.configured(in: state.config).first)
        let queued = PermissionAction.folder(folder)
        state.config.defaultOutputFolder = ""
        await queued.perform(in: state, checks: checks)
        #expect(checks.folders.isEmpty)
        state.config.defaultOutputFolder = root.path
        await queued.perform(in: state, checks: checks)
        #expect(checks.folders[folder.id] == .allowed)
        state.isRecording = true
        await PermissionAction.audio.perform(in: state, checks: checks)
        #expect(!checks.testingAudio)
        state.isRecording = false
        PermissionAction.audio.buttonAction(in: state, checks: checks)()
        let deadline = ContinuousClock.now + .seconds(2)
        while !checks.testingAudio && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(checks.testingAudio)
        await checks.runAudioTest(recording: false) { .silent }
        #expect(checks.audio == .silent)
        await PermissionAction.microphone.perform(in: state, checks: checks)
        await PermissionAction.notifications.perform(in: state, checks: checks)
        #expect(checks.microphone == .denied)
        #expect(checks.notifications == .denied)
        let demo = isolatedMeetingState(in: root, store: MeetingStore(baseDirectory: root), demo: true)
        await PermissionAction.audio.perform(in: demo, checks: checks)
        #expect(!checks.testingAudio)
    }
}

extension PermissionChecksTests {
    @Test("Permission buttons require live mode and an idle check, and recording interrupts audio tests")
    func permissionControls() {
        let action = PermissionAction.audio
        #expect(!action.isEnabled(live: false, status: .unknown, recording: false))
        #expect(!action.isEnabled(live: true, status: .checking, recording: false))
        #expect(!action.isEnabled(live: true, status: .unknown, recording: true))
        #expect(action.isEnabled(live: true, status: .unknown, recording: false))
        #expect(PermissionAction.notifications.isEnabled(live: true, status: .unrequested, recording: true))
        #expect(!PermissionsView.shouldTestAudio(testing: false, recording: false))
        #expect(!PermissionsView.shouldTestAudio(testing: true, recording: true))
        #expect(PermissionsView.shouldTestAudio(testing: true, recording: false))
    }
}

extension PermissionChecksTests {
    @Test("An unrequested microphone renders without starting an authorization request")
    func unrequestedMicrophone() async {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let state = isolatedMeetingState(in: root, store: MeetingStore(baseDirectory: root), demo: false)
        let checks = PermissionChecks(microphoneStatus: { .notDetermined }, notificationStatus: { .allowed })
        await checks.refresh(demo: false, live: true)
        let host = NSHostingView(rootView: PermissionsView(appState: state, checks: checks))
        #expect(host.fittingSize.height > 0)
        #expect(checks.microphone == .unrequested)
        #expect(host.window == nil)
    }
}
