import Foundation
import Testing

@testable import SedaCore

/// An older build must never delete settings or meeting fields that a newer build wrote.
@Suite("Saving keeps JSON keys this build does not know")
struct ForwardCompatibleJSONTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seda-fwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func object(at url: URL) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @Test("knownKeys lists every stored property of SedaConfig and MeetingRecord")
    func knownKeysMatchStoredProperties() {
        let configKeys = Set(Mirror(reflecting: SedaConfig()).children.compactMap(\.label))
        #expect(configKeys == SedaConfig.knownKeys)
        let meeting = MeetingRecord(title: "t", startedAt: Date())
        let meetingKeys = Set(Mirror(reflecting: meeting).children.compactMap(\.label))
        #expect(meetingKeys == MeetingRecord.knownKeys)
    }

    @Test("ConfigManager.save keeps a setting from a newer build")
    func configSaveKeepsUnknownKey() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")
        // What a newer build wrote: a setting this build has never heard of.
        var newer = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(SedaConfig(userDisplayName: "Ali")))
                as? [String: Any]
        )
        newer["futureSetting"] = ["enabled": true, "target": "somewhere"]
        try JSONSerialization.data(withJSONObject: newer).write(to: url)

        let manager = ConfigManager(configURL: url)
        var config = try await manager.load()
        config.userDisplayName = "Ali Irani"
        try await manager.save(config)

        let saved = try object(at: url)
        let future = try #require(saved["futureSetting"] as? [String: Any])
        #expect(future["enabled"] as? Bool == true)
        #expect(saved["userDisplayName"] as? String == "Ali Irani")
        #expect(try await ConfigManager(configURL: url).load().userDisplayName == "Ali Irani")
    }

    @Test("Clearing a known optional setting still removes it from the file")
    func clearedKnownOptionalStaysCleared() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")
        let manager = ConfigManager(configURL: url)

        var config = SedaConfig(
            postExportHookCommand: "echo hi", meetingAutomation: MeetingAutomationSettings(enabled: true))
        try await manager.save(config)
        #expect(try object(at: url)["meetingAutomation"] != nil)

        config.postExportHookCommand = nil
        config.meetingAutomation = nil
        try await manager.save(config)
        let saved = try object(at: url)
        #expect(saved["postExportHookCommand"] == nil)
        #expect(saved["meetingAutomation"] == nil)
    }

    @Test("MeetingStore.save keeps a meeting field from a newer build")
    func meetingSaveKeepsUnknownKey() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingStore(baseDirectory: dir)
        let meeting = MeetingRecord(title: "Eng Daily", startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try await store.save(meeting)

        let url = dir.appendingPathComponent("\(meeting.id.uuidString).json")
        var raw = try object(at: url)
        raw["futureField"] = "kept"
        try JSONSerialization.data(withJSONObject: raw).write(to: url)

        _ = try await store.updateSpeaker(meetingId: meeting.id, speakerId: "ch1_speaker_0", newName: "Reza")
        #expect(try object(at: url)["futureField"] as? String == "kept")
        #expect(try await store.load(id: meeting.id)?.title == "Eng Daily")
    }

    @Test("A save preserves damaged or non-object meeting files", arguments: ["{", "[]", ""])
    func refusesDamagedMeeting(original: String) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingStore(baseDirectory: dir)
        let meeting = MeetingRecord(title: "Draft", startedAt: Date())
        let url = dir.appendingPathComponent(meeting.id.uuidString + ".json")
        let bytes = Data(original.utf8)
        try bytes.write(to: url)
        let error = await #expect(throws: CocoaError.self) { try await store.save(meeting) }
        #expect(error?.filePath == url.path)
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test("With no unknown keys the encoded bytes are written unchanged")
    func noUnknownKeysReturnsEncodedBytes() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("x.json")
        try Data(#"{"a":1}"#.utf8).write(to: url)
        let encoded = Data(#"{"a":2}"#.utf8)
        #expect(
            try ForwardCompatibleJSON.preservingUnknownKeys(encoded: encoded, existingFileAt: url, knownKeys: ["a"])
                == encoded)
        let missing = dir.appendingPathComponent("missing.json")
        #expect(
            try ForwardCompatibleJSON.preservingUnknownKeys(encoded: encoded, existingFileAt: missing, knownKeys: ["a"])
                == encoded)
    }
}

