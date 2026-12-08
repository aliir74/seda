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
        let data = try encoder.encode(updated)
        try data.write(to: fileURL(for: meeting.id), options: .atomic)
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
               let record = try? decoder.decode(MeetingRecord.self, from: data) {
                records.append(record)
            }
        }
        return records.sorted { $0.startedAt > $1.startedAt }
    }

    public func updateSpeaker(meetingId: UUID, speakerId: String, newName: String) throws -> MeetingRecord? {
        guard var meeting = try load(id: meetingId) else { return nil }
        if let idx = meeting.speakerMappings.firstIndex(where: { $0.speakerId == speakerId }) {
            meeting.speakerMappings[idx].displayName = newName
            meeting.speakerMappings[idx].confidence = 1.0
            meeting.speakerMappings[idx].source = .manual
            meeting.speakerMappings[idx].reason = nil
        } else {
            meeting.speakerMappings.append(
                SpeakerMapping(speakerId: speakerId, displayName: newName, confidence: 1.0, source: .manual)
            )
        }
        if meeting.status == .needsReview && meeting.unconfirmedSpeakerCount == 0 {
            meeting.status = .synced
        }
        try save(meeting)
        return meeting
    }

    public func delete(id: UUID) throws {
        let url = fileURL(for: id)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func fileURL(for id: UUID) -> URL {
        baseDirectory.appendingPathComponent("\(id.uuidString).json")
    }
}
