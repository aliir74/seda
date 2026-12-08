@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import os

public enum AudioCaptureError: Error, LocalizedError {
    case writerInitializationFailed(String)
    case assetWriterFailed(String)
    case tapCreationFailed(OSStatus)
    case aggregateDeviceFailed(OSStatus)
    case ioProcFailed(OSStatus)
    case engineAlreadyRunning
    case notRecording

    public var errorDescription: String? {
        switch self {
        case .writerInitializationFailed(let msg): return "Audio writer init failed: \(msg)"
        case .assetWriterFailed(let msg): return "AVAssetWriter failed: \(msg)"
        case .tapCreationFailed(let status): return "Core Audio process tap failed (OSStatus \(status))"
        case .aggregateDeviceFailed(let status): return "Aggregate audio device creation failed (OSStatus \(status))"
        case .ioProcFailed(let status): return "Core Audio IOProc failed (OSStatus \(status))"
        case .engineAlreadyRunning: return "Audio capture engine is already running"
        case .notRecording: return "Audio capture engine is not recording"
        }
    }
}

public struct AudioLevelSnapshot: Sendable, Equatable {
    public let micRMS: Float
    public let systemRMS: Float
    public let durationSeconds: TimeInterval
    public let possibleSystemAudioPermissionDenied: Bool

    public init(
        micRMS: Float = 0,
        systemRMS: Float = 0,
        durationSeconds: TimeInterval = 0,
        possibleSystemAudioPermissionDenied: Bool = false
    ) {
        self.micRMS = micRMS
        self.systemRMS = systemRMS
        self.durationSeconds = durationSeconds
        self.possibleSystemAudioPermissionDenied = possibleSystemAudioPermissionDenied
    }
}

/// Real-time-safe stereo `.m4a` (48kHz AAC) writer that interleaves Left (local mic) and Right (system audio)
/// mono 48kHz Float32 sample streams with lock-guarded ring buffers and serial drain queue.
public final class DualChannelWriter: @unchecked Sendable {
    public static let sampleRate: Double = 48_000
    private static let chunkFrames: Int = 2048
    private static let maxBufferedFrames: Int = 48_000 * 4 // 4 seconds cap to absorb clock drift

    private struct BufferState {
        var left: [Float] = []
        var right: [Float] = []
        var micRMS: Float = 0
        var systemRMS: Float = 0
        var totalFramesWritten: Int64 = 0
        var isClosed: Bool = false
        var nonZeroRightFrames: Int = 0
        var totalRightFrames: Int = 0
    }

    public let outputURL: URL
    private let state = OSAllocatedUnfairLock(initialState: BufferState())
    private let writerQueue = DispatchQueue(label: "com.aliirani.seda.dual-channel-writer", qos: .userInitiated)
    private let assetWriter: AVAssetWriter
    private let audioInput: AVAssetWriterInput
    private let pcmFormat: AVAudioFormat
    private var sessionStarted = false

    public init(outputURL: URL, bitRate: Int = 128_000) throws {
        self.outputURL = outputURL
        let dir = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: bitRate
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false

        guard writer.canAdd(input) else {
            throw AudioCaptureError.writerInitializationFailed("Cannot add AAC audio input to AVAssetWriter")
        }
        writer.add(input)

        guard let fmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: 2,
            interleaved: true
        ) else {
            throw AudioCaptureError.writerInitializationFailed("Failed to build 48kHz stereo Float32 format")
        }

        self.assetWriter = writer
        self.audioInput = input
        self.pcmFormat = fmt

