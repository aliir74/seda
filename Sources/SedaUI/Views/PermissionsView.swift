import AppKit
import AVFoundation
import SedaCore
import SwiftUI
import UserNotifications

struct PermissionsView: View {
    let appState: AppState
    @State private var microphone: AccessStatus = .checking
    @State private var notifications: AccessStatus = .checking
    @State private var audio: AccessStatus = .unknown
    @State private var folders: [String: AccessStatus] = [:]
    @State private var testingAudio = false

    private var isLive: Bool { !appState.isDemoMode && SedaNotifications.isRunningInsideAppBundle }

    var body: some View {
        Form {
            Section("Recording and alerts") {
                row("Microphone", "Your side of the call", icon: "mic", status: microphone,
                    pane: "com.apple.preference.security?Privacy_Microphone",
                    action: microphone == .unrequested ? "Request" : nil) {
                    microphone = .checking
                    Task {
                        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                            _ = await AVCaptureDevice.requestAccess(for: .audio)
                        }
                        await refresh()
                    }
                }
                row("System audio", audioHint,
                    icon: "waveform", status: audio, pane: "com.apple.preference.security?Privacy_ScreenCapture",
                    action: "Test", disabled: appState.isRecording) {
                    audio = .checking
                    testingAudio = true
                }
                row("Notifications", "Call reminders and meeting updates", icon: "bell", status: notifications,
                    pane: "com.apple.Notifications-Settings.extension?id=" + (Bundle.main.bundleIdentifier ?? ""),
                    action: notifications == .unrequested ? "Request" : nil) {
                    notifications = .checking
                    Task {
                        await SedaNotifications.requestAuthorization()
                        await refresh()
                    }
                }
            }

            Section("Folder access") {
                let targets = PermissionFolder.configured(in: appState.config)
                if targets.isEmpty {
                    Text("Choose an output folder in Vault & Routing.")
                        .foregroundStyle(SedaTheme.textSecondary)
                }
                ForEach(targets) { folder in
                    row(folder.name, (folder.id as NSString).abbreviatingWithTildeInPath,
                        icon: "folder", status: folders[folder.id] ?? .unknown,
                        pane: "com.apple.preference.security?Privacy_FilesAndFolders", action: "Check") {
                        folders[folder.id] = .checking
                        Task {
                            let result = await Task.detached { folder.check() }.value
                            folders[folder.id] = result
                        }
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
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
        .task(id: testingAudio && !appState.isRecording) {
            guard testingAudio else { return }
            defer { testingAudio = false }
            audio = appState.isRecording ? .unknown : await SystemAudioCheck.run()
        }
    }

    private var audioHint: String {
        if appState.isRecording { return "Finish the recording before testing." }
        if audio == .silent || audio == .failed {
            return "Check System Audio Recording in System Settings, then test while sound is playing."
        }
        return "Play audio in another app, then run the 3-second test. Nothing is saved."
    }

    private func refresh() async {
        if appState.isDemoMode {
            microphone = .allowed
            notifications = .unrequested
            return
        }
        guard isLive else {
            microphone = .unavailable
            notifications = .unavailable
            return
        }
        microphone = .microphone(AVCaptureDevice.authorizationStatus(for: .audio))
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notifications = .notifications(
            settings.authorizationStatus,
            showsAlerts: settings.alertSetting != .disabled && settings.alertStyle != .none
        )
    }

    private func row(_ name: String, _ detail: String, icon: String, status: AccessStatus,
                     pane: String, action: String?, disabled: Bool = false,
                     perform: @escaping () -> Void) -> some View {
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

private extension AccessStatus {
    var color: Color {
        switch self {
        case .allowed, .detected: SedaTheme.mintText
        case .denied, .inaccessible, .restricted, .failed: SedaTheme.dangerText
        case .missing, .silent, .quiet: SedaTheme.amberText
        default: SedaTheme.textSecondary
        }
    }
}
