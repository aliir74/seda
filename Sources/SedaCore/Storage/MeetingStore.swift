import Darwin
import Foundation

public actor MeetingStore {
    public struct StaleSpeakerEdit: Error {
        public let current: MeetingRecord
    }

    public let baseDirectory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.baseDirectory = appSupport.appendingPathComponent("Seda/meetings", isDirectory: true)
        }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public func save(_ meeting: MeetingRecord) throws {
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        var updated = meeting
        updated.updatedAt = Date()
        let url = fileURL(for: meeting.id)
        let data = try ForwardCompatibleJSON.preservingUnknownKeys(
            encoded: try encoder.encode(updated),
            existingFileAt: url,
            knownKeys: MeetingRecord.knownKeys
        ) { existing in
            _ = try decoder.decode(MeetingRecord.self, from: existing)
        }
        try data.write(to: url, options: .atomic)
    }

    private func decodeRecord(_ data: Data) throws -> MeetingRecord {
        var record = try decoder.decode(MeetingRecord.self, from: data)
        // The app may have stopped after unlink but before saving the cleared path.
        // Do not infer deletion from an offline volume or a permission error.
        guard record.pendingAudioDeletion != nil, !record.pinAudio,
            record.status == .synced || record.status == .needsReview,
            record.markdownPath != nil, let path = record.audioPath
        else { return record }
        let audio = URL(fileURLWithPath: path)
        var info = stat()
        if lstat(path, &info) != 0, errno == ENOENT,
            FileManager.default.isReadableFile(atPath: audio.deletingLastPathComponent().path)
        {
            record.audioPath = nil
            record.pendingAudioDeletion = nil
        }
        return record
    }

    public func load(id: UUID) throws -> MeetingRecord? {
        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try decodeRecord(data)
    }

    public func listAll() throws -> [MeetingRecord] {
        guard FileManager.default.fileExists(atPath: baseDirectory.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension == "json" }

        var records: [MeetingRecord] = []
        for file in files {
            if let data = try? Data(contentsOf: file),
                let record = try? decodeRecord(data)
            {
                records.append(record)
            }
        }
        return records.sorted { $0.startedAt > $1.startedAt }
    }

    /// Earlier builds could give several takes the same paths. The note may even carry the
    /// first take's ID while the audio belongs to the last, so the ID alone is insufficient.
    func loadForEditing(id: UUID) throws -> MeetingRecord? {
        guard let meeting = try load(id: id) else { return nil }
        guard meeting.audioPath != nil || meeting.markdownPath != nil else { return meeting }
        let shared = try listAll().contains { other in
            other.id != id
                && ((meeting.audioPath != nil && other.audioPath == meeting.audioPath)
                    || (meeting.markdownPath != nil && other.markdownPath == meeting.markdownPath))
        }
        guard !shared else { throw RecordingUpdateError.sharedFiles }
        return meeting
    }

    /// Renames `speakerId` and, unless `onlyThisId`, every other ID shown as the same person.
    public func updateSpeaker(
        meetingId: UUID, speakerId: String, newName: String, onlyThisId: Bool = false,
        expectedGroup: MeetingRecord.SpeakerEditTarget? = nil
    ) throws
        -> MeetingRecord?
    {
        guard var meeting = try loadForEditing(id: meetingId) else { return nil }
        // The persisted meeting may have changed since the UI submitted the edit.
        if let expectedGroup, meeting.speakerEditTarget(containing: speakerId) != expectedGroup {
            throw StaleSpeakerEdit(current: meeting)
        }
        meeting.renameSpeakerGroup(containing: speakerId, to: newName, onlyThisId: onlyThisId)
        try save(meeting)
        return meeting
    }

    public func delete(id: UUID) throws {
        try removeSingleFileIfPresent(fileURL(for: id))
    }

    private func fileURL(for id: UUID) -> URL {
        baseDirectory.appendingPathComponent("\(id.uuidString).json")
    }
}

// Foundation can return a local filesystem path even for an HTTPS URL.
// Check the URL before handing its path to a POSIX operation.
func withLocalFilePath<Result>(_ url: URL, _ operation: (UnsafePointer<CChar>) throws -> Result) throws -> Result {
    let host = url.host?.lowercased() ?? ""
    return try url.withUnsafeFileSystemRepresentation { path in
        guard url.isFileURL, host.isEmpty || host == "localhost", let path, path.pointee != 0 else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return try operation(path)
    }
}

// Validate before a caller drops the URL authority or touches the output directory.
func validateRecordingURL(_ url: URL) throws {
    try withLocalFilePath(url) { _ in }
}

// Unlike FileManager.removeItem, unlink cannot recursively delete a directory.
func removeSingleFileIfPresent(_ url: URL) throws {
    try withLocalFilePath(url) { path in
        if unlink(path) != 0 {
            let code = errno
            if code != ENOENT { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        }
    }
}
