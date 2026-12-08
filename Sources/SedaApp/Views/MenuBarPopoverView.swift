import SedaCore
import SwiftUI

struct MenuBarPopoverView: View {
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if appState.isRecording {
                recordingBanner
            } else if let bundleId = appState.adHocPromptBundleId {
                adHocPromptBanner(bundleId: bundleId)
            } else {
                idleHeader
            }

            Divider()

            Text("RECENT")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

            if appState.meetings.isEmpty {
                Text("No recordings yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 4) {
                    ForEach(appState.meetings.prefix(4)) { meeting in
                        Button {
                            appState.selectedMeetingId = meeting.id
                            appState.activateAppForWindow()
                            openWindow(id: "review")
                        } label: {
                            recentRow(meeting)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let msg = appState.statusBannerMessage {
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }

            Divider()

            HStack {
                Button("Open Window") {
                    appState.activateAppForWindow()
                    openWindow(id: "review")
                }
                .controlSize(.small)

                Spacer()

                Button {
                    appState.activateAppForWindow()
                    openSettings()
                } label: {
                    Label("Settings", systemImage: "gearshape")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(width: 280)
    }

    private var recordingBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle()
                    .fill(.red)
                    .frame(width: 8, height: 8)
                Text(appState.activeMeetingTitle ?? "Recording")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text(formatDuration(appState.levelSnapshot.durationSeconds))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("Stop") {
                    appState.stopRecording()
                }
                .controlSize(.small)
                .tint(.red)
            }
            if appState.levelSnapshot.possibleSystemAudioPermissionDenied {
                Text("System audio silent — check System Audio Recording permission.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(8)
        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.red.opacity(0.45), lineWidth: 1)
        )
    }

    private func adHocPromptBanner(bundleId: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Ad-hoc call detected")
                .font(.subheadline.weight(.semibold))
            Text(bundleId)
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack {
                Button("Record") {
                    appState.acceptAdHocPrompt()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button("Ignore") {
                    appState.dismissAdHocPrompt()
                }
                .controlSize(.small)
            }
        }
        .padding(8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private var idleHeader: some View {
        HStack {
            Button {
                appState.startManualRecording(event: appState.nextUpcomingEvent)
            } label: {
                Label("Record", systemImage: "record.circle")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Spacer()

            if let next = appState.nextUpcomingEvent {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(next.title)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Text(next.startDate, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Idle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func recentRow(_ meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(meeting.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer()
                statusTag(for: meeting)
            }
            HStack(spacing: 4) {
                Text(meeting.calendarEvent?.calendarName ?? "Ad-hoc")
                Text("·")
                Text("\(max(1, Int((meeting.durationSeconds / 60).rounded())))m")
                if !meeting.speakerMappings.isEmpty {
                    Text("·")
                    Text("\(meeting.speakerMappings.count) speakers")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            appState.selectedMeetingId == meeting.id ? Color.secondary.opacity(0.14) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
    }

    @ViewBuilder
    private func statusTag(for meeting: MeetingRecord) -> some View {
        switch meeting.status {
        case .recording:
            badge("REC", color: .red)
        case .transcribing:
            badge("Transcribing", color: .blue)
        case .needsReview:
            badge("\(meeting.unconfirmedSpeakerCount) guess", color: .orange)
        case .synced:
            badge("Synced", color: .green)
        case .failed:
            badge("Failed", color: .red)
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .overlay(Capsule().stroke(color.opacity(0.6), lineWidth: 1))
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
