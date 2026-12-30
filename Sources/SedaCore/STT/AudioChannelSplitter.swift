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

    public init() {
        self.init(backpressure: EncoderBackpressure(), temporaryRoot: FileManager.default.temporaryDirectory)
    }

    init(backpressure: EncoderBackpressure, temporaryRoot: URL) {
        self.backpressure = backpressure
        self.temporaryRoot = temporaryRoot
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
        let asset = AVURLAsset(url: audioURL)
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
        guard reader.startReading() else {
            throw STTError.emptyAudio
        }

        var leftSamples: [Float] = []
        var rightSamples: [Float] = []
        var leftEnergy: Double = 0
        var rightEnergy: Double = 0

        while let sb = output.copyNextSampleBuffer() {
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

        guard reader.status == .completed else { throw reader.error ?? STTError.emptyAudio }
        let tempDir = temporaryRoot.appendingPathComponent(
            "seda-split-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: tempDir) } }
        let leftRMS = leftSamples.isEmpty ? 0 : Float(sqrt(leftEnergy / Double(leftSamples.count)))
        let rightRMS = rightSamples.isEmpty ? 0 : Float(sqrt(rightEnergy / Double(rightSamples.count)))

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
        guard writer.canAdd(input) else {
            throw AudioCaptureError.writerInitializationFailed("Cannot add mono AAC input")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? AudioCaptureError.assetWriterFailed("Cannot start mono encoder")
        }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)

        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        var asbd = format.streamDescription.pointee
        var fmtDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
            magicCookie: nil, extensions: nil, formatDescriptionOut: &fmtDesc)
        guard let fmtDesc else { throw STTError.emptyAudio }

        let chunkSize = 4096
        var frameOffset: Int64 = 0
        for start in stride(from: 0, to: samples.count, by: chunkSize) {
            let end = min(start + chunkSize, samples.count)
            let slice = Array(samples[start..<end])
            let byteCount = slice.count * MemoryLayout<Float>.size

            var blockBuffer: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &blockBuffer
            )
            guard let blockBuffer else { throw STTError.emptyAudio }
            let copied = slice.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(
                    with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: byteCount)
            }

            guard copied == kCMBlockBufferNoErr else { throw STTError.emptyAudio }
            var sb: CMSampleBuffer?
            let pts = CMTime(value: frameOffset, timescale: CMTimeScale(sampleRate))
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                formatDescription: fmtDesc,
                sampleCount: slice.count,
                presentationTimeStamp: pts,
                packetDescriptions: nil,
                sampleBufferOut: &sb
            )
            frameOffset += Int64(slice.count)
            guard let sb else { throw STTError.emptyAudio }
            try Task.checkCancellation()
            let deadline = ContinuousClock.now + backpressure.timeout
            while try backpressure.shouldWait(writer, input, until: deadline) {
                try await Task.sleep(for: .milliseconds(2))
            }
            guard input.append(sb) else {
                throw writer.error ?? AudioCaptureError.assetWriterFailed("Cannot append mono audio")
            }
        }

        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? AudioCaptureError.assetWriterFailed("Cannot finish mono audio")
        }
    }
}
