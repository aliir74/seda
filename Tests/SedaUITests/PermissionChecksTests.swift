import AVFoundation
import Foundation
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
        await checks.refresh(demo: true, live: false)
        #expect(checks.microphone == .allowed)
        #expect(checks.notifications == .unrequested)
        await checks.requestNotifications { Issue.record("Prompted in demo mode") }
        checks.beginAudioTest()
        #expect(!checks.testingAudio)
        await checks.check(PermissionFolder(name: "Demo", url: FileManager.default.temporaryDirectory))
        #expect(checks.folders.isEmpty)
        await checks.refresh(demo: false, live: false)
        #expect(checks.microphone == .unavailable)
        #expect(checks.notifications == .unavailable)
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
