import Foundation

public struct RecoveredRecording: Sendable, Equatable {
    public let meeting: MeetingRecord
    public let recoveredAudioURL: URL
    public let durationSeconds: TimeInterval
}

/// Recovers interrupted meeting recordings from crash-safe `.seda-pcm` journals after a crash,
/// `kill -9`, or power loss, converting them into verified stereo `.m4a` files without losing audio.
public struct RecordingRecovery: Sendable {
    public static func recoverInterruptedRecordings(
        stagingDirectory: URL,
        store: MeetingStore
    ) async -> [RecoveredRecording] {
        await recoverInterruptedRecordings(
            stagingDirectory: stagingDirectory, store: store, readDuration: DualChannelWriter.playableDuration)
    }

    static func recoverInterruptedRecordings(
        stagingDirectory: URL, store: MeetingStore, readDuration: @Sendable (URL) async -> Double?
    ) async -> [RecoveredRecording] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagingDirectory.path),
            let files = try? fm.contentsOfDirectory(
                at: stagingDirectory,
                includingPropertiesForKeys: [.fileSizeKey, .creationDateKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return []
        }

        let journals = files.filter { $0.pathExtension == DualChannelWriter.journalExtension }
        guard !journals.isEmpty else { return [] }

        var recovered: [RecoveredRecording] = []

        for journalURL in journals {
            guard
                let info = try? journalURL.resourceValues(forKeys: [
                    .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey,
                ]),
                info.isRegularFile == true, info.isSymbolicLink == false, let fileSize = info.fileSize
            else { continue }
            // Need at least ~0.1s of stereo Int16 PCM (48000 * 4 bytes/sec * 0.1 = 19200 bytes)
            guard fileSize >= 19_200 else {
                try? removeSingleFileIfPresent(journalURL)
                continue
            }

            let stem = journalURL.deletingPathExtension().lastPathComponent
            let recoveredM4A = stagingDirectory.appendingPathComponent("\(stem)-recovered.m4a")

            do {
                // Persist exactly the duration that passed verification, even if a later read would fail.
                let duration = try await convertJournalToM4A(
                    journalURL: journalURL, outputM4AURL: recoveredM4A, readDuration: readDuration)

                var record: MeetingRecord
                let meetingID = UUID(uuidString: stem)
                if let meetingID, let existing = try await store.load(id: meetingID) {
                    record = existing
                } else {
                    record = orphanedMeeting(id: meetingID, journalURL: journalURL)
                }

                record.audioPath = recoveredM4A.path
                record.durationSeconds = duration
                record.endedAt = record.startedAt.addingTimeInterval(duration)
                record.status = .failed
                record.lastError = "Recovered audio after unexpected quit — click Re-transcribe to process."
                try await store.save(record)

                // Keep both originals until the recovered recording can be found in the store.
                let corruptM4A = stagingDirectory.appendingPathComponent("\(stem).m4a")
                try? removeSingleFileIfPresent(corruptM4A)
                try? removeSingleFileIfPresent(journalURL)

                recovered.append(
                    RecoveredRecording(
                        meeting: record,
                        recoveredAudioURL: recoveredM4A,
                        durationSeconds: duration
                    )
                )
            } catch {
                // Never delete the journal if recovery failed — preserve raw audio for manual rescue
                continue
            }
        }

        return recovered
    }

    static func orphanedMeeting(id: UUID?, journalURL: URL) -> MeetingRecord {
        let created = (try? journalURL.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        return MeetingRecord(
            id: id ?? UUID(), title: "Recovered Recording", startedAt: created, status: .failed)
    }

    public static func convertJournalToM4A(journalURL: URL, outputM4AURL: URL) async throws {
        _ = try await convertJournalToM4A(
            journalURL: journalURL, outputM4AURL: outputM4AURL, readDuration: DualChannelWriter.playableDuration)
    }

    private static func convertJournalToM4A(
        journalURL: URL, outputM4AURL: URL, readDuration: @Sendable (URL) async -> Double?
    ) async throws -> Double {
        let reader = try FileHandle(forReadingFrom: journalURL)
        defer { try? reader.close() }

        let expectedFrames = try reader.seekToEnd() / 4
        try reader.seek(toOffset: 0)
        let writer = try DualChannelWriter(outputURL: outputM4AURL, enableCrashJournal: false)
        let framesPerRead = 4096
        let bytesPerFrame = MemoryLayout<Int16>.size * 2  // stereo Int16
        let readBytes = framesPerRead * bytesPerFrame
        let invScale: Float = 1.0 / Float(Int16.max)

        while true {
            let data = try reader.read(upToCount: readBytes) ?? Data()
            if data.isEmpty { break }
            let completeFrames = data.count / bytesPerFrame
            guard completeFrames > 0 else { break }

            var left = [Float](repeating: 0, count: completeFrames)
            var right = [Float](repeating: 0, count: completeFrames)
            data.withUnsafeBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                for i in 0..<completeFrames {
                    left[i] = Float(samples[i * 2]) * invScale
                    right[i] = Float(samples[i * 2 + 1]) * invScale
                }
            }
            writer.appendLeft(left)
            writer.appendRight(right)
            // Offline input can outrun the live capture buffer. Drain each stereo pair before reading more.
            writer.flushJournalSync()
        }

        _ = try await writer.finish()
        guard let duration = await readDuration(outputM4AURL),
            Self.matchesJournal(duration: duration, frames: expectedFrames)
        else {
            throw AudioCaptureError.assetWriterFailed("Recovered duration does not match the journal")
        }
        return duration
    }

    static func matchesJournal(duration: Double, frames: UInt64) -> Bool {
        let expected = Double(frames) / DualChannelWriter.sampleRate
        // Allow AAC packet padding plus container time rounding.
        return duration.isFinite && abs(duration - expected) <= 2048 / DualChannelWriter.sampleRate
    }
}
