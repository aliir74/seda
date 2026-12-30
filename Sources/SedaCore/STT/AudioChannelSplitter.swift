@preconcurrency import AVFoundation
import Foundation

public struct SplitAudioTracks: Sendable {
    public let leftURL: URL?
    public let rightURL: URL?
    public let durationSeconds: TimeInterval
    public let tempDirectory: URL

    public func cleanup() {
        try? FileManager.default.removeItem(at: tempDirectory)
    }
}

public protocol AudioSplitting: Sendable {
    func splitStereoToMonoTracks(audioURL: URL) async throws -> SplitAudioTracks
}

/// Splits a stereo `.m4a` (L = local mic, R = remote system audio) into two temporary mono `.m4a` files
/// so ElevenLabs Scribe v2 can run `diarize=false` on Ch0 and `diarize=true` on Ch1 (avoiding the
/// mutually-exclusive `use_multi_channel` + `diarize` API limitation while preserving 3+ speaker diarization).
public struct AudioChannelSplitter: AudioSplitting {
    private static let silenceThresholdRMS: Float = 0.0002

    private let backpressure: EncoderBackpressure
    private let temporaryRoot: URL
    private let encoder: AACEncoder
    private let pcm: MonoPCM

    struct MonoPCM: Sendable {
        var format: @Sendable (Double) -> AVAudioFormat? = {
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: $0, channels: 1, interleaved: false)
        }
        var buffer: @Sendable (ArraySlice<Float>, AVAudioFormat, Int64) -> CMSampleBuffer? = {
            PCMFrames.buffer($0, format: $1, startFrame: $2)
        }
    }

    public init() {
        self.init(backpressure: EncoderBackpressure(), temporaryRoot: FileManager.default.temporaryDirectory)
    }

    init(
        backpressure: EncoderBackpressure, temporaryRoot: URL, encoder: AACEncoder = AACEncoder(),
        pcm: MonoPCM = MonoPCM()
    ) {
        self.backpressure = backpressure
        self.temporaryRoot = temporaryRoot
        self.encoder = encoder
        self.pcm = pcm
    }

    // A Core Media block can span multiple allocations, even within a frame.
    // Copy into aligned storage instead of assuming the first pointer spans it all.
    static func stereoSamples(_ block: CMBlockBuffer?) throws -> [Float] {
        guard let block else { return [] }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return [] }
        guard length.isMultiple(of: 2 * MemoryLayout<Float>.size) else {
            throw STTError.decodingFailed("Incomplete stereo audio frame")
        }
        var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
        let status = samples.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else {
            throw STTError.decodingFailed("Cannot read stereo audio (\(status))")
        }
        return samples
    }

    public func splitStereoToMonoTracks(audioURL: URL) async throws -> SplitAudioTracks {
        try await split(asset: AVURLAsset(url: audioURL))
    }

    func split(asset: AVAsset) async throws -> SplitAudioTracks {
        let duration = try await asset.load(.duration).seconds
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw STTError.emptyAudio
        }

        let reader = try AVAssetReader(asset: asset)
        let sampleRate: Double = 48_000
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
        let (leftSamples, rightSamples, leftRMS, rightRMS) = try Self.decode(
            started: reader.startReading(), next: { output.copyNextSampleBuffer() },
            finalState: { (reader.status == .completed, reader.error) })
        let tempDir = temporaryRoot.appendingPathComponent(
            "seda-split-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: tempDir) } }
        var leftURL: URL?
        var rightURL: URL?

        if leftRMS > Self.silenceThresholdRMS {
            let url = tempDir.appendingPathComponent("ch0-local.m4a")
            try await writeMonoM4A(samples: leftSamples, sampleRate: sampleRate, to: url)
            leftURL = url
        }
        if rightRMS > Self.silenceThresholdRMS {
            let url = tempDir.appendingPathComponent("ch1-remote.m4a")
            try await writeMonoM4A(samples: rightSamples, sampleRate: sampleRate, to: url)
            rightURL = url
        }

        completed = true
        return SplitAudioTracks(leftURL: leftURL, rightURL: rightURL, durationSeconds: duration, tempDirectory: tempDir)
    }

    // A nil sample marks both EOF and a failed read. Check the final state before exporting either channel.
    static func decode(
        started: Bool, next: () -> CMSampleBuffer?,
        finalState: () -> (completed: Bool, error: Error?)
    ) throws -> (left: [Float], right: [Float], leftRMS: Float, rightRMS: Float) {
        guard started else {
            throw STTError.emptyAudio
        }

        var leftSamples: [Float] = []
        var rightSamples: [Float] = []
        var leftEnergy: Double = 0
        var rightEnergy: Double = 0

        while let sb = next() {
            let floats = try AudioChannelSplitter.stereoSamples(CMSampleBufferGetDataBuffer(sb))
            for i in stride(from: 0, to: floats.count - 1, by: 2) {
                let l = floats[i]
                let r = floats[i + 1]
                leftSamples.append(l)
                rightSamples.append(r)
                leftEnergy += Double(l * l)
                rightEnergy += Double(r * r)
            }
        }

        let state = finalState()
        guard state.completed else { throw state.error ?? STTError.emptyAudio }
        let leftRMS = leftSamples.isEmpty ? 0 : Float(sqrt(leftEnergy / Double(leftSamples.count)))
        let rightRMS = rightSamples.isEmpty ? 0 : Float(sqrt(rightEnergy / Double(rightSamples.count)))

        return (leftSamples, rightSamples, leftRMS, rightRMS)
    }

    private func writeMonoM4A(samples: [Float], sampleRate: Double, to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard encoder.canAdd(writer, input) else {
            throw AudioCaptureError.writerInitializationFailed("Cannot add mono AAC input")
        }
        writer.add(input)
        guard encoder.start(writer) else {
            throw writer.error ?? AudioCaptureError.assetWriterFailed("Cannot start mono encoder")
        }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)

        guard let format = pcm.format(sampleRate)
        else { throw STTError.emptyAudio }

        let chunkSize = 4096
        for start in stride(from: 0, to: samples.count, by: chunkSize) {
            let end = min(start + chunkSize, samples.count)
            guard let sb = pcm.buffer(samples[start..<end], format, Int64(start))
            else { throw STTError.emptyAudio }
            try Task.checkCancellation()
            let deadline = ContinuousClock.now + backpressure.timeout
            while try backpressure.shouldWait(writer, input, until: deadline) {
                try await Task.sleep(for: .milliseconds(2))
            }
            guard encoder.append(input, sb) else {
                throw writer.error ?? AudioCaptureError.assetWriterFailed("Cannot append mono audio")
            }
        }

        input.markAsFinished()
        await encoder.finish(writer)
        guard writer.status == .completed else {
            throw writer.error ?? AudioCaptureError.assetWriterFailed("Cannot finish mono audio")
        }
    }
}
