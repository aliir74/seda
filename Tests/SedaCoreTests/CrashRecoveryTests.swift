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

    @Test("Unavailable journal metadata falls back to recovery time without changing the meeting ID")
    func missingCreationDate() {
        let id = UUID()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString + ".seda-pcm")
        let before = Date()
        let meeting = RecordingRecovery.orphanedMeeting(id: id, journalURL: missing)
        #expect(meeting.id == id)
        #expect(meeting.startedAt >= before)
        #expect(meeting.startedAt <= Date())
        #expect(meeting.status == .failed)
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

extension CrashRecoveryTests {
    @Test("A failed metadata save preserves both originals for a later recovery")
    func retriesAfterStoreFailure() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let staging = root.appendingPathComponent("staging")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let audio = staging.appendingPathComponent("orphan.m4a")
        let journal = DualChannelWriter.journalURL(for: audio)
        let pcm = Data(repeating: 1, count: 96_000)
        try pcm.write(to: journal)
        let original = Data("unfinished".utf8)
        try original.write(to: audio)
        let blocked = root.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let failed = await RecordingRecovery.recoverInterruptedRecordings(
            stagingDirectory: staging, store: MeetingStore(baseDirectory: blocked))
        #expect(failed.isEmpty)
        #expect(try Data(contentsOf: journal) == pcm)
        #expect(try Data(contentsOf: audio) == original)

        let store = MeetingStore(baseDirectory: root.appendingPathComponent("store"))
        let retry = await RecordingRecovery.recoverInterruptedRecordings(stagingDirectory: staging, store: store)
        let item = try #require(retry.first)
        #expect(try await store.load(id: item.meeting.id)?.audioPath == item.recoveredAudioURL.path)
        #expect(!fm.fileExists(atPath: journal.path))
        #expect(!fm.fileExists(atPath: audio.path))
    }

    @Test("Unreadable meeting metadata remains untouched and the journal is available for retry")
    func preservesUnreadableRecord() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let metadata = root.appendingPathComponent("\(id).json")
        let journal = root.appendingPathComponent("\(id).seda-pcm")
        let invalid = Data("{".utf8)
        try invalid.write(to: metadata)
        let pcm = Data(repeating: 2, count: 96_000)
        try pcm.write(to: journal)
        let recovered = await RecordingRecovery.recoverInterruptedRecordings(
            stagingDirectory: root, store: MeetingStore(baseDirectory: root))
        #expect(recovered.isEmpty)
        #expect(try Data(contentsOf: metadata) == invalid)
        #expect(try Data(contentsOf: journal) == pcm)
    }

    // A partial final frame can share a read with complete frames or arrive alone after six full reads.
    @Test("A converter leaves an unrelated journal beside its output untouched", arguments: [96_001, 98_305])
    func converterLeavesOtherJournalAlone(byteCount: Int) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let input = root.appendingPathComponent("input.seda-pcm")
        let output = root.appendingPathComponent("output.m4a")
        let other = DualChannelWriter.journalURL(for: output)
        try Data(repeating: 1, count: byteCount).write(to: input)
        let sentinel = Data("other recording".utf8)
        try sentinel.write(to: other)
        try await RecordingRecovery.convertJournalToM4A(journalURL: input, outputM4AURL: output)
        #expect(await DualChannelWriter.verifyPlayableAudio(at: output))
        #expect(try Data(contentsOf: other) == sentinel)
    }
}

extension CrashRecoveryTests {
    @Test("A playable but truncated recording cannot replace a full journal")
    func rejectsShortRecovery() {
        let frames: UInt64 = 24 * 48_000
        #expect(RecordingRecovery.matchesJournal(duration: 24.01, frames: frames))
        for count: UInt64 in [48_123, 96_001, 144_037] {
            let padded = Double(count + 1025) / DualChannelWriter.sampleRate
            #expect(RecordingRecovery.matchesJournal(duration: padded, frames: count))
        }
        #expect(!RecordingRecovery.matchesJournal(duration: 17, frames: frames))
        #expect(!RecordingRecovery.matchesJournal(duration: .nan, frames: frames))
    }

    @Test("Long recovery preserves both ends and keeps the channels aligned")
    func recoversLongJournal() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let input = root.appendingPathComponent("long.seda-pcm")
        let output = root.appendingPathComponent("long.m4a")
        let rate = 48_000
        let seconds = 24
        var samples = [Int16](repeating: 0, count: rate * seconds * 2)
        for i in 0..<rate {
            let tone = Int16(16000 * sin(2 * Double.pi * 440 * Double(i) / Double(rate)))
            samples[2 * i] = tone
            samples[2 * (rate * (seconds - 1) + i) + 1] = tone
        }
        try samples.withUnsafeBytes { try Data($0).write(to: input) }
        try await RecordingRecovery.convertJournalToM4A(journalURL: input, outputM4AURL: output)
        let file = try AVAudioFile(forReading: output)
        #expect(abs(Double(file.length) / file.processingFormat.sampleRate - Double(seconds)) < 0.1)
        try #require(file.processingFormat.channelCount == 2)
        for (offset, active) in [(rate / 2, 0), (rate * seconds - rate / 2, 1)] {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096))
            file.framePosition = AVAudioFramePosition(offset)
            try file.read(into: buffer)
            try #require(buffer.frameLength == 4096)
            let channels = try #require(buffer.floatChannelData)
            #expect((0..<4096).contains { abs(channels[active][$0]) > 0.25 })
            #expect((0..<4096).allSatisfy { abs(channels[1 - active][$0]) < 0.02 })
        }
    }
}

