@preconcurrency import AVFoundation
import Foundation
import Testing
import os

@testable import SedaCore

// Nine concurrent AVAssetReader calls stalled in this suite. The cause is unconfirmed.
@Suite("AudioChannelSplitter real stereo .m4a splitting", .serialized)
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
            let tone = (0..<24_000).map { value * Float(sin(2 * Double.pi * 440 * Double($0) / 48_000)) }
            writer.appendLeft(tone)
            writer.appendRight(tone.map { -$0 })
            writer.flushJournalSync()
        }
        let journal = try Data(contentsOf: writer.journalURL)
        #expect(journal.count == 48_000 * 4)
        #expect(journal.prefix(4) != journal.suffix(4))
        let result = try await writer.finish()
        let duration = try #require(await DualChannelWriter.playableDuration(at: result))
        #expect(abs(duration - 1) < 0.05)
        let file = try AVAudioFile(forReading: result)
        for (offset, amplitude) in [(12_000, Float(0.15)), (36_000, Float(0.35))] {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096))
            file.framePosition = AVAudioFramePosition(offset)
            try file.read(into: buffer)
            try #require(buffer.frameLength == 4096)
            let channels = try #require(buffer.floatChannelData)
            for channel in 0..<2 {
                let peak = (0..<4096).map { abs(channels[channel][$0]) }.max() ?? 0
                #expect(abs(peak - amplitude) < 0.05)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: writer.journalURL.path))
    }

    @Test("Repeated brief waits give way to journaling before the live buffer fills")
    func slowEncoder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("capture.m4a")
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let slow = EncoderBackpressure { _, input in
            let count = probes.withLock {
                $0 += 1
                return $0
            }
            return count.isMultiple(of: 2) && input.isReadyForMoreMediaData
        }
        let writer = try DualChannelWriter(outputURL: url, backpressure: slow)
        let samples = [Float](repeating: 0.2, count: 120_000)
        writer.appendLeft(samples)
        writer.appendRight(samples)
        writer.flushJournalSync()
        #expect(probes.withLock { $0 } == 1)
        #expect(try Data(contentsOf: writer.journalURL).count == samples.count * 4)
        let result = try await writer.finish()
        let duration = try #require(await DualChannelWriter.playableDuration(at: result))
        #expect(abs(duration - 2.5) < 0.05)
    }

    @Test(
        "A stalled second mono export removes both temporary tracks and preserves the source", arguments: [true, false])
    func stalledSecondTrack(cancel: Bool) async throws {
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
            if cancel { withUnsafeCurrentTask { $0?.cancel() } }
            return false
        }
        let splitter = AudioChannelSplitter(backpressure: stalled, temporaryRoot: dir)
        do {
            let tracks = try await Task { try await splitter.splitStereoToMonoTracks(audioURL: url) }.value
            tracks.cleanup()
            Issue.record("Stalled mono encoder reported success")
        } catch is CancellationError {
            #expect(cancel)
        } catch AudioCaptureError.assetWriterFailed(let reason) {
            #expect(!cancel)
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

extension AudioChannelSplitterTests {
    private func fragmentedPCM(_ lengths: [Int], allocate: Bool = true) throws -> CMBlockBuffer {
        var result: CMBlockBuffer?
        let created = CMBlockBufferCreateEmpty(
            allocator: nil, capacity: UInt32(lengths.count), flags: 0, blockBufferOut: &result)
        try #require(created == kCMBlockBufferNoErr)
        let block = try #require(result)
        for length in lengths {
            let status = CMBlockBufferAppendMemoryBlock(
                block, memoryBlock: nil, length: length, blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil, offsetToData: 0, dataLength: length,
                flags: allocate ? kCMBlockBufferAssureMemoryNowFlag : 0)
            try #require(status == kCMBlockBufferNoErr)
        }
        return block
    }

    @Test("Stereo frames survive Core Media splits inside a float and between channels")
    func fragmentedStereoFrames() throws {
        let expected: [Float] = [0.125, -0.75, -0.25, 0.5]
        let block = try fragmentedPCM([3, 9, 4])
        let status = expected.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(
                with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count)
        }
        try #require(status == kCMBlockBufferNoErr)
        try #require(!CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: 16))
        #expect(try AudioChannelSplitter.stereoSamples(block) == expected)
    }

    @Test("An unallocated stereo frame reports the Core Media copy failure")
    func unallocatedStereoFrame() throws {
        let block = try fragmentedPCM([8], allocate: false)
        let error = STTError.decodingFailed("Cannot read stereo audio (\(kCMBlockBufferUnallocatedBlockErr))")
        #expect(throws: error) {
            try AudioChannelSplitter.stereoSamples(block)
        }
    }

    @Test("Empty buffers have no samples and partial stereo frames fail decoding")
    func incompleteStereoFrames() throws {
        #expect(try AudioChannelSplitter.stereoSamples(nil).isEmpty)
        #expect(try AudioChannelSplitter.stereoSamples(fragmentedPCM([])).isEmpty)
        for length in [1, 4, 7, 9, 12] {
            let block = try fragmentedPCM([length])
            #expect(throws: STTError.decodingFailed("Incomplete stereo audio frame")) {
                try AudioChannelSplitter.stereoSamples(block)
            }
        }
    }
}

