@preconcurrency import AVFoundation
import Foundation
import Testing

@testable import SedaCore

@Suite("DualChannelWriter stereo AAC encoding")
struct DualChannelWriterTests {
    @Test func pauseExcludesBothChannelsFromJournal() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try DualChannelWriter(outputURL: url)
        for paused in [false, true, false] {
            writer.setPaused(paused, discardBoundaryBuffers: true)
            writer.appendLeft([1])
            writer.appendRight([1])
            let samples = [Float](repeating: paused ? 1 : 0, count: 4096)
            writer.appendLeft(samples)
            writer.appendRight(samples)
        }
        writer.flushJournalSync()
        let data = try Data(contentsOf: writer.journalURL)
        #expect(data.count == 8192 * 4)
        #expect(data.allSatisfy { $0 == 0 })
        _ = try await writer.finish()
    }

    @Test("Writes valid stereo .m4a with isolated 440Hz Left and 880Hz Right channels")
    func writesIsolatedStereoM4A() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let outURL = tmpDir.appendingPathComponent("stereo-test.m4a")

        let writer = try DualChannelWriter(outputURL: outURL)
        let sampleRate = DualChannelWriter.sampleRate
        let totalFrames = Int(sampleRate * 1.0)  // 1 second
        let chunk = 2048

        for offset in stride(from: 0, to: totalFrames, by: chunk) {
            let count = min(chunk, totalFrames - offset)
            var left = [Float](repeating: 0, count: count)
            var right = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let t = Double(offset + i) / sampleRate
                left[i] = Float(sin(2.0 * .pi * 440.0 * t) * 0.4)
                right[i] = Float(sin(2.0 * .pi * 880.0 * t) * 0.4)
            }
            writer.appendLeft(left)
            writer.appendRight(right)
        }

        let finishedURL = try await writer.finish()
        #expect(FileManager.default.fileExists(atPath: finishedURL.path))

        // Decode with AVAssetReader and verify 2 channels + frequency separation (zero-crossing rate)
        let asset = AVURLAsset(url: finishedURL)
        let duration = try await asset.load(.duration).seconds
        #expect(duration >= 0.95 && duration <= 1.15)  // accounts for AAC priming padding

        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try #require(tracks.first)

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 2,
            AVSampleRateKey: sampleRate,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        reader.add(output)
        #expect(reader.startReading())

        var decodedLeft: [Float] = []
        var decodedRight: [Float] = []
        while let sb = output.copyNextSampleBuffer() {
            let floats = try AudioChannelSplitter.stereoSamples(CMSampleBufferGetDataBuffer(sb))
            for i in stride(from: 0, to: floats.count - 1, by: 2) {
                decodedLeft.append(floats[i])
                decodedRight.append(floats[i + 1])
            }
        }

        // Trim priming/trailing padding (use middle 0.5s) and verify zero-crossing frequency ratio (~2x)
        let startIdx = min(decodedLeft.count / 4, decodedLeft.count)
        let endIdx = min(startIdx + Int(sampleRate * 0.5), decodedLeft.count)
        let lSlice = Array(decodedLeft[startIdx..<endIdx])
        let rSlice = Array(decodedRight[startIdx..<endIdx])

        let lFreq = estimateFrequencyHz(samples: lSlice, sampleRate: sampleRate)
        let rFreq = estimateFrequencyHz(samples: rSlice, sampleRate: sampleRate)
        #expect(abs(lFreq - 440.0) < 25.0)
        #expect(abs(rFreq - 880.0) < 35.0)
    }

    private func estimateFrequencyHz(samples: [Float], sampleRate: Double) -> Double {
        guard samples.count > 2 else { return 0 }
        var crossings = 0
        for i in 1..<samples.count {
            if (samples[i - 1] <= 0 && samples[i] > 0) || (samples[i - 1] >= 0 && samples[i] < 0) {
                crossings += 1
            }
        }
        let duration = Double(samples.count) / sampleRate
        return (Double(crossings) / 2.0) / duration
    }
}

