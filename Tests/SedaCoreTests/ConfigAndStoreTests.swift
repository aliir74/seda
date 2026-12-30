import Foundation
import Testing

@testable import SedaCore

@Suite("Config, secrets, and MeetingStore")
struct ConfigAndStoreTests {
    @Test("Default SedaConfig stores audio next to transcript and round-trips JSON")
    func configDefaultsAndPersistence() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let configURL = tmpDir.appendingPathComponent("config.json")
        let manager = ConfigManager(configURL: configURL)

        var config = try await manager.load()
        #expect(config.audioRetentionMode == .nextToTranscript)
        #expect(config.voiceProcessingEnabled == false)
        #expect(config.scheduledMeetingStart == .ask)
        #expect(config.autoStartScheduledMeetings == false)

        config.userDisplayName = "Ali"
        config.defaultOutputFolder = "/tmp/vault/Meetings"
        config.routingRules = [
            RoutingRule(
                name: "OVOU",
                accountEmail: "ali@ovou.com",
                outputFolder: "/tmp/vault/OVOU Meetings",
                generateSummary: true
            )
        ]
        try await manager.save(config)

        let reloadedManager = ConfigManager(configURL: configURL)
        let reloaded = try await reloadedManager.load()
        #expect(reloaded == config)
        // A failed write must not replace the last successful in-memory configuration.
        try Data("{".utf8).write(to: configURL)
        var changed = config
        changed.userDisplayName = "Unsaved"
        await #expect(throws: (any Error).self) { try await manager.save(changed) }
        #expect(try await manager.load() == config)
        #expect(try await reloadedManager.load() == config)
        #expect(try Data(contentsOf: configURL) == Data("{".utf8))
    }

    @Test("MeetingStore CRUD and speaker rename clears needsReview status")
    func meetingStoreCRUDAndRename() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = MeetingStore(baseDirectory: tmpDir)
        let id = UUID()
        let meeting = MeetingRecord(
            id: id,
            title: "Sprint Review",
            startedAt: Date(timeIntervalSince1970: 1_765_200_000),
            status: .needsReview,
            speakerMappings: [
                SpeakerMapping(speakerId: "ch0_local", displayName: "Ali", confidence: 1.0, source: .deterministic),
                SpeakerMapping(speakerId: "ch1_speaker_0", displayName: "Payam", confidence: 0.82, source: .llm),
            ]
        )

        try await store.save(meeting)
        let list = try await store.listAll()
        #expect(list.count == 1)
        #expect(list[0].unconfirmedSpeakerCount == 1)

        let updated = try await store.updateSpeaker(meetingId: id, speakerId: "ch1_speaker_0", newName: "Payam")
        #expect(updated?.status == .synced)
        #expect(updated?.unconfirmedSpeakerCount == 0)
        #expect(updated?.speakerMappings.first(where: { $0.speakerId == "ch1_speaker_0" })?.source == .manual)

        try await store.delete(id: id)
        #expect(try await store.load(id: id) == nil)
    }

    @Test("InMemorySecretStore sets, gets, and deletes keys")
    func secretStoreRoundTrip() throws {
        let secrets = InMemorySecretStore()
        try secrets.set("el_test_key", for: .elevenLabsAPIKey)
        try secrets.set("refresh_123", for: .googleRefreshToken(accountEmail: "Ali@OVOU.com"))
        #expect(try secrets.get(.elevenLabsAPIKey) == "el_test_key")
        #expect(try secrets.get(.googleRefreshToken(accountEmail: "ali@ovou.com")) == "refresh_123")
        try secrets.delete(.elevenLabsAPIKey)
        #expect(try secrets.get(.elevenLabsAPIKey) == nil)
    }

    @Test("FileSecretStore persists secrets with 0600 permissions and zero Keychain prompts")
    func fileSecretStorePermissionsAndCRUD() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("secrets.json")

        let store = FileSecretStore(fileURL: fileURL)
        #expect(try store.get(.elevenLabsAPIKey) == nil)
        try store.set("el_secret", for: .elevenLabsAPIKey)
        #expect(try store.get(.elevenLabsAPIKey) == "el_secret")

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let reloaded = FileSecretStore(fileURL: fileURL)
        #expect(try reloaded.get(.elevenLabsAPIKey) == "el_secret")
        try reloaded.delete(.elevenLabsAPIKey)
        #expect(try reloaded.get(.elevenLabsAPIKey) == nil)
    }
}