extension AudioChannelSplitterTests {
    @Test("Mono and stereo slices preserve frame timestamps and own their samples", arguments: [1, 2])
    func pcmSlice(channels: Int) throws {
        let format = try #require(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                channels: AVAudioChannelCount(channels), interleaved: channels == 2))
        var samples: [Float] = [1, 0.25, -0.25, 0.5, -0.5, 1]
        let buffer = try #require(PCMFrames.buffer(samples[1..<5], format: format, startFrame: 4096))
        samples[1] = 0
        #expect(CMSampleBufferGetNumSamples(buffer) == 4 / channels)
        #expect(CMSampleBufferGetPresentationTimeStamp(buffer) == CMTime(value: 4096, timescale: 48_000))
        let desc = try #require(CMSampleBufferGetFormatDescription(buffer))
        let stream = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(desc))
        #expect(stream.pointee.mChannelsPerFrame == channels)
        let block = try #require(CMSampleBufferGetDataBuffer(buffer))
        var actual = [Float](repeating: 0, count: 4)
        let status = actual.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
        }
        #expect(status == kCMBlockBufferNoErr)
        #expect(actual == [0.25, -0.25, 0.5, -0.5])
    }

    @Test("Stereo encoding requires a complete pair for each frame")
    func stereoFramePairs() throws {
        let pcm = PCMEncoding()
        let format = try #require(pcm.format(48_000, 2, true))
        for (left, right): ([Float], [Float]) in [([], []), ([1], []), ([1], [2, 3])] {
            #expect(pcm.stereoBuffer(left: left, right: right, format: format, startFrame: 0) == nil)
        }
        let sample = try #require(pcm.stereoBuffer(left: [1, 0.5], right: [-1, -0.5], format: format, startFrame: 7))
        #expect(CMSampleBufferGetPresentationTimeStamp(sample) == CMTime(value: 7, timescale: 48_000))
        let block = try #require(CMSampleBufferGetDataBuffer(sample))
        #expect(try AudioChannelSplitter.stereoSamples(block) == [1, -1, 0.5, -0.5])
    }

    enum MediaFailure: CaseIterable, Sendable {
        case allocation, missingBlock, copy, sample
    }

    @Test("Core Media errors stop encoding even when an output was populated", arguments: MediaFailure.allCases)
    func mediaFailure(failure: MediaFailure) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let system = PCMFrames.Operations()
        var ops = system
        var stages: [String] = []
        ops.allocate = { count, block in
            stages.append("allocate")
            if failure == .missingBlock { return noErr }
            let status = system.allocate(count, &block)
            #expect(status == noErr)
            #expect(block != nil)
            return failure == .allocation ? -1 : status
        }
        ops.copy = { bytes, block in
            stages.append("copy")
            return failure == .copy ? -1 : system.copy(bytes, block)
        }
        ops.makeSample = { block, format, count, time, sample in
            stages.append("sample")
            let status = system.makeSample(block, format, count, time, &sample)
            #expect(status == noErr)
            #expect(sample != nil)
            return -1
        }
        #expect(PCMFrames.buffer([0.5, -0.5], format: format, startFrame: 0, operations: ops) == nil)
        switch failure {
        case .allocation, .missingBlock: #expect(stages == ["allocate"])
        case .copy: #expect(stages == ["allocate", "copy"])
        case .sample: #expect(stages == ["allocate", "copy", "sample"])
        }
    }

    @Test("PCM encoding rejects empty, incomplete, planar stereo and mismatched sample formats")
    func invalidPCMFrames() throws {
        let stereo = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
        let planar = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let integer = try #require(
            AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: false))
        #expect(PCMFrames.buffer([], format: stereo, startFrame: 0) == nil)
        #expect(PCMFrames.buffer([1], format: stereo, startFrame: 0) == nil)
        #expect(PCMFrames.buffer([1, 2], format: planar, startFrame: 0) == nil)
        #expect(PCMFrames.buffer([1, 2], format: integer, startFrame: 0) == nil)
    }
}

extension AudioChannelSplitterTests {
    enum Failure: CaseIterable, Sendable {
        case input, start, append, finish

