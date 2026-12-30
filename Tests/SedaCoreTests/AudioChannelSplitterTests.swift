@preconcurrency import AVFoundation
import Foundation
import Testing
import os

@testable import SedaCore

@Suite("AudioChannelSplitter real stereo .m4a splitting")
struct AudioChannelSplitterTests {
    @Test("Splits stereo .m4a with audible L and R into two valid mono tracks and cleans up")
    func splitsAudibleStereoTracks() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let stereoURL = tmpDir.appendingPathComponent("stereo.m4a")

        let writer = try DualChannelWriter(outputURL: stereoURL, enableCrashJournal: false)
        let sr = DualChannelWriter.sampleRate
        let frames = Int(sr * 0.5)
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let t = Double(i) / sr
            left[i] = Float(sin(2.0 * .pi * 440.0 * t) * 0.4)
            right[i] = Float(sin(2.0 * .pi * 880.0 * t) * 0.4)
        }
        writer.appendLeft(left)
        writer.appendRight(right)
        _ = try await writer.finish()

        let split = try await AudioChannelSplitter().splitStereoToMonoTracks(audioURL: stereoURL)
        let lURL = try #require(split.leftURL)
        let rURL = try #require(split.rightURL)
        #expect(await DualChannelWriter.verifyPlayableAudio(at: lURL))
        #expect(await DualChannelWriter.verifyPlayableAudio(at: rURL))
        #expect(split.durationSeconds >= 0.45)

        split.cleanup()
        #expect(!FileManager.default.fileExists(atPath: split.tempDirectory.path))
    }

    @Test("Skips silent Right channel and preserves audible Left channel")
    func skipsSilentChannel() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let stereoURL = tmpDir.appendingPathComponent("left-only.m4a")

        let writer = try DualChannelWriter(outputURL: stereoURL, enableCrashJournal: false)
        let frames = Int(DualChannelWriter.sampleRate * 0.4)
        let left = (0..<frames).map { Float(sin(Double($0) * 0.05) * 0.3) }
        let right = [Float](repeating: 0, count: frames)
        writer.appendLeft(left)
        writer.appendRight(right)
        _ = try await writer.finish()

        let split = try await AudioChannelSplitter().splitStereoToMonoTracks(audioURL: stereoURL)
        defer { split.cleanup() }
        #expect(split.leftURL != nil)
        #expect(split.rightURL == nil)
    }

    @Test("Returns nil tracks when both channels are silent")
    func bothChannelsSilent() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let stereoURL = tmpDir.appendingPathComponent("silent.m4a")

        let writer = try DualChannelWriter(outputURL: stereoURL, enableCrashJournal: false)
        let frames = Int(DualChannelWriter.sampleRate * 0.3)
        let zeros = [Float](repeating: 0, count: frames)
        writer.appendLeft(zeros)
        writer.appendRight(zeros)
        _ = try await writer.finish()

        let split = try await AudioChannelSplitter().splitStereoToMonoTracks(audioURL: stereoURL)
        defer { split.cleanup() }
        #expect(split.leftURL == nil)
        #expect(split.rightURL == nil)
    }
}

extension AudioChannelSplitterTests {
    @Test("A stalled stereo encoder keeps journaling and rebuilds both early and late frames")
    func stalledEncoder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("capture.m4a")
        let stalled = EncoderBackpressure(timeout: .milliseconds(10), ready: { _, _ in false })
        let writer = try DualChannelWriter(outputURL: url, backpressure: stalled)
        for value: Float in [0.15, 0.35] {
            writer.appendLeft(Array(repeating: value, count: 24_000))
            writer.appendRight(Array(repeating: -value, count: 24_000))
            writer.flushJournalSync()
        }
        let journal = try Data(contentsOf: writer.journalURL)
        #expect(journal.count == 48_000 * 4)
        #expect(journal.prefix(4) != journal.suffix(4))
        let result = try await writer.finish()
        let duration = try #require(await DualChannelWriter.playableDuration(at: result))
        #expect(abs(duration - 1) < 0.05)
        #expect(!FileManager.default.fileExists(atPath: writer.journalURL.path))
    }

    @Test("A stalled second mono export removes both temporary tracks and preserves the source")
    func stalledSecondTrack() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("capture.m4a")
        let writer = try DualChannelWriter(outputURL: url)
        let tone = (0..<24_000).map { Float(sin(Double($0) * 0.05) * 0.3) }
        writer.appendLeft(tone)
        writer.appendRight(tone)
        _ = try await writer.finish()
        let reachedSecond = OSAllocatedUnfairLock(initialState: false)
        let stalled = EncoderBackpressure(timeout: .milliseconds(500)) { writer, input in
            guard writer.outputURL.lastPathComponent == "ch1-remote.m4a" else { return input.isReadyForMoreMediaData }
            reachedSecond.withLock { $0 = true }
            return false
        }
        let splitter = AudioChannelSplitter(backpressure: stalled, temporaryRoot: dir)
        do {
            let tracks = try await splitter.splitStereoToMonoTracks(audioURL: url)
            tracks.cleanup()
            Issue.record("Stalled mono encoder reported success")
        } catch AudioCaptureError.assetWriterFailed(let reason) {
            #expect(reason == "Audio encoder timed out")
        }
        #expect(reachedSecond.withLock { $0 })
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["capture.m4a"])
        #expect(await DualChannelWriter.verifyPlayableAudio(at: url))
    }
}

extension AudioChannelSplitterTests {
    @Test("An inactive encoder fails immediately even when the deadline is far away")
    func inactiveEncoder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let writer = try AVAssetWriter(outputURL: dir.appendingPathComponent("inactive.m4a"), fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
        do {
            _ = try EncoderBackpressure().shouldWait(writer, input, until: .now + .seconds(60))
            Issue.record("Inactive writer accepted")
        } catch AudioCaptureError.assetWriterFailed(let reason) {
            #expect(reason == "Audio encoder stopped")
        }
    }

    @Test("A stalled writer without a journal reports failure instead of returning partial audio")
    func stalledWithoutJournal() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = try DualChannelWriter(
            outputURL: dir.appendingPathComponent("capture.m4a"),
            enableCrashJournal: false, backpressure: EncoderBackpressure(timeout: .zero, ready: { _, _ in false }))
        writer.appendLeft(Array(repeating: 0.2, count: 24_000))
        await #expect(throws: AudioCaptureError.self) { try await writer.finish() }
        #expect(!FileManager.default.fileExists(atPath: writer.journalURL.path))
    }
}
