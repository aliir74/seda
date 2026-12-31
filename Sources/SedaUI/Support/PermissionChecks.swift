import AVFoundation
import Foundation
import Observation
import SedaCore
import UserNotifications
import os

enum AccessStatus: String, Sendable {
    case unknown = "Not checked"
    case checking = "Checking…"
    case unrequested = "Not requested"
    case allowed = "Allowed"
    case denied = "Denied"
    case restricted = "Restricted"
    case quiet = "Quiet delivery"
    case unavailable = "Unavailable"
    case missing = "Folder missing"
    case inaccessible = "No access"
    case detected = "Sound detected"
    case silent = "No sound"
    case failed = "Test failed"

    static func microphone(_ status: AVAuthorizationStatus) -> Self {
        switch status {
        case .notDetermined: .unrequested
        case .authorized: .allowed
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .unavailable
        }
    }

    static func currentNotifications() async -> Self {
        await SedaNotifications.center?.authorizationStatus() ?? .unavailable
    }

    static func notifications(_ status: UNAuthorizationStatus, showsAlerts: Bool = true) -> Self {
        switch status {
        case .notDetermined: .unrequested
        case .authorized: showsAlerts ? .allowed : .quiet
        case .provisional: .quiet
        case .denied: .denied
        @unknown default: .unavailable
        }
    }
}

struct PermissionFolder: Identifiable, Equatable {
    let name: String
    let url: URL
    var id: String { url.path }

    static func configured(in config: SedaConfig) -> [Self] {
        var folders = [("Default vault", config.defaultOutputFolder)]
        folders += config.routingRules.map { ($0.name, $0.outputFolder) }
        if config.automation.enabled {
            folders.append(("Automation", config.automation.workingDirectory))
        }
        var seen = Set<String>()
        return folders.compactMap { name, path in
            let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
                .standardizedFileURL
            guard seen.insert(url.path).inserted else { return nil }
            return Self(name: name, url: url)
        }
    }

    /// Only run on an explicit click. Opening a protected directory can itself prompt.
    func check(readEntry: (UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>? = { readdir($0) })
        -> AccessStatus
    {
        guard let directory = opendir(url.path) else {
            return errno == ENOENT || errno == ENOTDIR ? .missing : .inaccessible
        }
        defer { closedir(directory) }
        errno = 0
        if readEntry(directory) == nil && errno != 0 { return .inaccessible }
        // Keep both checks on the same directory even if a symlink changes mid-probe.
        return faccessat(dirfd(directory), ".", W_OK | X_OK, 0) == 0 ? .allowed : .inaccessible
    }
}

/// Core Audio has no public audio-only authorization getter. A working tap can also
/// return silence, so only report the observed signal. Never save any audio here.
enum SystemAudioCheck {
    static func run(
        tap: any SystemAudioTap = CoreAudioTapCapture(),
        wait: @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(100)) }
    ) async -> AccessStatus {
        guard !Task.isCancelled else { return .unknown }
        let heard = OSAllocatedUnfairLock(initialState: false)
        defer { tap.stop() }
        do {
            try tap.start { samples in
                if hasSignal(samples) { heard.withLock { $0 = true } }
            }
            for _ in 0..<30 {
                try await wait()
                try Task.checkCancellation()
                if heard.withLock({ $0 }) { return .detected }
            }
            return .silent
        } catch is CancellationError {
            return .unknown
        } catch {
            return .failed
        }
    }

    static func hasSignal(_ samples: [Float]) -> Bool {
        samples.contains { $0.isFinite && abs($0) > 0.00001 }
    }
}

protocol MicrophoneAuthorization {
    static func authorizationStatus(for mediaType: AVMediaType) -> AVAuthorizationStatus
    @MainActor static func requestAccess(for mediaType: AVMediaType) async -> Bool
}

extension AVCaptureDevice: MicrophoneAuthorization {}

protocol PermissionAudioTap: SystemAudioTap {
    init()
}

extension CoreAudioTapCapture: PermissionAudioTap {}

@MainActor
@Observable
final class PermissionChecks {
    private(set) var microphone: AccessStatus = .checking
    private(set) var notifications: AccessStatus = .checking
    private(set) var audio: AccessStatus = .unknown
    private(set) var folders: [String: AccessStatus] = [:]
    private var audioTestID: UUID?
    var testingAudio: Bool { audioTestID != nil }