extension DualChannelWriterTests {
    @Test("A single active channel keeps draining beyond the four-second buffer", arguments: [true, false])
    func oneSidedCapture(left: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try DualChannelWriter(outputURL: root.appendingPathComponent("single.m4a"))
        writer.appendLeft([])
        writer.appendRight([])
        let append = left ? writer.appendLeft : writer.appendRight
        let samples = [Float](repeating: 0.5, count: 2048)
        var stalled = false
        for batch in 0..<4 {
            for _ in 0..<32 { append(samples) }
            if stalled { continue }
            // Wait for the live drain, without forcing a flush that could hide a stalled queue.
            let deadline = ContinuousClock.now + .seconds(5)
            let minimum = Double((batch + 1) * 32 - 3) * 2048 / DualChannelWriter.sampleRate
            while writer.levelSnapshot().durationSeconds < minimum && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            if writer.levelSnapshot().durationSeconds < minimum {
                Issue.record("The active channel stopped draining")
                stalled = true
            }
        }
        writer.flushJournalSync()
        let pcm = try Data(contentsOf: writer.journalURL)
        #expect(pcm.count == 128 * 2048 * 4)
        let expected: [Int16] = left ? [16383, 0] : [0, 16383]
        let correct = pcm.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).enumerated().allSatisfy { $0.element == expected[$0.offset % 2] }
        }
        #expect(correct)
        let output = try await writer.finish()
        #expect(await DualChannelWriter.verifyPlayableAudio(at: output))
    }
}

extension DualChannelWriterTests {
    @Test("Large first buffers retain their stereo partner in either arrival order", arguments: [true, false])
    func largeStereoPair(leftFirst: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try DualChannelWriter(outputURL: root.appendingPathComponent("paired.m4a"))
        let left = [Float](repeating: 0.5, count: 16384)
        let right = [Float](repeating: -0.5, count: 16384)
        if leftFirst {
            writer.appendLeft(left)
            writer.appendRight(right)
        } else {
            writer.appendRight(right)
            writer.appendLeft(left)
        }
        writer.flushJournalSync()
        let pcm = try Data(contentsOf: writer.journalURL)
        #expect(pcm.count == left.count * 4)
        let aligned = pcm.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).enumerated().allSatisfy {
                $0.element == ($0.offset.isMultiple(of: 2) ? 16383 : -16383)
            }
        }
        #expect(aligned)
        _ = try await writer.finish()
    }
}

extension DualChannelWriterTests {
    @Test("An oversized stereo callback keeps the newest four seconds in channel order")
    func oversizedStereoCallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try DualChannelWriter(outputURL: root.appendingPathComponent("oversized.m4a"))
        let limit = Int(DualChannelWriter.sampleRate * 4)
        let prefix = [Float](repeating: 0.75, count: 137)
        writer.appendLeft(prefix + [Float](repeating: 0.5, count: limit))
        writer.appendRight(prefix + [Float](repeating: -0.5, count: limit))
        writer.flushJournalSync()
        let pcm = try Data(contentsOf: writer.journalURL)
        #expect(pcm.count == limit * 4)
        #expect(writer.levelSnapshot().durationSeconds == 4)
        let aligned = pcm.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).enumerated().allSatisfy {
                $0.element == ($0.offset.isMultiple(of: 2) ? 16383 : -16383)
            }
        }
        #expect(aligned)
        _ = try await writer.finish()
    }

    @Test("A second callback displaces only the oldest pending frames", arguments: [true, false])
    func partialBufferOverflow(left: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try DualChannelWriter(outputURL: root.appendingPathComponent("overflow.m4a"))
        let limit = Int(DualChannelWriter.sampleRate * 4)
        let append = left ? writer.appendLeft : writer.appendRight
        append([0.75, 0.75, 0.5, 0.5])
        append([Float](repeating: -0.5, count: limit - 2))
        writer.flushJournalSync()
        let pcm = try Data(contentsOf: writer.journalURL)
        #expect(pcm.count == limit * 4)
        let retained = pcm.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).enumerated().allSatisfy { index, sample in
                if index.isMultiple(of: 2) != left { return sample == 0 }
                return sample == (index < 4 ? 16383 : -16383)
            }
        }
        #expect(retained)
        _ = try await writer.finish()
    }
}
