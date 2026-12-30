import SedaCore
import SwiftUI

public struct MenuBarPopoverView: View {
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if appState.isRecording {
                recordingBanner
            } else if let prompt = recordingPrompt {
                recordingPromptBanner(
                    title: prompt.title, detail: prompt.detail, skipLabel: prompt.skipLabel,
                    accept: prompt.accept, skip: prompt.skip)
            } else {
                idleHeader
            }

            Rectangle()
                .fill(SedaTheme.hairline)
                .frame(height: 1)

            Text("RECENT")
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(SedaTheme.textMuted)

            if appState.meetings.isEmpty {
                Text("No recordings yet.")
                    .font(.caption)
                    .foregroundStyle(SedaTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 4) {
                    ForEach(appState.meetings.prefix(4)) { meeting in
                        Button(action: windows.inspector(meeting.id)) {
                            recentRow(meeting)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let msg = appState.statusBannerMessage {
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(SedaTheme.amber)
                    .lineLimit(2)
            }

            Rectangle()
                .fill(SedaTheme.hairline)
                .frame(height: 1)

            HStack {
                Button(action: windows.inspector()) {
                    Label("Open Inspector", systemImage: "macwindow")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(SedaTheme.textPrimary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            SedaTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(SedaTheme.hairline, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)

                Spacer()

                Button(action: windows.settings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13))
                        .foregroundStyle(SedaTheme.textSecondary)
                        .padding(6)
                        .background(SedaTheme.surfaceElevated, in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(width: 296)
        .background(SedaTheme.popoverBackground)
        .foregroundStyle(SedaTheme.textPrimary)
    }

    @MainActor
    struct WindowActions {
        let state: AppState
        let activate: () -> Void
        let open: (String) -> Void
        let showSettings: () -> Void

        func inspector(_ id: UUID? = nil) -> () -> Void {
            {
                if let id {
                    guard state.meetings.contains(where: { $0.id == id }) else { return }
                    state.selectedMeetingId = id
                }
                activate()
                open("review")
            }
        }

        func settings() {
            activate()
            showSettings()
        }
    }

    private var windows: WindowActions {
        WindowActions(
            state: appState, activate: appState.activateAppForWindow,
            open: { openWindow(id: $0) }, showSettings: { openSettings() })
    }

    private var recordingBanner: some View {
        let controls = RecordingControls(appState)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(SedaTheme.pink)
                    .frame(width: 8, height: 8)
                    .shadow(color: SedaTheme.pink.opacity(0.8), radius: 4)
                Text(appState.activeMeetingTitle ?? "Recording")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SedaTheme.textPrimary)
                    .lineLimit(1)
                Spacer()
                Text(formatDuration(appState.levelSnapshot.durationSeconds))
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(SedaTheme.textSecondary)
                Button(appState.isPaused ? "Resume" : "Pause", action: controls.pauseOrResume)
                    .controlSize(.small)
                Button(action: controls.stop) {
                    Text("Stop")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SedaTheme.onAccent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(SedaTheme.pink, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            if appState.levelSnapshot.possibleSystemAudioPermissionDenied {
                Text("System audio silent — check System Audio Recording permission.")
                    .font(.caption2)
                    .foregroundStyle(SedaTheme.amber)
            }
        }
        .padding(10)
        .background(SedaTheme.pink.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(SedaTheme.pink.opacity(0.42), lineWidth: 1)
        )
    }

    struct RecordingPrompt {
        let title: String
        let detail: String
        let skipLabel: String
        let accept: @MainActor () -> Void
        let skip: @MainActor () -> Void
    }

    // A button can outlive its banner, even when the next call uses the same app.
    var recordingPrompt: RecordingPrompt? {
        let state = appState
        if let event = state.scheduledPromptEvent {
            return RecordingPrompt(
                title: "Meeting starting", detail: event.title, skipLabel: "Don't record",
                accept: { state.acceptScheduledPrompt(eventId: event.eventId) },
                skip: { state.declineScheduledPrompt(eventId: event.eventId) })
        }
        guard let bundle = state.adHocPromptBundleId, let id = state.adHocPromptID else { return nil }
        return RecordingPrompt(
            title: "Ad-hoc call detected", detail: bundle, skipLabel: "Ignore",
            accept: { if state.adHocPromptID == id { state.acceptAdHocPrompt() } },
            skip: { if state.adHocPromptID == id { state.dismissAdHocPrompt() } })
    }

    /// "Record this?" banner, shared by the scheduled-meeting and ad-hoc call prompts.
    private func recordingPromptBanner(
        title: String,
        detail: String,
        skipLabel: String,
        accept: @escaping () -> Void,
        skip: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(SedaTheme.textPrimary)
            Text(detail)
                .font(.caption2)
                .foregroundStyle(SedaTheme.textSecondary)
                .lineLimit(2)
            HStack(spacing: 8) {
                Button(action: accept) {
                    Text("Record")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(SedaTheme.onAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(SedaTheme.indigo, in: Capsule())
                }
                .buttonStyle(.plain)

                Button(skipLabel, action: skip)
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(SedaTheme.textSecondary)
            }
        }
        .padding(10)
        .background(SedaTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(SedaTheme.amber.opacity(0.35), lineWidth: 1)
        )
    }

    // A delayed click must not attach a different event or dismiss a newer prompt.
    func recordAction(for displayed: CalendarEventContext?, now: @escaping () -> Date = Date.init) -> () -> Void {
        let state = appState
        return {
            guard state.nextUpcomingEvent(at: now()) == displayed,
                state.scheduledPromptEvent == nil, state.adHocPromptID == nil
            else { return }
            state.startManualRecording(event: displayed)
        }
    }

    // Time passing does not change the cached calendar. Refresh even when offline.
    func headerDates(from now: Date) -> [Date] {
        [now] + Set(appState.upcomingEvents.map(\.endDate).filter { $0 > now }).sorted()
    }

    private var idleHeader: some View {
        TimelineView(.explicit(headerDates(from: Date()))) { context in
            idleHeader(for: appState.nextUpcomingEvent(at: max(context.date, Date())))
        }
    }

    private func idleHeader(for next: CalendarEventContext?) -> some View {
        HStack {
            Button(action: recordAction(for: next)) {
                Label("Record", systemImage: "record.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SedaTheme.onAccent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(SedaTheme.indigo, in: Capsule())
            }
            .buttonStyle(.plain)

            Spacer()

            if let next {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(next.title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(SedaTheme.textPrimary)
                        .lineLimit(1)
                    Text(next.startDate, style: .time)
                        .font(.caption2)
                        .foregroundStyle(SedaTheme.textSecondary)
                }
            } else {
                Text("Ready")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(SedaTheme.textSecondary)
            }
        }
    }

    private func recentRow(_ meeting: MeetingRecord) -> some View {
        let isSelected = appState.selectedMeetingId == meeting.id
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(meeting.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(SedaTheme.textPrimary)
                    .lineLimit(1)
                Spacer()
                statusTag(for: meeting)
            }
            HStack(spacing: 5) {
                Text(meeting.calendarEvent?.calendarName ?? "Ad-hoc")
                Text("·")
                Text("\(max(1, Int((meeting.durationSeconds / 60).rounded())))m")
                if !meeting.speakerMappings.isEmpty {
                    Text("·")
                    Text("\(meeting.speakerGroups.count) speakers")
                }
            }
            .font(.system(size: 11.5))
            .foregroundStyle(SedaTheme.textSecondary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            isSelected ? SedaTheme.indigo.opacity(0.16) : SedaTheme.surfaceElevated,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    @ViewBuilder
    private func statusTag(for meeting: MeetingRecord) -> some View {
        switch meeting.status {
        case .recording:
            badge("REC", color: SedaTheme.pinkText, fill: SedaTheme.pink)
        case .transcribing:
            badge("Transcribing", color: SedaTheme.indigoText, fill: SedaTheme.indigo)
        case .needsReview:
            badge("\(meeting.unconfirmedSpeakerCount) guess", color: SedaTheme.amberText, fill: SedaTheme.amber)
        case .synced:
            badge("Synced", color: SedaTheme.mintText, fill: SedaTheme.mint)
        case .failed:
            badge("Failed", color: SedaTheme.pinkText, fill: SedaTheme.pink)
        }
    }

    private func badge(_ text: String, color: Color, fill: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(fill.opacity(0.22), in: Capsule())
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
