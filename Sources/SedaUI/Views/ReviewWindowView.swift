import SedaCore
import SwiftUI

public struct ReviewWindowView: View {
    @Bindable var appState: AppState
    @State private var searchText: String = ""
    @State private var audioPlayer = AudioPlayerController()
    @State private var rename = SpeakerRename()
    @State private var showSummary: Bool = true

    public init(appState: AppState, initialSearchText: String = "") {
        self.init(appState: appState, initialSearchText: initialSearchText, showSummary: true)
    }

    init(appState: AppState, initialSearchText: String, showSummary: Bool) {
        _showSummary = State(initialValue: showSummary)
        self.appState = appState
        _searchText = State(initialValue: initialSearchText)
    }

    // Resolve the row again at click time. The exporter can move files while
    // the Inspector is open, and a queued action may outlive the selection.
    @MainActor struct Actions {
        let state: AppState
        let id: UUID

        private var current: MeetingRecord? {
            guard let meeting = state.selectedMeeting, meeting.id == id else { return nil }
            return meeting
        }

        func select() {
            guard state.meetings.contains(where: { $0.id == id }) else { return }
            state.selectedMeetingId = id
        }

        func openNote(workspace: any MeetingNoteWorkspace = NSWorkspace.shared) -> () -> Void {
            {
                guard let meeting = current, meeting.markdownPath != nil else { return }
                state.openInObsidian(meeting, workspace: workspace)
            }
        }

        func retranscribe(using start: @escaping (UUID) -> Void) -> () -> Void {
            {
                guard !state.isDemoMode, current?.audioPath != nil else { return }
                start(id)
            }
        }

        func rename(_ speaker: String, editor: Binding<SpeakerRename>) -> () -> Void {
            {
                guard let meeting = current,
                    let mapping = meeting.speakerMappings.first(where: { $0.speakerId == speaker })
                else { return }
                editor.wrappedValue = SpeakerRename(meeting: meeting, mapping: mapping)
            }
        }

        func toggleSummary(_ visible: Binding<Bool>) -> () -> Void {
            {
                guard current?.summaryMarkdown?.isEmpty == false else { return }
                withAnimation(.easeInOut(duration: 0.16)) { visible.wrappedValue.toggle() }
            }
        }
    }