        var encoder: AACEncoder {
            var encoder = AACEncoder()
            switch self {
            case .input: encoder.canAdd = { _, _ in false }
            case .start: encoder.start = { _ in false }
            case .append: encoder.append = { _, _ in false }
            case .finish: encoder.finish = { $0.cancelWriting() }
            }
            return encoder
        }
    }

    private func stereoFixture(at source: URL) async throws -> Data {
        let writer = try DualChannelWriter(outputURL: source, enableCrashJournal: false)
        let samples = (0..<12000).map { Float(sin(Double($0) * 0.05) * 0.3) }
        writer.appendLeft(samples)
        writer.appendRight(samples)
        _ = try await writer.finish()
        return try Data(contentsOf: source)
    }

    @Test("A rejected mono export removes temporary files and keeps the recording", arguments: Failure.allCases)
    func rejectedMonoExport(failure: Failure) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.m4a")
        let original = try await stereoFixture(at: source)
        let splitter = AudioChannelSplitter(
            backpressure: EncoderBackpressure(), temporaryRoot: dir, encoder: failure.encoder)
        do {
            _ = try await splitter.splitStereoToMonoTracks(audioURL: source)
            Issue.record("Failed mono export returned tracks")
        } catch AudioCaptureError.writerInitializationFailed(let message) {
            #expect(failure == .input)
            #expect(message == "Cannot add mono AAC input")
        } catch AudioCaptureError.assetWriterFailed(let message) {
            switch failure {
            case .start: #expect(message == "Cannot start mono encoder")
            case .append: #expect(message == "Cannot append mono audio")
            case .finish: #expect(message == "Cannot finish mono audio")
            case .input: Issue.record("Expected an input initialization failure")
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["source.m4a"])
        #expect(try Data(contentsOf: source) == original)
    }

    @Test("Capture reports rejected input and failed startup", arguments: [Failure.input, .start])
    func rejectedCapture(failure: Failure) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            _ = try DualChannelWriter(
                outputURL: dir.appendingPathComponent("test.m4a"), enableCrashJournal: false,
                backpressure: EncoderBackpressure(), encoder: failure.encoder)
            Issue.record("Failed capture returned a writer")
        } catch AudioCaptureError.writerInitializationFailed(let message) {
            #expect(failure == .input)
            #expect(message == "Cannot add AAC audio input to AVAssetWriter")
        } catch AudioCaptureError.assetWriterFailed(let message) {
            #expect(failure == .start)
            #expect(message == "Unknown startWriting error")
        }
    }

    @Test("A missing stereo format prevents capture from starting")
    func rejectedStereoFormat() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let output = dir.appendingPathComponent("capture.m4a")
        let journal = DualChannelWriter.journalURL(for: output)
        try Data([1, 2]).write(to: output)
        try Data([3, 4]).write(to: journal)
        var pcm = PCMEncoding()
        pcm.format = { rate, channels, interleaved in
            #expect(rate == 48_000)
            #expect(channels == 2)
            #expect(interleaved)
            return nil
        }
        do {
            _ = try DualChannelWriter(
                outputURL: output, backpressure: EncoderBackpressure(), pcm: pcm)
            Issue.record("Capture started without a stereo format")
        } catch AudioCaptureError.writerInitializationFailed(let message) {
            #expect(message == "Failed to build 48kHz stereo Float32 format")
        }
        #expect(try Data(contentsOf: journal) == Data([3, 4]))
        #expect(try Data(contentsOf: output) == Data([1, 2]))
    }

    @Test("A rejected buffer or live append recovers playable audio from the journal", arguments: [true, false])
    func rejectedCaptureAppend(bufferFailure: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("capture.m4a")
        let rejected = OSAllocatedUnfairLock(initialState: false)
        var encoder = AACEncoder()
        var pcm = PCMEncoding()
        if bufferFailure {
            pcm.buffer = { _, _, _ in
                rejected.withLock { $0 = true }
                return nil
            }
        } else {
            encoder.append = { _, _ in
                rejected.withLock { $0 = true }
                return false
            }
        }
        let writer = try DualChannelWriter(
            outputURL: url, backpressure: EncoderBackpressure(), encoder: encoder, pcm: pcm)
        let tone = (0..<24000).map { Float(sin(Double($0) * 0.05) * 0.3) }
        writer.appendLeft(tone)
        writer.appendRight(tone)
        let output = try await writer.finish()
        #expect(rejected.withLock { $0 })
        let duration = try #require(await DualChannelWriter.playableDuration(at: output))
        #expect(!FileManager.default.fileExists(atPath: writer.journalURL.path))
        #expect(abs(duration - 0.5) < 0.05)
    }
}

