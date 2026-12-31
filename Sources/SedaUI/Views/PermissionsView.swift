import AVFoundation
import AppKit
import SedaCore
import SwiftUI

enum PermissionAction {
    case microphone, audio, notifications
    case folder(PermissionFolder)

    func pane(bundleID: String) -> String {
        switch self {
        case .microphone: "com.apple.preference.security?Privacy_Microphone"
        case .audio: "com.apple.preference.security?Privacy_ScreenCapture"
        case .notifications: "com.apple.Notifications-Settings.extension?id=" + bundleID
        case .folder: "com.apple.preference.security?Privacy_FilesAndFolders"
        }
    }

    @MainActor func settings(live: Bool, bundleID: String, open: @escaping (URL) -> Bool) -> () -> Void {
        {
            guard live, let url = URL(string: "x-apple.systempreferences:" + pane(bundleID: bundleID)) else { return }
            _ = open(url)
        }
    }

    func isEnabled(live: Bool, status: AccessStatus, recording: Bool) -> Bool {
        guard live, status != .checking else { return false }
        if case .audio = self { return !recording }
        return true
    }

    @MainActor func buttonAction(in state: AppState, checks: PermissionChecks) -> () -> Void {
        { Task { await perform(in: state, checks: checks) } }
    }

    @MainActor func perform(in state: AppState, checks: PermissionChecks) async {
        guard !state.isDemoMode else { return }
        switch self {
        case .microphone: await checks.requestMicrophoneAccess()
        case .notifications: await checks.requestNotifications()
        case .audio:
            if !state.isRecording { checks.beginAudioTest() }
        case .folder(let folder):
            // Opening a directory can prompt. Ignore queued clicks for removed routes.
            guard PermissionFolder.configured(in: state.config).contains(where: { $0.id == folder.id }) else { return }
            await checks.check(folder)
        }
    }
}

struct PermissionsView: View {
    let appState: AppState
    @State private var checks: PermissionChecks
    private let center: NotificationCenter

    init(appState: AppState, checks: PermissionChecks = PermissionChecks(), center: NotificationCenter = .default) {
        self.appState = appState
        _checks = State(initialValue: checks)
        self.center = center
    }

    static func shouldTestAudio(testing: Bool, recording: Bool) -> Bool {
        testing && !recording
    }

    private var isLive: Bool { !appState.isDemoMode && SedaNotifications.isRunningInsideAppBundle }

    var body: some View {
        Form {
            Section("Recording and alerts") {
                row(
                    "Microphone", "Your side of the call", icon: "mic", status: checks.microphone,
                    permission: .microphone,
                    action: checks.microphone == .unrequested ? "Request" : nil
                )
                row(
                    "System audio", checks.audioHint(recording: appState.isRecording),
                    icon: "waveform", status: checks.audio, permission: .audio,
                    action: "Test"
                )
                row(
                    "Notifications", "Call reminders and meeting updates", icon: "bell", status: checks.notifications,
                    permission: .notifications,
                    action: checks.notifications == .unrequested ? "Request" : nil
                )
            }

            Section("Folder access") {
                let targets = PermissionFolder.configured(in: appState.config)
                if targets.isEmpty {
                    Text("Choose an output folder in Vault & Routing.")
                        .foregroundStyle(SedaTheme.textSecondary)
                }
                ForEach(targets) { folder in
                    row(
                        folder.name, (folder.id as NSString).abbreviatingWithTildeInPath,
                        icon: "folder", status: checks.folders[folder.id] ?? .unknown,
                        permission: .folder(folder), action: "Check"
                    )
                }
                if !targets.isEmpty {
                    Text("Check opens the folder to request access and verify it’s writable. It creates no files.")
                        .font(.caption)
                        .foregroundStyle(SedaTheme.textSecondary)
                }
            }
        }
        .formStyle(.grouped)
        .foregroundStyle(SedaTheme.textPrimary)
        .padding(.horizontal)
        .task { await refresh() }
        .onReceive(center.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
        .task(id: Self.shouldTestAudio(testing: checks.testingAudio, recording: appState.isRecording)) {
            await checks.runSystemAudioTest(recording: appState.isRecording)
        }
    }

    private func refresh() async {
        await checks.refresh(demo: appState.isDemoMode, live: isLive)
    }

    private func row(
        _ name: String, _ detail: String, icon: String, status: AccessStatus,
        permission: PermissionAction, action: String?
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(SedaTheme.indigoText)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).fontWeight(.medium)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(SedaTheme.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(detail)
            }
            Spacer(minLength: 4)
            Text(status.rawValue)
                .foregroundStyle(status.color)
                .font(.callout)
                .fixedSize()
            if let action {
                Button(action, action: permission.buttonAction(in: appState, checks: checks))
                    .accessibilityLabel(action + " " + name)
                    .disabled(!permission.isEnabled(live: isLive, status: status, recording: appState.isRecording))
            }
            Button(
                action: permission.settings(
                    live: isLive, bundleID: Bundle.main.bundleIdentifier ?? "", open: NSWorkspace.shared.open)
            ) {
                Label("Settings", systemImage: "arrow.up.forward.square")
            }
            .accessibilityLabel("Open System Settings for " + name)
            .help("Open System Settings for " + name)
            .disabled(!isLive)
        }
        .controlSize(.small)
    }
}

extension AccessStatus {
    var color: Color {
        switch self {
        case .allowed, .detected: SedaTheme.mintText
        case .denied, .inaccessible, .restricted, .failed: SedaTheme.dangerText
        case .missing, .silent, .quiet: SedaTheme.amberText
        default: SedaTheme.textSecondary
        }
    }
}