    static func filter(_ meetings: [MeetingRecord], searchText: String) -> [MeetingRecord] {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return meetings
        }
        let q = searchText.lowercased()
        return meetings.filter { m in
            m.title.lowercased().contains(q)
                || (m.calendarEvent?.calendarName.lowercased().contains(q) ?? false)
                || m.resolvedSpeakerNames.contains { $0.lowercased().contains(q) }
        }
    }

    public var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle()
                .fill(SedaTheme.hairline)
                .frame(width: 1)
            detailArea
        }
        .background(SedaTheme.windowBackground)
        .frame(minWidth: 820, minHeight: 560)
        .onChange(of: appState.selectedMeeting?.id) { _, _ in
            rename = SpeakerRename()
        }
        .onDisappear {
            audioPlayer.stop()
            appState.restoreAccessoryPolicyIfNoWindows()
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Room for unified macOS traffic lights + subtle brand header
            HStack(spacing: 6) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(SedaTheme.indigoText)
                Text("Seda")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(SedaTheme.textPrimary)
                Spacer()
                Text("\(appState.meetings.count)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(SedaTheme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(SedaTheme.chipFill, in: Capsule())
            }
            .padding(.top, 36)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            // Search pill
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(SedaTheme.textSecondary)
                TextField("Search meetings or speakers", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(SedaTheme.textPrimary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(SedaTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(SedaTheme.hairline, lineWidth: 1)
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(Self.filter(appState.meetings, searchText: searchText)) { meeting in
                        let isSelected = appState.selectedMeetingId == meeting.id
                        Button(action: Actions(state: appState, id: meeting.id).select) {
                            sidebarRow(meeting, isSelected: isSelected)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
        }
        .frame(width: 248)
        .background(VisualEffectBackground(material: .sidebar, blendingMode: .behindWindow))
    }

    private func sidebarRow(_ meeting: MeetingRecord, isSelected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 6) {
                Text(meeting.title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(SedaTheme.textPrimary.opacity(isSelected ? 1.0 : 0.86))
                    .lineLimit(1)
                Spacer(minLength: 4)
                statusIndicator(meeting)
            }

            HStack(spacing: 5) {
                if let cal = meeting.calendarEvent?.calendarName {
                    let isWork = cal == "OVOU"
                    Text(cal)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isWork ? SedaTheme.indigoText : SedaTheme.mintText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background((isWork ? SedaTheme.indigo : SedaTheme.mint).opacity(0.24), in: Capsule())
                }
                Text(meeting.startedAt, format: .dateTime.month(.abbreviated).day())
                Text("·")
                Text("\(max(1, MeetingTime.roundedMinutes(meeting.durationSeconds)))m")
            }
            .font(.system(size: 11.5))
            .foregroundStyle(SedaTheme.textSecondary)
            .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isSelected ? SedaTheme.indigo.opacity(0.18) : Color.clear,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(isSelected ? SedaTheme.indigo.opacity(0.42) : Color.clear, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func statusIndicator(_ meeting: MeetingRecord) -> some View {
        switch meeting.status {
        case .needsReview:
            Text("\(meeting.unconfirmedSpeakerCount) guess")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(SedaTheme.amberText)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 2)
                .background(SedaTheme.amber.opacity(0.22), in: Capsule())
        case .synced:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(SedaTheme.mintText)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(SedaTheme.dangerText)
        case .recording:
            Circle().fill(SedaTheme.dangerText).frame(width: 7, height: 7)
        case .transcribing:
            ProgressView().controlSize(.mini)
        }
    }

    private var detailArea: some View {
        Group {
            if let meeting = appState.selectedMeeting {
                detailPane(meeting)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "waveform")
                        .font(.system(size: 36, weight: .ultraLight))
                        .foregroundStyle(SedaTheme.textMuted)
                    Text("No Meeting Selected")
                        .font(.headline)
                    Text("Record from the menu bar or connect Google Calendar in Settings.")
                        .font(.subheadline)
                        .foregroundStyle(SedaTheme.textSecondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private struct PlaybackSource: Equatable {
        let id: UUID
        let path: String?
        let status: RecordingStatus
    }

    static func scrubber(for meeting: MeetingRecord, player: AudioPlayerController) -> some View {
        // The recording can finish at its staging path before the exporter moves it.
        let source = PlaybackSource(id: meeting.id, path: meeting.audioPath, status: meeting.status)
        return AudioScrubberView(player: player, seed: meeting.id)
            .onChange(of: source, initial: true) { _, current in
                player.load(audioPath: current.path, fallbackDuration: meeting.durationSeconds, meetingID: current.id)
            }
    }

    private func detailPane(_ meeting: MeetingRecord) -> some View {
        let actions = Actions(state: appState, id: meeting.id)
        return VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(meeting.title)
                        .font(.system(size: 20, weight: .semibold, design: .default))
                        .tracking(-0.3)

                    HStack(spacing: 6) {
                        Text(meeting.startedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                        Text("·")
                        Text("\(max(1, MeetingTime.roundedMinutes(meeting.durationSeconds))) min")
                        if let engine = meeting.transcript?.engineName {
                            Text("·")
                            Text(engine)
                        }
                        if let cal = meeting.calendarEvent?.calendarName {
                            Text("·")
                            Text(cal)
                        }
                    }
                    .font(.system(size: 12.5))
                    .foregroundStyle(SedaTheme.textSecondary)
                }

                Spacer()

                HStack(spacing: 8) {
                    Button(action: actions.retranscribe(using: appState.retranscribe(meetingId:))) {
                        Label("Re-transcribe", systemImage: "arrow.clockwise")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(SedaTheme.textPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                SedaTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(SedaTheme.hairline, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .opacity((meeting.audioPath == nil || appState.isDemoMode) ? 0.72 : 1)
                    .disabled(meeting.audioPath == nil || appState.isDemoMode)

                    Button(action: actions.openNote()) {
                        Label("Obsidian", systemImage: "arrow.up.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(SedaTheme.onAccent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(SedaTheme.indigo, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .opacity(meeting.markdownPath == nil ? 0.82 : 1)
                    .disabled(meeting.markdownPath == nil)
                }
            }
            .padding(.top, 10)

            // Waveform Scrubber
            Self.scrubber(for: meeting, player: audioPlayer)

            // Non-fatal processing problems (silent mic, failed speaker naming)
            if let notices = meeting.notices, !notices.isEmpty {
                noticesBanner(notices)
            }

            if let message = appState.speakerEditMessages[meeting.id] {
                noticesBanner([message])
            }

            // Speaker Chips Bar
            if !meeting.speakerMappings.isEmpty {
                speakerChipsBar(meeting)
            }

            // Modern AI Summary Card
            if let summary = meeting.summaryMarkdown, !summary.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Button(action: actions.toggleSummary($showSummary)) {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(SedaTheme.indigoText)
                            Text("Summary")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(SedaTheme.textPrimary)
                            Spacer()
                            Image(systemName: showSummary ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(SedaTheme.textSecondary)
                        }
                    }
                    .buttonStyle(.plain)

                    if showSummary {
                        Text(Self.attributedSummary(summary))
                            .font(.system(size: 13))
                            .lineSpacing(4)
                            .foregroundStyle(SedaTheme.textPrimary.opacity(0.92))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .background(SedaTheme.indigo.opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(SedaTheme.indigoText.opacity(0.35), lineWidth: 1)
                )
            }

            // Bilingual Transcript
            ScrollView {
                TranscriptView(
                    meeting: meeting,
                    onSeek: AudioPlayerController.Controls(player: audioPlayer, meetingID: meeting.id).seek
                )
                .padding(.bottom, 20)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    private func speakerChipsBar(_ meeting: MeetingRecord) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                Text("SPEAKERS")
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(SedaTheme.textMuted)
                    .padding(.trailing, 2)

                ForEach(meeting.speakerGroups) { group in
                    speakerChip(group: group, meeting: meeting)
                }
            }
        }
    }

    func noticesBanner(_ notices: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(notices, id: \.self) { notice in
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(SedaTheme.amberText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(SedaTheme.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func speakerChip(group: SpeakerGroup, meeting: MeetingRecord) -> some View {
        let mapping = group.primary
        let isLocal = group.isLocal
        let isGuess = group.needsConfirmation
        let color = SedaTheme.speakerColor(for: mapping.speakerId, needsConfirmation: isGuess)
        let label: String = {
            if isLocal { return "\(group.displayName) · Mic" }
            if isGuess {
                let pct = Int((group.confidence * 100).rounded())
                return "\(group.displayName)? \(pct)%"
            }
            return group.displayName
        }()

        return Button(action: Actions(state: appState, id: meeting.id).rename(mapping.speakerId, editor: $rename)) {
            HStack(spacing: 6) {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isGuess ? SedaTheme.amberText : SedaTheme.textPrimary)
                if isGuess {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(SedaTheme.amberText)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                isGuess ? SedaTheme.amber.opacity(0.18) : SedaTheme.surfaceElevated,
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    isGuess ? SedaTheme.amberText.opacity(0.8) : SedaTheme.hairline,
                    style: StrokeStyle(lineWidth: 1, dash: isGuess ? [4, 2] : [])
                )
            )
        }
        .buttonStyle(.plain)
        .popover(
            isPresented: SpeakerRename.presentation($rename, meeting: meeting, mapping: mapping),
            content: speakerRenamePopover(mapping: mapping, meeting: meeting))
    }

    func speakerRenamePopover(mapping: SpeakerMapping, meeting: MeetingRecord) -> () -> some View {
        let content = { renameForm(mapping: mapping, meeting: meeting) }
        return content
    }

    private func renameForm(mapping: SpeakerMapping, meeting: MeetingRecord) -> some View {
        let editor = SpeakerRename.editor($rename, meeting: meeting, mapping: mapping)
        let groupIds = meeting.speakerIdsInGroup(of: mapping.speakerId)
        let reason = meeting.speakerGroups.first { $0.speakerIds.contains(mapping.speakerId) }?.reason ?? mapping.reason
        return VStack(alignment: .leading, spacing: 8) {
            Text("Assign Speaker (\(groupIds.joined(separator: ", ")))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(SedaTheme.textSecondary)

            Text("Pick a name already used by another speaker to merge them.")
                .font(.caption2)
                .foregroundStyle(SedaTheme.textSecondary)

            if let reason, !reason.isEmpty {
                Text("Hint: \(reason)")
                    .font(.caption2)
                    .foregroundStyle(SedaTheme.textSecondary)
            }

            if groupIds.count > 1 {
                Picker("Apply to", selection: editor.partId) {
                    Text("All \(groupIds.count) parts").tag(String?.none)
                    ForEach(groupIds, id: \.self) { spkId in
                        Text(Self.partLabel(spkId, meeting: meeting)).tag(String?.some(spkId))
                    }
                }
                .pickerStyle(.menu)
                .font(.caption)
                .foregroundStyle(SedaTheme.textPrimary)
            }

            if let attendees = meeting.calendarEvent?.attendees, !attendees.isEmpty {
                ForEach(attendees) { attendee in
                    Button(action: SpeakerRename.saveAction(editor, in: appState, name: attendee.bestName)) {
                        HStack {
                            Text(attendee.bestName)
                            Spacer()
                            if attendee.bestName == mapping.displayName {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(SedaTheme.indigo)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 2)
                }
                Divider()
            }

            HStack {
                TextField("Custom name", text: editor.name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(SpeakerRename.saveAction(editor, in: appState))
                Button("Save", action: SpeakerRename.saveAction(editor, in: appState))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 240)
    }

    // Speaker IDs repeat across meetings. Keep the edit tied to the meeting that opened it.
    struct SpeakerRename {
        private let session = UUID()
        private var meetingId: UUID?
        private var speakerId: String?
        private var originalGroup: MeetingRecord.SpeakerEditTarget?
        var name = ""
        var partId: String?

        init() {}

        init(meeting: MeetingRecord, mapping: SpeakerMapping) {
            meetingId = meeting.id
            speakerId = mapping.speakerId
            originalGroup = meeting.speakerEditTarget(containing: mapping.speakerId)
            name = mapping.displayName
        }

        static func presentation(_ source: Binding<Self>, meeting: MeetingRecord, mapping: SpeakerMapping) -> Binding<
            Bool
        > {
            let edit = editor(source, meeting: meeting, mapping: mapping)
            return Binding(
                get: { edit.wrappedValue.meetingId != nil },
                set: { visible in
                    if !visible { edit.wrappedValue = Self() }
                })
        }

        static func editor(_ source: Binding<Self>, meeting: MeetingRecord, mapping: SpeakerMapping) -> Binding<Self> {
            // Text fields and attendee buttons can outlive their popover. Even
            // reopening the same speaker starts a separate edit.
            let edit = source.wrappedValue
            guard edit.matches(meeting: meeting, mapping: mapping) else { return .constant(Self()) }
            let session = edit.session
            return Binding(
                get: {
                    let current = source.wrappedValue
                    return current.session == session ? current : Self()
                },
                set: { updated in
                    guard source.wrappedValue.session == session else { return }
                    source.wrappedValue = updated
                })
        }

        func matches(meeting: MeetingRecord, mapping: SpeakerMapping) -> Bool {
            meetingId == meeting.id && speakerId == mapping.speakerId
        }

        @MainActor
        static func saveAction(_ editor: Binding<Self>, in state: AppState, name: String? = nil) -> () -> Void {
            { editor.wrappedValue.save(in: state, name: name) }
        }

        @MainActor
        mutating func save(in state: AppState, name override: String? = nil) {
            defer { self = SpeakerRename() }
            guard let meetingId, let speakerId, let meeting = state.selectedMeeting, meeting.id == meetingId,
                let originalGroup, originalGroup.names[partId ?? speakerId] != nil
            else { return }
            guard
                meeting.speakerEditTarget(containing: speakerId) == originalGroup
            else {
                state.reportSpeakerEdit(meetingId)
                return
            }
            state.renameSpeaker(
                meetingId: meetingId, speakerId: partId ?? speakerId,
                newName: override ?? name, onlyThisId: partId != nil, expectedGroup: originalGroup)
        }
    }

    /// "Only the part from 06:09" for a speaker ID, using its first utterance.
    static func partLabel(_ speakerId: String, meeting: MeetingRecord) -> String {
        guard let first = meeting.transcript?.utterances.first(where: { $0.speakerId == speakerId }) else {
            return "Only \(speakerId)"
        }
        let stamp = MeetingTime.minutes.label(first.startTime)
        let shortId = speakerId.replacingOccurrences(of: "ch1_", with: "")
        return "Only the part from \(stamp) (\(shortId))"
    }

    static func attributedSummary(
        _ markdown: String,
        parse: (String, AttributedString.MarkdownParsingOptions, URL?) throws -> AttributedString =
            AttributedString.init(markdown:options:baseURL:)
    ) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? parse(markdown, options, nil)) ?? AttributedString(markdown)
    }
}
