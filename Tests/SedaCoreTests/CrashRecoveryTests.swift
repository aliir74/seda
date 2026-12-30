@preconcurrency import AVFoundation
import Foundation
import Testing

@testable import SedaCore

@Suite("Crash-safe PCM journal and RecordingRecovery")
struct CrashRecoveryTests {
    @Test(
        "Hard crash (writer never finished, unplayable .m4a) recovers full stereo 440Hz/880Hz audio from .seda-pcm journal"
    )
    func recoversFromSimulatedHardCrash() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let stagingDir = tmpDir.appendingPathComponent("staging", isDirectory: true)
        let storeDir = tmpDir.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let store = MeetingStore(baseDirectory: storeDir)
        let meetingId = UUID()
        let record = MeetingRecord(
            id: meetingId,
            title: "1-1 with Reza (Interrupted)",
            startedAt: Date(timeIntervalSince1970: 1_765_200_000),
            status: .recording
        )
        try await store.save(record)

        let m4aURL = stagingDir.appendingPathComponent("\(meetingId.uuidString).m4a")

        // Simulate active recording followed by sudden kill -9 (never calling writer.finish())
        do {
            let writer = try DualChannelWriter(outputURL: m4aURL, enableCrashJournal: true)
            let sr = DualChannelWriter.sampleRate
            let totalFrames = Int(sr * 1.0)
            let chunk = 2048
            for offset in stride(from: 0, to: totalFrames, by: chunk) {
                let count = min(chunk, totalFrames - offset)
                var left = [Float](repeating: 0, count: count)
                var right = [Float](repeating: 0, count: count)
                for i in 0..<count {
                    let t = Double(offset + i) / sr
                    left[i] = Float(sin(2.0 * .pi * 440.0 * t) * 0.4)
                    right[i] = Float(sin(2.0 * .pi * 880.0 * t) * 0.4)
                }
                writer.appendLeft(left)
                writer.appendRight(right)
            }
            writer.flushJournalSync()
            // Intentionally drop `writer` WITHOUT calling `finish()` -> .m4a has no moov atom!
        }

        let journalURL = DualChannelWriter.journalURL(for: m4aURL)
        #expect(FileManager.default.fileExists(atPath: journalURL.path))

        // App relaunches and runs RecordingRecovery
        let recovered = await RecordingRecovery.recoverInterruptedRecordings(
            stagingDirectory: stagingDir,
            store: store
        )

        #expect(recovered.count == 1)
        let item = try #require(recovered.first)
        #expect(item.meeting.title == "1-1 with Reza (Interrupted)")
        #expect(item.durationSeconds >= 0.95 && item.durationSeconds <= 1.15)
        #expect(await DualChannelWriter.verifyPlayableAudio(at: item.recoveredAudioURL))
        // Journal is cleaned up only AFTER verified recovery
        #expect(!FileManager.default.fileExists(atPath: journalURL.path))

        // Persisted MeetingRecord in store points to the recovered .m4a
        let loaded = try await store.load(id: meetingId)
        #expect(loaded?.audioPath == item.recoveredAudioURL.path)
        #expect(loaded?.lastError?.contains("Recovered") == true)
    }

    @Test("Orphaned .seda-pcm journal without any MeetingStore record still creates a Recovered Recording entry")
    func recoversOrphanedJournalWithoutStoreMetadata() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let stagingDir = tmpDir.appendingPathComponent("staging", isDirectory: true)
        let storeDir = tmpDir.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let m4aURL = stagingDir.appendingPathComponent("\(UUID().uuidString).m4a")
        let writer = try DualChannelWriter(outputURL: m4aURL, enableCrashJournal: true)
        let halfSec = [Float](repeating: 0.1, count: Int(DualChannelWriter.sampleRate * 0.5))
        writer.appendLeft(halfSec)
        writer.appendRight(halfSec)
        writer.flushJournalSync()

        let store = MeetingStore(baseDirectory: storeDir)
        let recovered = await RecordingRecovery.recoverInterruptedRecordings(
            stagingDirectory: stagingDir,
            store: store
        )

        #expect(recovered.count == 1)
        #expect(recovered[0].meeting.title == "Recovered Recording")
        #expect(await DualChannelWriter.verifyPlayableAudio(at: recovered[0].recoveredAudioURL))
        #expect(try await store.listAll().count == 1)
    }
}