extension AudioChannelSplitterTests {
    @Test("A composition without an audio track cannot be split")
    func missingTrack() async {
        await #expect(throws: STTError.emptyAudio) {
            try await AudioChannelSplitter().split(asset: AVMutableComposition())
        }
    }

    @Test("A reader that cannot start never requests a sample")
    func failedReaderStart() {
        #expect(throws: STTError.emptyAudio) {
            try AudioChannelSplitter.decode(
                started: false,
                next: {
                    Issue.record("Read attempted before startup")
                    return nil
                }, finalState: { (false, nil) })
        }
    }

    @Test("Stereo decoding preserves frame order and computes RMS across unequal buffers")
    func decodedStereoValues() throws {
        let format = try #require(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
        let first = try #require(PCMFrames.buffer([1, -0.5, 0.25, 0], format: format, startFrame: 0))
        let second = try #require(PCMFrames.buffer([-0.75, 0.5], format: format, startFrame: 2))
        var buffers = [first, second].makeIterator()
        let decoded = try AudioChannelSplitter.decode(
            started: true, next: { buffers.next() }, finalState: { (true, nil) })
        #expect(decoded.left == [1, 0.25, -0.75])
        #expect(decoded.right == [-0.5, 0, 0.5])
        #expect(abs(decoded.leftRMS - sqrt(Float(1.625 / 3))) < 0.000001)
        #expect(abs(decoded.rightRMS - sqrt(Float(0.5 / 3))) < 0.000001)
    }

    @Test("A partial read propagates its error instead of exporting truncated audio")
    func interruptedReader() throws {
        let format = try #require(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
        let sample = try #require(PCMFrames.buffer([1, -1], format: format, startFrame: 0))
        var calls = 0
        #expect(throws: STTError.decodingFailed("interrupted")) {
            try AudioChannelSplitter.decode(
                started: true,
                next: {
                    calls += 1
                    return calls == 1 ? sample : nil
                }, finalState: { (false, STTError.decodingFailed("interrupted")) })
        }
        #expect(calls == 2)
        #expect(throws: STTError.emptyAudio) {
            try AudioChannelSplitter.decode(started: true, next: { nil }, finalState: { (false, nil) })
        }
    }

    @Test("Clean EOF without frames produces two empty channels with zero energy")
    func emptyReader() throws {
        let decoded = try AudioChannelSplitter.decode(started: true, next: { nil }, finalState: { (true, nil) })
        #expect(decoded.left.isEmpty && decoded.right.isEmpty)
        #expect(decoded.leftRMS == 0 && decoded.rightRMS == 0)
    }

    @Test("Failed mono format or buffer creation preserves the original recording", arguments: [true, false])
    func failedPCMConversion(formatFailure: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.m4a")
        let original = try await stereoFixture(at: source)
        var pcm = PCMEncoding()
        if formatFailure { pcm.format = { _, _, _ in nil } } else { pcm.buffer = { _, _, _ in nil } }
        let splitter = AudioChannelSplitter(backpressure: EncoderBackpressure(), temporaryRoot: dir, pcm: pcm)
        await #expect(throws: STTError.emptyAudio) {
            try await splitter.splitStereoToMonoTracks(audioURL: source)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["source.m4a"])
        #expect(try Data(contentsOf: source) == original)
    }
}

extension AudioChannelSplitterTests {
    enum JournalFailure: CaseIterable, Sendable {
        case write, sync, close
    }

    @Test("A full-sized journal with an I/O error is retained, never promoted", arguments: JournalFailure.allCases)
    func unreliableJournal(failure: JournalFailure) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("capture.m4a")
        var encoder = AACEncoder()
        encoder.append = { _, _ in false }
        // Fail after the bytes reach disk so a size check alone cannot pass this test.
        var io = JournalIO()
        switch failure {
        case .write:
            io.write = { handle, data in
                try handle.write(contentsOf: data)
                throw CocoaError(.fileWriteUnknown)
            }
        case .sync:
            io.sync = { _ in throw CocoaError(.fileWriteUnknown) }
        case .close:
            io.close = { handle in
                try handle.close()
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let writer = try DualChannelWriter(
            outputURL: url, backpressure: EncoderBackpressure(), encoder: encoder, journalIO: io)
        let tone = (0..<24000).map { Float(sin(Double($0) * 0.05) * 0.3) }
        writer.appendLeft(tone)
        writer.appendRight(tone)
        do {
            _ = try await writer.finish()
            Issue.record("An unreliable journal was accepted")
        } catch AudioCaptureError.assetWriterFailed(let message) {
            #expect(message == "Incomplete audio journal retained for recovery")
        }
        let retained = try Data(contentsOf: writer.journalURL)
        #expect(retained.count == tone.count * 4)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(Set(files).isSubset(of: [url.lastPathComponent, writer.journalURL.lastPathComponent]))
    }
}
