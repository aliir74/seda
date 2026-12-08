import SedaCore
import SwiftUI

struct ReviewWindowView: View {
    @Bindable var appState: AppState
    @State private var searchText: String = ""
    @State private var audioPlayer = AudioPlayerController()
    @State private var editingSpeaker: SpeakerMapping?
    @State private var customSpeakerName: String = ""
    @State private var showSummary: Bool = true

    private var filteredMeetings: [MeetingRecord] {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return appState.meetings
        }
        let q = searchText.lowercased()
        return appState.meetings.filter { m in
            m.title.lowercased().contains(q)
                || (m.calendarEvent?.calendarName.lowercased().contains(q) ?? false)
                || m.resolvedSpeakerNames.contains { $0.lowercased().contains(q) }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search meetings or speakers", text: $searchText)
                        .textFieldStyle(.plain)
                }
                .padding(8)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                .padding(10)

                Divider()

                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(filteredMeetings) { meeting in
                            Button {
                                appState.selectedMeetingId = meeting.id
                            } label: {
                                sidebarRow(meeting)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        appState.selectedMeetingId == meeting.id
                                            ? Color.accentColor.opacity(0.22)
                                            : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 7)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(8)
                }
            }
            .frame(width: 235)
            .background(Color.secondary.opacity(0.06))

            Divider()

            Group {
                if let meeting = appState.selectedMeeting {
                    detailPane(meeting)
                } else {
                    ContentUnavailableView(
                        "No Meeting Selected",
                        systemImage: "waveform",
                        description: Text("Record a meeting from the menu bar or connect Google Calendar in Settings.")
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 780, minHeight: 520)
        .onDisappear {
            audioPlayer.stop()
            appState.restoreAccessoryPolicyIfNoWindows()
        }
    }

    private func sidebarRow(_ meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(meeting.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer()
                if meeting.status == .needsReview {
                    Text("\(meeting.unconfirmedSpeakerCount) guess")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                } else if meeting.status == .synced {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.green)
                } else if meeting.status == .failed {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
            HStack(spacing: 4) {
                Text(meeting.startedAt, style: .date)
                Text("·")
                Text("\(max(1, Int((meeting.durationSeconds / 60).rounded())))m")
                if let cal = meeting.calendarEvent?.calendarName {
                    Text("·")
                    Text(cal)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(.vertical, 3)
    }

    private func detailPane(_ meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(meeting.title)
                        .font(.title3.weight(.semibold))
                    HStack(spacing: 6) {
                        Text(meeting.startedAt, format: .dateTime.month().day().hour().minute())
                        Text("·")
                        Text("\(max(1, Int((meeting.durationSeconds / 60).rounded())))m")
                        if let engine = meeting.transcript?.engineName {
                            Text("·")
                            Text(engine)
                        }
                        if let cal = meeting.calendarEvent?.calendarName {
                            Text("·")
                            Text(cal)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                HStack(spacing: 8) {
                    Button("Re-transcribe") {
                        appState.retranscribe(meetingId: meeting.id)
                    }
                    .controlSize(.small)
                    .disabled(meeting.audioPath == nil || appState.isDemoMode)

                    Button {
                        appState.openInObsidian(meeting)
                    } label: {
                        Label("Obsidian", systemImage: "arrow.up.right.square")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(meeting.markdownPath == nil)
                }
            }

            // Sticky Audio Scrubber
            AudioScrubberView(player: audioPlayer)
                .onAppear {
                    audioPlayer.load(audioPath: meeting.audioPath, fallbackDuration: meeting.durationSeconds)
                }
                .onChange(of: meeting.id) { _, _ in
                    audioPlayer.load(audioPath: meeting.audioPath, fallbackDuration: meeting.durationSeconds)
                }

            // Persistent Speaker Chips Bar
            if !meeting.speakerMappings.isEmpty {
                speakerChipsBar(meeting)
            }

            // Optional collapsible AI Summary
            if let summary = meeting.summaryMarkdown, !summary.isEmpty {
                DisclosureGroup("AI Summary", isExpanded: $showSummary) {
                    Text(Self.attributedSummary(summary))
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            // Bilingual Transcript
            ScrollView {
                TranscriptView(
                    meeting: meeting,
                    onSeek: { time in
                        audioPlayer.seek(to: time)
                    },
                    onRenameSpeaker: { spkId, name in
                        appState.renameSpeaker(meetingId: meeting.id, speakerId: spkId, newName: name)
                    }
                )
                .padding(.bottom, 20)
            }
        }
        .padding(16)
    }

    private func speakerChipsBar(_ meeting: MeetingRecord) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("Speakers:")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(meeting.speakerMappings) { mapping in
                    speakerChip(mapping: mapping, meeting: meeting)
                }
            }
        }
    }

    private func speakerChip(mapping: SpeakerMapping, meeting: MeetingRecord) -> some View {
        let isLocal = mapping.speakerId == "ch0_local"
        let isGuess = mapping.needsConfirmation
        let label: String = {
            if isLocal { return "\(mapping.displayName) (Mic)" }
            if isGuess {
                let pct = Int((mapping.confidence * 100).rounded())
                return "\(mapping.displayName)? \(pct)% ▾"
            }
            return mapping.displayName
        }()

        return Button {
            customSpeakerName = mapping.displayName
            editingSpeaker = mapping
        } label: {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(isGuess ? .orange : .primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    isGuess ? Color.orange.opacity(0.12) : Color.secondary.opacity(0.12),
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        isGuess ? Color.orange.opacity(0.8) : Color.secondary.opacity(0.25),
                        style: StrokeStyle(lineWidth: 1, dash: isGuess ? [4, 2] : [])
                    )
                )
        }
        .buttonStyle(.plain)
        .popover(
            isPresented: Binding(
                get: { editingSpeaker?.speakerId == mapping.speakerId },
                set: { if !$0 { editingSpeaker = nil } }
            )
        ) {
            speakerRenamePopover(mapping: mapping, meeting: meeting)
        }
    }

    private func speakerRenamePopover(mapping: SpeakerMapping, meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Assign Speaker (\(mapping.speakerId))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if let reason = mapping.reason, !reason.isEmpty {
                Text("Hint: \(reason)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let attendees = meeting.calendarEvent?.attendees, !attendees.isEmpty {
                ForEach(attendees) { attendee in
                    Button {
                        appState.renameSpeaker(meetingId: meeting.id, speakerId: mapping.speakerId, newName: attendee.bestName)
                        editingSpeaker = nil
                    } label: {
                        HStack {
                            Text(attendee.bestName)
                            Spacer()
                            if attendee.bestName == mapping.displayName {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 2)
                }
                Divider()
            }

            HStack {
                TextField("Custom name", text: $customSpeakerName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        appState.renameSpeaker(meetingId: meeting.id, speakerId: mapping.speakerId, newName: customSpeakerName)
                        editingSpeaker = nil
                    }
                Button("Save") {
                    appState.renameSpeaker(meetingId: meeting.id, speakerId: mapping.speakerId, newName: customSpeakerName)
                    editingSpeaker = nil
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 240)
    }

    private static func attributedSummary(_ markdown: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
    }
}