extension CrashRecoveryTests {
    @Test("A missing encoder output can only be rebuilt from a full journal", arguments: [true, false])
    func fallbackChecksFrameCount(truncated: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let output = root.appendingPathComponent("capture.m4a")
        let writer = try DualChannelWriter(outputURL: output)
        let samples = [Float](repeating: 0.15, count: 48_123)
        writer.appendLeft(samples)
        writer.appendRight(samples)
        writer.flushJournalSync()
        // Remove only the temporary encoder output. finish must verify it and fall back to PCM.
        try fm.removeItem(at: output)
        if truncated {
            let handle = try FileHandle(forWritingTo: writer.journalURL)
            try handle.truncate(atOffset: 24_000 * 4)
            try handle.close()
            await #expect(throws: AudioCaptureError.self) { try await writer.finish() }
            #expect(fm.fileExists(atPath: writer.journalURL.path))
        } else {
            let result = try await writer.finish()
            #expect(await DualChannelWriter.verifyPlayableAudio(at: result))
            #expect(!fm.fileExists(atPath: writer.journalURL.path))
        }
    }
}

extension CrashRecoveryTests {
    @Test("Recovery ignores directories and symbolic links with journal names")
    func skipsNonFileJournals() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let staging = root.appendingPathComponent("staging")
        let folder = staging.appendingPathComponent("folder.seda-pcm", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let marker = folder.appendingPathComponent("marker")
        let data = Data("keep".utf8)
        try data.write(to: marker)
        let link = staging.appendingPathComponent("link.seda-pcm")
        try fm.createSymbolicLink(at: link, withDestinationURL: marker)
        let store = MeetingStore(baseDirectory: root.appendingPathComponent("store"))
        let result = await RecordingRecovery.recoverInterruptedRecordings(stagingDirectory: staging, store: store)
        #expect(result.isEmpty)
        #expect(fm.fileExists(atPath: marker.path))
        #expect(fm.fileExists(atPath: link.path))
    }

    @Test("Writer never replaces a directory with an audio file or crash journal", arguments: [true, false])
    func refusesDirectoryCollision(journal: Bool) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let audio = root.appendingPathComponent("fixture.m4a")
        let folder = journal ? DualChannelWriter.journalURL(for: audio) : audio
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let marker = folder.appendingPathComponent("marker")
        try Data("keep".utf8).write(to: marker)
        let other = journal ? audio : DualChannelWriter.journalURL(for: audio)
        let original = Data("existing recording".utf8)
        try original.write(to: other)
        #expect(throws: (any Error).self) { _ = try DualChannelWriter(outputURL: audio) }
        #expect(try Data(contentsOf: other) == original)
        #expect(fm.fileExists(atPath: marker.path))
    }
}

extension CrashRecoveryTests {
    @Test("Cleanup removes a symlink only and recovery preserves a directory at the old audio path")
    func safeRecoveryCleanup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let staging = root.appendingPathComponent("staging")
        let folder = staging.appendingPathComponent("interrupted.m4a")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let marker = folder.appendingPathComponent("marker")
        let original = Data("keep".utf8)
        try original.write(to: marker)
        let link = staging.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: marker)
        try removeSingleFileIfPresent(link)
        #expect(!fm.fileExists(atPath: link.path))
        #expect(try Data(contentsOf: marker) == original)
        try Data(repeating: 1, count: 96_000).write(to: staging.appendingPathComponent("interrupted.seda-pcm"))
        let recovered = await RecordingRecovery.recoverInterruptedRecordings(
            stagingDirectory: staging, store: MeetingStore(baseDirectory: root.appendingPathComponent("store")))
        #expect(recovered.count == 1)
        #expect(try Data(contentsOf: marker) == original)
    }
}

