@preconcurrency import AVFoundation
import Foundation
import Testing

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
