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
    case systemFormatUnavailable
    case micFormatUnavailable

    public var errorDescription: String? {
        switch self {
        case .writerInitializationFailed(let msg): return "Audio writer init failed: \(msg)"
        case .assetWriterFailed(let msg): return "AVAssetWriter failed: \(msg)"
        case .tapCreationFailed(let status): return "Core Audio process tap failed (OSStatus \(status))"
        case .aggregateDeviceFailed(let status): return "Aggregate audio device creation failed (OSStatus \(status))"
        case .ioProcFailed(let status): return "Core Audio IOProc failed (OSStatus \(status))"
        case .engineAlreadyRunning: return "Audio capture engine is already running"
        case .notRecording: return "Audio capture engine is not recording"
        case .systemFormatUnavailable: return "Cannot read or convert the system audio format."
        case .micFormatUnavailable: return "Microphone reported no usable audio format (0 Hz)."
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

// Keep a stalled encoder from blocking the journal drain or a transcription export.
// The live buffer holds four seconds. Leave room for incoming frames while recovering.
struct EncoderBackpressure: Sendable {
    var timeout: Duration = .seconds(2)
    var ready: @Sendable (AVAssetWriter, AVAssetWriterInput) -> Bool = { _, input in input.isReadyForMoreMediaData }

    func shouldWait(_ writer: AVAssetWriter, _ input: AVAssetWriterInput, until deadline: ContinuousClock.Instant)
        throws -> Bool
    {
        guard writer.status == .writing else {
            throw AudioCaptureError.assetWriterFailed(writer.error?.localizedDescription ?? "Audio encoder stopped")
        }
        if ready(writer, input) { return false }
        guard ContinuousClock.now < deadline else {
            throw AudioCaptureError.assetWriterFailed("Audio encoder timed out")
        }
        return true
    }
}

/// Fallible AVFoundation operations shared by capture and mono export.
struct AACEncoder: Sendable {
    var canAdd: @Sendable (AVAssetWriter, AVAssetWriterInput) -> Bool = { $0.canAdd($1) }
    var start: @Sendable (AVAssetWriter) -> Bool = { $0.startWriting() }
    var append: @Sendable (AVAssetWriterInput, CMSampleBuffer) -> Bool = { $0.append($1) }
    // Only mono export finishes asynchronously here. Capture uses its own completion handler.
    var finish: @Sendable (AVAssetWriter) async -> Void = { await $0.finishWriting() }
}

struct PCMEncoding: Sendable {
    var format: @Sendable (Double, AVAudioChannelCount, Bool) -> AVAudioFormat? = {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: $0, channels: $1, interleaved: $2)
    }
    var buffer: @Sendable (ArraySlice<Float>, AVAudioFormat, Int64) -> CMSampleBuffer? = {
        PCMFrames.buffer($0, format: $1, startFrame: $2)
    }

    func stereoBuffer(left: [Float], right: [Float], format: AVAudioFormat, startFrame: Int64) -> CMSampleBuffer? {
        let frameCount = left.count
        guard frameCount > 0, right.count == frameCount else { return nil }

        var interleaved = [Float](repeating: 0, count: frameCount * 2)
        for i in 0..<frameCount {
            interleaved[i * 2] = left[i]
            interleaved[i * 2 + 1] = right[i]
        }

        return buffer(interleaved[interleaved.indices], format, startFrame)
    }
}

struct JournalIO: Sendable {
    var write: @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
    var sync: @Sendable (FileHandle) throws -> Void = { try $0.synchronize() }
    var close: @Sendable (FileHandle) throws -> Void = { try $0.close() }
}

/// Real-time-safe stereo `.m4a` (48kHz AAC) writer that interleaves Left (local mic) and Right (system audio)
/// mono 48kHz Float32 sample streams with lock-guarded ring buffers, serial drain queue, AND a crash-safe
/// raw Int16 stereo PCM journal (`.seda-pcm`) synced periodically so `kill -9` or power loss never loses audio.
public final class DualChannelWriter: @unchecked Sendable {
    public static let sampleRate: Double = 48_000
    public static let journalExtension: String = "seda-pcm"
    private static let chunkFrames: Int = 2048
    private static let maxBufferedFrames: Int = 48_000 * 4
    private static let fsyncIntervalChunks: Int = 45  // ~1.9s at 2048 frames / 48kHz

    private struct BufferState {
        var left: [Float] = []
        var right: [Float] = []
        var micRMS: Float = 0
        var systemRMS: Float = 0
        var totalFramesWritten: Int64 = 0
        var paused = false
        var discardLeft = false
        var discardRight = false
        var isClosed: Bool = false
        var nonZeroRightFrames: Int = 0
        var totalRightFrames: Int = 0

        // Give a large first buffer a chance to receive its stereo partner. If callbacks
        // keep arriving on just one side, drain with silence before the live buffer fills.
        func canDrain(allowPadding: Bool) -> Bool {
            if min(left.count, right.count) >= chunkFrames { return true }
            return allowPadding && max(left.count, right.count) >= chunkFrames * 4
        }
    }

    public let outputURL: URL
    public let journalURL: URL
    private let state = OSAllocatedUnfairLock(initialState: BufferState())
    private let writerQueue = DispatchQueue(label: "com.aliirani.seda.dual-channel-writer", qos: .userInitiated)
    private let assetWriter: AVAssetWriter
    private let audioInput: AVAssetWriterInput
    private let pcm: PCMEncoding
    private let pcmFormat: AVAudioFormat
    private let journalHandle: FileHandle?
    private let journalIO: JournalIO
    private var encodingFailed = false
    private var journalFailed = false
    private var sessionStarted = false
    private var chunksSinceSync = 0

    public static func journalURL(for m4aURL: URL) -> URL {
        m4aURL.deletingPathExtension().appendingPathExtension(journalExtension)
    }

    private let backpressure: EncoderBackpressure
    private let encoder: AACEncoder

    public convenience init(outputURL: URL, bitRate: Int = 128_000, enableCrashJournal: Bool = true) throws {
        try self.init(
            outputURL: outputURL, bitRate: bitRate, enableCrashJournal: enableCrashJournal,
            backpressure: EncoderBackpressure())
    }

    init(
        outputURL: URL, bitRate: Int = 128_000, enableCrashJournal: Bool = true, backpressure: EncoderBackpressure,
        encoder: AACEncoder = AACEncoder(), journalIO: JournalIO = JournalIO(), pcm: PCMEncoding = PCMEncoding()
    )
        throws
    {
        try validateRecordingURL(outputURL)
        guard let fmt = pcm.format(Self.sampleRate, 2, true) else {
            throw AudioCaptureError.writerInitializationFailed("Failed to build 48kHz stereo Float32 format")
        }

        self.pcm = pcm
        self.backpressure = backpressure
        self.encoder = encoder
        self.journalIO = journalIO
        self.outputURL = outputURL
        self.journalURL = Self.journalURL(for: outputURL)
        let dir = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Reject directory collisions before replacing either member of the pair.
        for url in enableCrashJournal ? [outputURL, journalURL] : [outputURL] {
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue {
                throw CocoaError(.fileWriteFileExists)
            }
        }
        if enableCrashJournal {
            try removeSingleFileIfPresent(journalURL)
            FileManager.default.createFile(atPath: journalURL.path, contents: nil)
            self.journalHandle = try FileHandle(forWritingTo: journalURL)
        } else {
            self.journalHandle = nil
        }

        try removeSingleFileIfPresent(outputURL)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: bitRate,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false

        guard encoder.canAdd(writer, input) else {
            throw AudioCaptureError.writerInitializationFailed("Cannot add AAC audio input to AVAssetWriter")
        }
        writer.add(input)

        self.assetWriter = writer
        self.audioInput = input
        self.pcmFormat = fmt

        guard encoder.start(writer) else {
            throw AudioCaptureError.assetWriterFailed(
                writer.error?.localizedDescription ?? "Unknown startWriting error")
        }
    }

    public func setPaused(_ paused: Bool, discardBoundaryBuffers: Bool = false) {
        state.withLock { s in
            // The first hardware buffers after resume can straddle the paused interval.
            s.discardLeft = !paused && discardBoundaryBuffers
            s.discardRight = s.discardLeft
            s.paused = paused
            s.micRMS = 0
            s.systemRMS = 0
        }
    }

    // Make room before copying so an oversized callback cannot grow the live
    // buffer beyond its four-second limit, even briefly under the audio lock.
    private static func appendBuffered(_ samples: [Float], to buffer: inout [Float]) {
        let incoming = samples.suffix(maxBufferedFrames)
        let excess = buffer.count + incoming.count - maxBufferedFrames
        if excess > 0 { buffer.removeFirst(excess) }
        buffer.append(contentsOf: incoming)
    }

    public func appendLeft(_ samples: [Float]) {
        guard let rms = Self.computeRMS(samples) else { return }
        let shouldDrain = state.withLock { s -> Bool in
            guard !s.paused, !s.isClosed else { return false }
            if s.discardLeft {
                s.discardLeft = false
                return false
            }
            let hadPendingSamples = !s.left.isEmpty
            Self.appendBuffered(samples, to: &s.left)
            s.micRMS = rms
            return s.canDrain(allowPadding: hadPendingSamples)
        }
        if shouldDrain {
            scheduleDrain()
        }
    }

    public func appendRight(_ samples: [Float]) {
        guard let rms = Self.computeRMS(samples) else { return }
        let shouldDrain = state.withLock { s -> Bool in
            guard !s.paused, !s.isClosed else { return false }
            if s.discardRight {
                s.discardRight = false
                return false
            }
            let hadPendingSamples = !s.right.isEmpty
            Self.appendBuffered(samples, to: &s.right)
            s.systemRMS = rms
            s.totalRightFrames += samples.count
            if rms > 0.00001 {
                s.nonZeroRightFrames += samples.count
            }
            return s.canDrain(allowPadding: hadPendingSamples)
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

    /// Flushes all pending chunks to the crash-safe journal immediately (useful in tests or termination handlers).
    public func flushJournalSync() {
        writerQueue.sync {
            self.drainLocked(flushAll: true)
            self.syncJournal()
        }
    }

    public func finish() async throws -> URL {
        state.withLock { s in
            s.isClosed = true
        }

        let writerSucceeded: Bool = await withCheckedContinuation { continuation in
            writerQueue.async {
                self.drainLocked(flushAll: true)
                self.syncJournal()
                do {
                    if let handle = self.journalHandle { try self.journalIO.close(handle) }
                } catch {
                    self.journalFailed = true
                }
                guard self.assetWriter.status == .writing, !self.encodingFailed else {
                    if self.assetWriter.status == .writing { self.assetWriter.cancelWriting() }
                    continuation.resume(returning: false)
                    return
                }
                self.audioInput.markAsFinished()
                self.assetWriter.finishWriting {
                    continuation.resume(returning: self.assetWriter.status == .completed)
                }
            }
        }

        // A playable AAC file can still be missing the tail of the recording.
        let frames = state.withLock { $0.totalFramesWritten }
        if writerSucceeded, let duration = await Self.playableDuration(at: outputURL),
            RecordingRecovery.matchesJournal(duration: duration, frames: UInt64(frames))
        {
            if journalHandle != nil { try? removeSingleFileIfPresent(journalURL) }
            return outputURL
        }

        if journalHandle != nil, FileManager.default.fileExists(atPath: journalURL.path) {
            let size = try journalURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard !journalFailed, size == Int(frames) * 4 else {
                throw AudioCaptureError.assetWriterFailed("Incomplete audio journal retained for recovery")
            }
            // Keep any partial recording until the replacement passes verification.
            let replacement = RecordingRecovery.rebuildURL(for: journalURL)
            defer { try? removeSingleFileIfPresent(replacement) }
            try await RecordingRecovery.convertJournalToM4A(journalURL: journalURL, outputM4AURL: replacement)
            guard rename(replacement.path, outputURL.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            try? removeSingleFileIfPresent(journalURL)
            return outputURL
        }

        let msg =
            assetWriter.error?.localizedDescription
            ?? "Recording failed verification and journal recovery is unavailable"
        throw AudioCaptureError.assetWriterFailed(msg)
    }

    public static func verifyPlayableAudio(at url: URL) async -> Bool {
        await playableDuration(at: url) != nil
    }

    static func playableDuration(at url: URL) async -> Double? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0.05 else {
            return nil
        }
        return duration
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
                    guard s.canDrain(allowPadding: true) else { return nil }
                    count = Self.chunkFrames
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

            // 1. Append to crash-safe Int16 stereo PCM journal FIRST so even `kill -9` preserves every frame.
            writeToJournal(left: chunk.left, right: chunk.right)

            // Keep journaling even after the encoder fails so finish() can rebuild the stream.
            guard !encodingFailed else { continue }
            if !sessionStarted {
                assetWriter.startSession(atSourceTime: .zero)
                sessionStarted = true
            }

            guard
                let sampleBuffer = pcm.stereoBuffer(
                    left: chunk.left, right: chunk.right, format: pcmFormat, startFrame: chunk.startFrame)
            else {
                encodingFailed = true
                continue
            }

            do {
                let deadline = ContinuousClock.now + backpressure.timeout
                while try backpressure.shouldWait(assetWriter, audioInput, until: deadline) {
                    // Short waits can accumulate faster than real time. Once half the live
                    // buffer is full, drain to the journal and rebuild after capture stops.
                    if journalHandle != nil, !journalFailed,
                        state.withLock({ max($0.left.count, $0.right.count) >= Self.maxBufferedFrames / 2 })
                    {
                        encodingFailed = true
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.002)
                }
                if !encodingFailed { encodingFailed = !encoder.append(audioInput, sampleBuffer) }
            } catch {
                encodingFailed = true
            }
        }
    }

    private func syncJournal() {
        do {
            if let journalHandle { try journalIO.sync(journalHandle) }
        } catch {
            journalFailed = true
        }
    }

    private func writeToJournal(left: [Float], right: [Float]) {
        guard let journalHandle else { return }
        let frameCount = left.count
        var pcm16 = [Int16](repeating: 0, count: frameCount * 2)
        for i in 0..<frameCount {
            let lClamped = max(-1.0, min(1.0, left[i]))
            let rClamped = max(-1.0, min(1.0, right[i]))
            pcm16[i * 2] = Int16(lClamped * Float(Int16.max))
            pcm16[i * 2 + 1] = Int16(rClamped * Float(Int16.max))
        }
        do {
            try pcm16.withUnsafeBytes { raw in
                try journalIO.write(journalHandle, Data(raw))
            }
        } catch {
            journalFailed = true
        }
        chunksSinceSync += 1
        if chunksSinceSync >= Self.fsyncIntervalChunks {
            chunksSinceSync = 0
            syncJournal()
        }
    }

    private static func computeRMS(_ samples: [Float]) -> Float? {
        guard !samples.isEmpty else { return nil }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return sqrt(sum / Float(samples.count))
    }
}

// Core Media owns a copy so the encoder can retain it past the Swift slice's lifetime.
enum PCMFrames {
    // Keep the status and out parameter separate: a failed operation must never
    // pass a partially populated buffer to the next stage.
    struct Operations {
        var allocate: (Int, inout CMBlockBuffer?) -> OSStatus = { count, block in
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: count, flags: 0, blockBufferOut: &block)
        }
        var copy: (UnsafeRawBufferPointer, CMBlockBuffer) -> OSStatus = { bytes, block in
            CMBlockBufferReplaceDataBytes(
                with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count)
        }
        var makeSample: (CMBlockBuffer, AVAudioFormat, Int, CMTime, inout CMSampleBuffer?) -> OSStatus = {
            block, format, count, time, result in
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format.formatDescription,
                sampleCount: count, presentationTimeStamp: time, packetDescriptions: nil, sampleBufferOut: &result)
        }
    }

    static func buffer(
        _ samples: ArraySlice<Float>, format: AVAudioFormat, startFrame: Int64, operations: Operations = Operations()
    ) -> CMSampleBuffer? {
        let channels = Int(format.channelCount)
        guard format.commonFormat == .pcmFormatFloat32, channels == 1 || (channels == 2 && format.isInterleaved),
            !samples.isEmpty, samples.count.isMultiple(of: channels),
            let scale = CMTimeScale(exactly: format.sampleRate), scale > 0
        else { return nil }

        let byteCount = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard operations.allocate(byteCount, &block) == kCMBlockBufferNoErr, let block else { return nil }
        let copied = samples.withUnsafeBytes { operations.copy($0, block) }
        guard copied == kCMBlockBufferNoErr else { return nil }

        var result: CMSampleBuffer?
        let status = operations.makeSample(
            block, format, samples.count / channels,
            CMTime(value: startFrame, timescale: scale), &result)
        return status == noErr ? result : nil
    }
}