extension CrashRecoveryTests {
    @Test("Failed duration verification preserves the journal and original until a verified retry")
    func retryAfterDurationFailure() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID()
        let journal = root.appendingPathComponent(id.uuidString + ".seda-pcm")
        let original = root.appendingPathComponent(id.uuidString + ".m4a")
        let pcm = Data(repeating: 1, count: 96_000)
        let unfinished = Data("unfinished".utf8)
        try pcm.write(to: journal)
        try unfinished.write(to: original)
        #expect(await DualChannelWriter.verifyPlayableAudio(at: original) == false)
        let store = MeetingStore(baseDirectory: root.appendingPathComponent("store"))
        for duration: Double? in [nil, 0.1] {
            let result = await RecordingRecovery.recoverInterruptedRecordings(
                stagingDirectory: root, store: store, readDuration: { _ in duration })
            #expect(result.isEmpty)
            #expect(try await store.listAll().isEmpty)
            #expect(try Data(contentsOf: journal) == pcm)
            #expect(try Data(contentsOf: original) == unfinished)
        }
        let start = Date(timeIntervalSince1970: 1_765_200_000)
        try await store.save(MeetingRecord(id: id, title: "Interrupted", startedAt: start, status: .recording))
        let verified = 0.512
        let retry = await RecordingRecovery.recoverInterruptedRecordings(
            stagingDirectory: root, store: store, readDuration: { _ in verified })
        let item = try #require(retry.first)
        #expect(item.meeting.id == id)
        #expect(item.meeting.startedAt == start)
        #expect(item.durationSeconds == verified)
        let saved = try #require(try await store.load(id: id))
        #expect(saved.durationSeconds == verified)
        let end = item.meeting.startedAt.addingTimeInterval(verified)
        #expect(item.meeting.endedAt == end)
        // MeetingStore serializes ISO 8601 timestamps to whole seconds.
        #expect(saved.endedAt == start)
        #expect(!fm.fileExists(atPath: journal.path))
        #expect(!fm.fileExists(atPath: original.path))
    }
}

extension CrashRecoveryTests {
    @Test("Finalization detects playable but short encoder output", arguments: [true, false])
    func shortEncoderOutput(journal: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let output = root.appendingPathComponent("capture.m4a")
        let writer = try DualChannelWriter(outputURL: output, enableCrashJournal: journal)
        let samples = [Float](repeating: 0.15, count: 48_123)
        writer.appendLeft(samples)
        writer.appendRight(samples)
        writer.flushJournalSync()

        // Substitute a valid short AAC clip while the encoder still owns the original open file.
        let short = try DualChannelWriter(outputURL: root.appendingPathComponent("short.m4a"))
        short.appendLeft(Array(samples.prefix(12_000)))
        let clip = try await short.finish()
        try fm.removeItem(at: output)
        try fm.moveItem(at: clip, to: output)
        if journal {
            let result = try await writer.finish()
            let duration = try #require(await DualChannelWriter.playableDuration(at: result))
            #expect(RecordingRecovery.matchesJournal(duration: duration, frames: UInt64(samples.count)))
            #expect(!fm.fileExists(atPath: writer.journalURL.path))
        } else {
            await #expect(throws: AudioCaptureError.self) { try await writer.finish() }
            #expect(await DualChannelWriter.verifyPlayableAudio(at: output))
        }
    }
}

extension CrashRecoveryTests {
    @Test("Failed replacement keeps the full journal and leaves no temporary encoder output")
    func blockedReplacement() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let output = root.appendingPathComponent("blocked.m4a")
        let writer = try DualChannelWriter(outputURL: output)
        writer.appendLeft([Float](repeating: 0.15, count: 48_000))
        writer.flushJournalSync()
        try fm.removeItem(at: output)
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        let marker = output.appendingPathComponent("marker")
        try Data([1]).write(to: marker)
        await #expect(throws: (any Error).self) { try await writer.finish() }
        #expect(try Data(contentsOf: marker) == Data([1]))
        #expect(try Data(contentsOf: writer.journalURL).count == 48_000 * 4)
        #expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == ["blocked.m4a", "blocked.seda-pcm"])
    }
}

extension CrashRecoveryTests {
    @Test(
        "Relaunch keeps the longer playable recording when journaling stopped early", arguments: [0, 24_000, 144_000])
    func longerRecording(journalFrames: Int) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let store = MeetingStore(baseDirectory: root.appendingPathComponent("store"))
        let id = UUID()
        let original = root.appendingPathComponent(id.uuidString + ".m4a")
        let writer = try DualChannelWriter(outputURL: original, enableCrashJournal: false)
        writer.appendLeft([Float](repeating: 0.2, count: 96_000))
        _ = try await writer.finish()
        let originalData = try Data(contentsOf: original)
        let journal = writer.journalURL
        try Data(repeating: 1, count: journalFrames * 4).write(to: journal)
        let stale = RecordingRecovery.rebuildURL(for: journal)
        let unrelated = root.appendingPathComponent("." + journal.lastPathComponent + ".rebuild-notes.m4a")
        try Data([1]).write(to: stale)
        try Data([2]).write(to: unrelated)
        let result = await RecordingRecovery.recoverInterruptedRecordings(stagingDirectory: root, store: store)
        let item = try #require(result.first)
        #expect(!fm.fileExists(atPath: stale.path))
        #expect(try Data(contentsOf: unrelated) == Data([2]))
        let saved = try #require(try await store.load(id: id))
        #expect(saved.audioPath == item.recoveredAudioURL.path)
        #expect(saved.durationSeconds == item.durationSeconds)
        #expect(!fm.fileExists(atPath: journal.path))
        if journalFrames < 96_000 {
            #expect(item.recoveredAudioURL == original)
            #expect(abs(item.durationSeconds - 2) < 0.05)
            #expect(try Data(contentsOf: original) == originalData)
        } else {
            #expect(abs(item.durationSeconds - 3) < 0.05)
            #expect(await DualChannelWriter.verifyPlayableAudio(at: item.recoveredAudioURL))
        }
    }
}