    // A refresh supersedes older reads. Leaving live mode also invalidates outstanding actions.
    @ObservationIgnored private var liveSession: UUID?
    @ObservationIgnored private var refreshID = UUID()
    @ObservationIgnored private var requestingMicrophone = false
    @ObservationIgnored private var requestingNotifications = false
    private let microphoneStatus: () -> AVAuthorizationStatus
    private let notificationStatus: () async -> AccessStatus

    private let device: any MicrophoneAuthorization.Type

    init(
        device: any MicrophoneAuthorization.Type = AVCaptureDevice.self,
        microphoneStatus: (() -> AVAuthorizationStatus)? = nil,
        notificationStatus: @escaping () async -> AccessStatus = AccessStatus.currentNotifications
    ) {
        self.device = device
        self.microphoneStatus = microphoneStatus ?? { device.authorizationStatus(for: .audio) }
        self.notificationStatus = notificationStatus
    }

    func refresh(demo: Bool, live: Bool) async {
        let id = UUID()
        refreshID = id
        if demo || !live {
            liveSession = nil
            requestingMicrophone = false
            requestingNotifications = false
            audioTestID = nil
            audio = .unknown
            folders = [:]
        } else if liveSession == nil {
            liveSession = id
        }
        if demo {
            microphone = .allowed
            notifications = .unrequested
            return
        }
        guard live else {
            microphone = .unavailable
            notifications = .unavailable
            return
        }
        // Returning to the app can refresh permissions before the system prompt finishes.
        if !requestingMicrophone { microphone = .microphone(microphoneStatus()) }
        guard !requestingNotifications else { return }
        let result = await notificationStatus()
        guard refreshID == id, !requestingNotifications else { return }
        notifications = result
    }

    func requestMicrophoneAccess() async {
        await requestMicrophone { _ = await device.requestAccess(for: .audio) }
    }

    func requestMicrophone(prompt: () async -> Void) async {
        guard let session = liveSession, microphone == .unrequested else { return }
        requestingMicrophone = true
        microphone = .checking
        if microphoneStatus() == .notDetermined { await prompt() }
        guard liveSession == session else { return }
        requestingMicrophone = false
        await refresh(demo: false, live: true)
    }

    func requestNotifications(prompt: () async -> Void = { await SedaNotifications.requestAuthorization() }) async {
        guard let session = liveSession, notifications == .unrequested else { return }
        requestingNotifications = true
        notifications = .checking
        await prompt()
        guard liveSession == session else { return }
        requestingNotifications = false
        await refresh(demo: false, live: true)
    }

    func check(
        _ folder: PermissionFolder,
        probe: (PermissionFolder) async -> AccessStatus = { target in
            await Task.detached { target.check() }.value
        }
    ) async {
        // A second click can arrive before SwiftUI disables the button.
        guard let session = liveSession, folders[folder.id] != .checking else { return }
        folders[folder.id] = .checking
        let result = await probe(folder)
        guard liveSession == session else { return }
        folders[folder.id] = result
    }

    func beginAudioTest() {
        guard liveSession != nil, !testingAudio else { return }
        audio = .checking
        audioTestID = UUID()
    }

    func runSystemAudioTest(recording: Bool, tapType: any PermissionAudioTap.Type = CoreAudioTapCapture.self) async {
        await runAudioTest(recording: recording) { await SystemAudioCheck.run(tap: tapType.init()) }
    }

    func runAudioTest(recording: Bool, probe: () async -> AccessStatus) async {
        guard let id = audioTestID else { return }
        let result: AccessStatus = recording || Task.isCancelled ? .unknown : await probe()
        // A recording may have interrupted this probe and a new test may already be running.
        guard audioTestID == id else { return }
        audio = Task.isCancelled ? .unknown : result
        audioTestID = nil
    }

    func audioHint(recording: Bool) -> String {
        if recording { return "Finish the recording before testing." }
        if audio == .silent || audio == .failed {
            return "Check System Audio Recording in System Settings, then test while sound is playing."
        }
        return "Play audio in another app, then run the 3-second test. Nothing is saved."
    }
}