        guard writer.startWriting() else {
            throw AudioCaptureError.assetWriterFailed(writer.error?.localizedDescription ?? "Unknown startWriting error")
        }
    }

    public func appendLeft(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let rms = Self.computeRMS(samples)
        let shouldDrain = state.withLock { s -> Bool in
            guard !s.isClosed else { return false }
            s.left.append(contentsOf: samples)
            if s.left.count > Self.maxBufferedFrames {
                s.left.removeFirst(s.left.count - Self.maxBufferedFrames)
            }
            s.micRMS = rms
            return s.left.count >= Self.chunkFrames && s.right.count >= Self.chunkFrames
        }
        if shouldDrain {
            scheduleDrain()
        }
    }

    public func appendRight(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let rms = Self.computeRMS(samples)
        let shouldDrain = state.withLock { s -> Bool in
            guard !s.isClosed else { return false }
            s.right.append(contentsOf: samples)
            if s.right.count > Self.maxBufferedFrames {
                s.right.removeFirst(s.right.count - Self.maxBufferedFrames)
            }
            s.systemRMS = rms
            s.totalRightFrames += samples.count
            if rms > 0.00001 {
                s.nonZeroRightFrames += samples.count
            }
            return s.left.count >= Self.chunkFrames && s.right.count >= Self.chunkFrames
        }
        if shouldDrain {
            scheduleDrain()
        }
    }

    public func levelSnapshot() -> AudioLevelSnapshot {
        state.withLock { s in
            let duration = Double(s.totalFramesWritten) / Self.sampleRate
            let possibleDenied = s.totalRightFrames > Int(Self.sampleRate * 5) && s.nonZeroRightFrames == 0
            return AudioLevelSnapshot(
                micRMS: s.micRMS,
                systemRMS: s.systemRMS,
                durationSeconds: duration,
                possibleSystemAudioPermissionDenied: possibleDenied
            )
        }
    }

    public func finish() async throws -> URL {
        state.withLock { s in
            s.isClosed = true
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writerQueue.async {
                self.drainLocked(flushAll: true)
                self.audioInput.markAsFinished()
                self.assetWriter.finishWriting {
                    if self.assetWriter.status == .completed {
                        continuation.resume()
                    } else {
                        let msg = self.assetWriter.error?.localizedDescription ?? "AVAssetWriter status \(self.assetWriter.status.rawValue)"
                        continuation.resume(throwing: AudioCaptureError.assetWriterFailed(msg))
                    }
                }
            }
        }
        return outputURL
    }

    private func scheduleDrain() {
        writerQueue.async {
            self.drainLocked(flushAll: false)
        }
    }

    private func drainLocked(flushAll: Bool) {
        while true {
            let chunk: (left: [Float], right: [Float], startFrame: Int64)? = state.withLock { s in
                let count: Int
                if flushAll {
                    count = max(s.left.count, s.right.count)
                    guard count > 0 else { return nil }
                } else {
                    let available = min(s.left.count, s.right.count)
                    // Also prevent one channel starving forever if the other is temporarily silent
                    if available >= Self.chunkFrames {
                        count = Self.chunkFrames
                    } else if max(s.left.count, s.right.count) >= Self.chunkFrames * 4 {
                        count = Self.chunkFrames
                    } else {
                        return nil
                    }
                }

                let takeL = min(count, s.left.count)
                var lSlice = Array(s.left.prefix(takeL))
                if takeL > 0 { s.left.removeFirst(takeL) }
                if lSlice.count < count {
                    lSlice.append(contentsOf: repeatElement(Float(0), count: count - lSlice.count))
                }

                let takeR = min(count, s.right.count)
                var rSlice = Array(s.right.prefix(takeR))
                if takeR > 0 { s.right.removeFirst(takeR) }
                if rSlice.count < count {
                    rSlice.append(contentsOf: repeatElement(Float(0), count: count - rSlice.count))
                }

                let startFrame = s.totalFramesWritten
                s.totalFramesWritten += Int64(count)
                return (lSlice, rSlice, startFrame)
            }

            guard let chunk else { break }

            if !sessionStarted {
                assetWriter.startSession(atSourceTime: .zero)
                sessionStarted = true
            }

            guard let sampleBuffer = makeStereoSampleBuffer(left: chunk.left, right: chunk.right, startFrame: chunk.startFrame) else {
                continue
            }

            while !audioInput.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.002)
            }
            audioInput.append(sampleBuffer)
        }
    }

    private func makeStereoSampleBuffer(left: [Float], right: [Float], startFrame: Int64) -> CMSampleBuffer? {
        let frameCount = left.count
        guard frameCount > 0 else { return nil }

        var interleaved = [Float](repeating: 0, count: frameCount * 2)
        for i in 0..<frameCount {
            interleaved[i * 2] = left[i]
            interleaved[i * 2 + 1] = right[i]
        }

        let byteCount = interleaved.count * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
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
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = interleaved.withUnsafeBytes { rawBytes in
            CMBlockBufferReplaceDataBytes(
                with: rawBytes.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var formatDesc: CMAudioFormatDescription?
        var asbd = pcmFormat.streamDescription.pointee
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let formatDesc else { return nil }

        var sampleBuffer: CMSampleBuffer?
        let pts = CMTime(value: startFrame, timescale: CMTimeScale(Self.sampleRate))
        let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr else { return nil }
        return sampleBuffer
    }

    private static func computeRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return sqrt(sum / Float(samples.count))
    }
}
