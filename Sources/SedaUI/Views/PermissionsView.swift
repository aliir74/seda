import AVFoundation
import AppKit
import SedaCore
import SwiftUI

struct PermissionsView: View {
    let appState: AppState
    @State private var checks: PermissionChecks
    private let center: NotificationCenter

    init(appState: AppState, checks: PermissionChecks = PermissionChecks(), center: NotificationCenter = .default) {
        self.appState = appState
        _checks = State(initialValue: checks)
        self.center = center
    }

    private var isLive: Bool { !appState.isDemoMode && SedaNotifications.isRunningInsideAppBundle }

    var body: some View {
        Form {
            Section("Recording and alerts") {
                row(
                    "Microphone", "Your side of the call", icon: "mic", status: checks.microphone,
                    pane: "com.apple.preference.security?Privacy_Microphone",
                    action: checks.microphone == .unrequested ? "Request" : nil
                ) {
                    Task { await checks.requestMicrophone() }
                }
                row(
                    "System audio", checks.audioHint(recording: appState.isRecording),
                    icon: "waveform", status: checks.audio, pane: "com.apple.preference.security?Privacy_ScreenCapture",
                    action: "Test", disabled: appState.isRecording
                ) {
                    checks.beginAudioTest()
                }
                row(
                    "Notifications", "Call reminders and meeting updates", icon: "bell", status: checks.notifications,
                    pane: "com.apple.Notifications-Settings.extension?id=" + (Bundle.main.bundleIdentifier ?? ""),
                    action: checks.notifications == .unrequested ? "Request" : nil
                ) {
                    Task { await checks.requestNotifications() }
                }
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
                        pane: "com.apple.preference.security?Privacy_FilesAndFolders", action: "Check"
                    ) {
                        Task { await checks.check(folder) }
                    }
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
        .task(id: checks.testingAudio && !appState.isRecording) {
            await checks.runAudioTest(recording: appState.isRecording)
        }
    }

    private func refresh() async {
        await checks.refresh(demo: appState.isDemoMode, live: isLive)
    }

    private func row(
        _ name: String, _ detail: String, icon: String, status: AccessStatus,
        pane: String, action: String?, disabled: Bool = false,
        perform: @escaping () -> Void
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
                Button(action, action: perform)
                    .accessibilityLabel(action + " " + name)
                    .disabled(!isLive || status == .checking || disabled)
            }
            Button {
                if let url = URL(string: "x-apple.systempreferences:" + pane) { NSWorkspace.shared.open(url) }
            } label: {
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
