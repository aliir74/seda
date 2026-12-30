import Darwin
import Foundation

enum RecordingUpdateError: LocalizedError {
    case busy, sharedFiles

    var errorDescription: String? {
        switch self {
        case .busy: return "This recording is still in progress. Wait for it to finish."
        case .sharedFiles:
            return "Another recording uses these files. Seda left them unchanged to protect both transcripts."
        }
    }
}

public actor MeetingPipeline {
    private let store: MeetingStore
    private let router: VaultRouter
    private let exporter: MarkdownExporter
    private let sttProvider: STTProvider
    private let llmProviderFactory: @Sendable (SedaConfig) throws -> LLMProvider?
    private let attributor: SpeakerAttributor
    private let summarizer: MeetingSummarizer
    private let hookRunner: PostExportHookRunning
    private var inProgress: Set<UUID> = []

    public init(
        store: MeetingStore,
        router: VaultRouter = VaultRouter(),
        exporter: MarkdownExporter = MarkdownExporter(),
        sttProvider: STTProvider,
        llmProviderFactory: @escaping @Sendable (SedaConfig) throws -> LLMProvider?,
        attributor: SpeakerAttributor = SpeakerAttributor(),
        summarizer: MeetingSummarizer = MeetingSummarizer(),
        hookRunner: PostExportHookRunning = PostExportHookRunner()
    ) {
        self.store = store
        self.router = router
        self.exporter = exporter
        self.sttProvider = sttProvider
        self.llmProviderFactory = llmProviderFactory
        self.attributor = attributor
        self.summarizer = summarizer
        self.hookRunner = hookRunner
    }

    /// Processes a completed recording end-to-end: STT -> Speaker Attribution -> Optional Summary ->
    /// Audio retention/co-location -> Obsidian Markdown export -> Optional post-export shell hook.
    public func processCompletedRecording(
        meeting: MeetingRecord,
        recordedAudioURL: URL,
        config: SedaConfig
    ) async throws -> MeetingRecord {
        guard inProgress.insert(meeting.id).inserted else { throw RecordingUpdateError.busy }
        defer { inProgress.remove(meeting.id) }
        return try await process(meeting: meeting, recordedAudioURL: recordedAudioURL, config: config)
    }

    private func process(meeting: MeetingRecord, recordedAudioURL: URL, config: SedaConfig) async throws
        -> MeetingRecord
    {
        var record = meeting
        let firstExport = record.markdownPath == nil
        let deleteAfterSave =
            (firstExport || record.pendingAudioDeletion != nil)
            && config.audioRetentionMode == .deleteAfterTranscription && !record.pinAudio
        if !deleteAfterSave {
            record.pendingAudioDeletion = nil
        } else if record.pendingAudioDeletion == nil {
            record.pendingAudioDeletion = Self.audioIdentity(recordedAudioURL)
        }
        record.status = .transcribing
        record.audioPath = recordedAudioURL.path
        record.lastError = nil
        try await store.save(record)

        do {
            // No speaker-count hint: invitees who never join (or who share one room mic) would
            // inflate it, and Scribe then splits a real person into two speakers.
            let hints = TranscriptionHints(
                modelId: config.stt.modelId,
                forceLanguageCode: config.stt.forceLanguageCode
            )
            let transcript = try await sttProvider.transcribe(audioURL: recordedAudioURL, hints: hints)
            record.transcript = transcript
            if transcript.durationSeconds > 0 {
                record.durationSeconds = transcript.durationSeconds
            }

            var notices: [String] = []
            if transcript.micChannelSilent == true {
                notices.append(
                    "Your microphone channel was silent, so \(config.userDisplayName) is missing from this transcript. "
                        + "Check Seda's microphone permission and input device."
                )
            }

            let llm: LLMProvider?
            do {
                llm = try llmProviderFactory(config)
            } catch {
                llm = nil
                notices.append("The AI provider could not be set up: \(error.localizedDescription)")
            }
            let attribution = await attributor.attributeWithDiagnostics(
                transcript: transcript,
                calendarEvent: record.calendarEvent,
                userDisplayName: config.userDisplayName,
                llm: llm
            )
            record.speakerMappings = attribution.mappings
            if let warning = attribution.warning {
                notices.append(warning)
            }
            record.notices = notices.isEmpty ? nil : notices

            let route = router.resolve(meeting: record, config: config)

            if route.generateSummary, let llm {
                record.summaryMarkdown = try? await summarizer.summarize(meeting: record, llm: llm)
            }

            // Apply audio retention mode (default: move .m4a next to transcript in vault)
            let target = try route.availableForRecording(record)
            // Re-transcribing an export edits the original files even if the routing rules changed.
            let finalAudioURL =
                try firstExport ? placeAudio(sourceAudioURL: recordedAudioURL, target: target) : recordedAudioURL
            record.audioPath = finalAudioURL.path
            record.status = record.unconfirmedSpeakerCount > 0 ? .needsReview : .synced

            try exporter.export(
                meeting: record,
                to: target.markdownURL,
                audioWikilink: deleteAfterSave ? nil : target.audioWikilink
            )
            record.markdownPath = target.markdownURL.path
            try await store.save(record)

            // Keep a retryable recording until both the note and its metadata are durable.
            if deleteAfterSave {
                do {
                    guard let original = record.pendingAudioDeletion, original == Self.audioIdentity(finalAudioURL)
                    else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    try removeSingleFileIfPresent(finalAudioURL)
                    record.audioPath = nil
                    record.pendingAudioDeletion = nil
                } catch {
                    notices.append(
                        "The note was saved, but the recording could not be deleted: \(error.localizedDescription)")
                    record.notices = notices
                }
                record = await Self.saveCleanup(record, store: store)
            }

            if let hook = config.postExportHookCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !hook.isEmpty {
                let env: [String: String] = [
                    "SEDA_MARKDOWN_PATH": target.markdownURL.path,
                    "SEDA_AUDIO_PATH": record.audioPath ?? "",
                    "SEDA_MEETING_ID": record.id.uuidString,
                    "SEDA_CALENDAR": record.calendarEvent?.calendarName ?? "",
                    "SEDA_TITLE": record.title,
                ]
                _ = try? await hookRunner.run(command: hook, environment: env, timeoutSeconds: 30)
            }

            return record
        } catch {
            record.status = .failed
            record.lastError = error.localizedDescription
            try? await store.save(record)
            throw error
        }
    }

    /// The meeting already contains the saved name. Only the note needs a retry.
    public struct SpeakerNoteExportError: Error {
        public let saved: MeetingRecord
        public let underlying: Error
    }

    /// Renames a speaker in the MeetingStore and surgically updates the Obsidian markdown file in place.
    public func renameSpeaker(
        meetingId: UUID,
        speakerId: String,
        newName: String,
        onlyThisId: Bool = false, expectedGroup: MeetingRecord.SpeakerEditTarget? = nil,
        config: SedaConfig
    ) async throws -> MeetingRecord? {
        guard inProgress.insert(meetingId).inserted else { throw RecordingUpdateError.busy }
        defer { inProgress.remove(meetingId) }
        guard
            let updated = try await store.updateSpeaker(
                meetingId: meetingId, speakerId: speakerId, newName: newName, onlyThisId: onlyThisId,
                expectedGroup: expectedGroup
            )
        else {
            return nil
        }
        if let mdPath = updated.markdownPath {
            do {
                let mdURL = URL(fileURLWithPath: mdPath)
                let target = try router.resolve(meeting: updated, config: config).availableForRecording(updated)
                try exporter.export(meeting: updated, to: mdURL, audioWikilink: target.audioWikilink)
            } catch {
                throw SpeakerNoteExportError(saved: updated, underlying: error)
            }
        }
        return updated
    }

    /// Re-runs STT and attribution on the stored audio file and surgically updates the Obsidian markdown file.
    public func retranscribe(meetingId: UUID, config: SedaConfig) async throws -> MeetingRecord {
        // Stop is still finalizing the file until the initial transcription saves .transcribing.
        // A retry must never claim the slot ahead of that first export.
        guard try await store.load(id: meetingId)?.status != .recording else { throw RecordingUpdateError.busy }
        guard inProgress.insert(meetingId).inserted else { throw RecordingUpdateError.busy }
        defer { inProgress.remove(meetingId) }
        guard let existing = try await store.loadForEditing(id: meetingId),
            let audioPath = existing.audioPath
        else {
            throw STTError.emptyAudio
        }
        let audioURL = URL(fileURLWithPath: audioPath)
        return try await process(meeting: existing, recordedAudioURL: audioURL, config: config)
    }

    // A retry must never delete a replacement file at the same path.
    static func audioIdentity(_ url: URL) -> String? {
        var info = stat()
        guard
            url.withUnsafeFileSystemRepresentation({ path in
                guard let path else { return false }
                return lstat(path, &info) == 0
            })
        else { return nil }
        let birth = info.st_birthtimespec
        let modified = info.st_mtimespec
        return
            "\(info.st_dev):\(info.st_ino):\(birth.tv_sec):\(birth.tv_nsec):\(modified.tv_sec):\(modified.tv_nsec):\(info.st_size)"
    }

    // The transcript is already saved. A metadata error must not fail the export or suppress its hook.
    static func saveCleanup(_ meeting: MeetingRecord, store: MeetingStore) async -> MeetingRecord {
        do {
            try await store.save(meeting)
            return meeting
        } catch {
            var updated = meeting
            updated.notices =
                (meeting.notices ?? []) + [
                    "The note was saved, but Seda could not save the recording cleanup status: \(error.localizedDescription)"
                ]
            try? await store.save(updated)
            return updated
        }
    }

    private func placeAudio(sourceAudioURL: URL, target: ResolvedExportTarget) throws -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceAudioURL.path) else { throw STTError.emptyAudio }

        guard let dest = target.audioTargetURL else { return sourceAudioURL }
        if sourceAudioURL.standardizedFileURL == dest.standardizedFileURL {
            return dest
        }
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A destination that appeared after allocation belongs to someone else. Fail safely.
        try fm.moveItem(at: sourceAudioURL, to: dest)
        return dest
    }
}