extension ForwardCompatibleJSONTests {
    @Test("A read error other than a missing file must stop the save")
    func refusesUnreadablePath() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: (any Error).self) {
            _ = try ForwardCompatibleJSON.preservingUnknownKeys(
                encoded: Data("{}".utf8), existingFileAt: dir, knownKeys: [])
        }
    }

    @Test("Unknown provider settings survive saves even after a failed load", arguments: [true, false])
    func refusesUnknownProvider(loadFirst: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")
        let manager = ConfigManager(configURL: url)
        let known = SedaConfig(userDisplayName: "Existing")
        if !loadFirst { try await manager.save(known) }
        var newer = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(known)) as? [String: Any])
        var stt = try #require(newer["stt"] as? [String: Any])
        stt["provider"] = "future-provider"
        newer["stt"] = stt
        let bytes = try JSONSerialization.data(withJSONObject: newer)
        try bytes.write(to: url)
        if loadFirst { await #expect(throws: DecodingError.self) { try await manager.load() } }
        let error = await #expect(throws: CocoaError.self) { try await manager.save(SedaConfig()) }
        #expect(error?.filePath == url.path)
        #expect(try Data(contentsOf: url) == bytes)
        if !loadFirst { #expect(try await manager.load() == known) }
    }

    @Test("A newer meeting status survives a stale save")
    func refusesUnknownMeetingStatus() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingStore(baseDirectory: dir)
        let meeting = MeetingRecord(title: "Existing", startedAt: Date())
        try await store.save(meeting)
        let url = dir.appendingPathComponent(meeting.id.uuidString + ".json")
        var newer = try object(at: url)
        newer["status"] = "future-status"
        let bytes = try JSONSerialization.data(withJSONObject: newer)
        try bytes.write(to: url)
        let error = await #expect(throws: CocoaError.self) { try await store.save(meeting) }
        #expect(error?.filePath == url.path)
        #expect(try Data(contentsOf: url) == bytes)
    }
}

extension ForwardCompatibleJSONTests {
    @Test(
        "Loading with a fallback must not authorize replacing a newer setting",
        arguments: ["audioRetentionMode", "meetingAutomation"])
    func preservesUnknownSettingAfterTolerantLoad(section: String) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")
        let config = SedaConfig(userDisplayName: "Original")
        var newer = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        let key = section == "audioRetentionMode" ? "kind" : "target"
        newer[section] = [key: "future", "futureOption": "keep"]
        let original = try JSONSerialization.data(withJSONObject: newer)
        try original.write(to: url)

        let manager = ConfigManager(configURL: url)
        var edit = try await manager.load()
        #expect(edit.audioRetentionMode == .nextToTranscript)
        if section == "meetingAutomation" { #expect(edit.meetingAutomation?.target == .t3Code) }
        edit.userDisplayName = "Edited"
        let error = await #expect(throws: CocoaError.self) { try await manager.save(edit) }
        #expect(error?.filePath == url.path)
        #expect(try Data(contentsOf: url) == original)
        #expect(try await manager.load().userDisplayName == "Original")
    }
}

extension ForwardCompatibleJSONTests {
    @Test("An older automation section without a target remains editable")
    func savesLegacyAutomation() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")
        let manager = ConfigManager(configURL: url)
        try await manager.save(SedaConfig())
        var legacy = try object(at: url)
        legacy["meetingAutomation"] = ["enabled": false]
        try JSONSerialization.data(withJSONObject: legacy).write(to: url)
        let editor = ConfigManager(configURL: url)
        var edit = try await editor.load()
        edit.userDisplayName = "Updated"
        try await editor.save(edit)
        let saved = try await ConfigManager(configURL: url).load()
        #expect(saved.meetingAutomation?.target == .t3Code)
        #expect(saved.userDisplayName == "Updated")
    }
}
