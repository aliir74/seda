import Darwin
import Foundation

public actor MeetingStore {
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
        )
        try data.write(to: url, options: .atomic)
    }

    public func load(id: UUID) throws -> MeetingRecord? {
        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try decoder.decode(MeetingRecord.self, from: data)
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
                let record = try? decoder.decode(MeetingRecord.self, from: data)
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
    public func updateSpeaker(meetingId: UUID, speakerId: String, newName: String, onlyThisId: Bool = false) throws
        -> MeetingRecord?
    {
        guard var meeting = try loadForEditing(id: meetingId) else { return nil }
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

// Unlike FileManager.removeItem, unlink cannot recursively delete a directory.
func removeSingleFileIfPresent(_ url: URL) throws {
    try url.withUnsafeFileSystemRepresentation { path in
        guard let path else { throw CocoaError(.fileWriteInvalidFileName) }
        if unlink(path) != 0 {
            let code = errno
            if code != ENOENT { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        }
    }
}
