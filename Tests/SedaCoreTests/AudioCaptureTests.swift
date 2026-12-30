@preconcurrency import AVFoundation
import Foundation
import Testing
import os

@testable import SedaCore

@Suite("Audio capture without hardware")
struct AudioCaptureTests {
    private func stereo(interleaved: Bool, rate: Double = 48_000) throws -> AVAudioPCMBuffer {
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: interleaved))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3))
        buffer.frameLength = 3
        let channels = try #require(buffer.floatChannelData)
        for frame in 0..<3 {
            channels[0][frame * buffer.stride] = Float(frame) / 4
            channels[1][frame * buffer.stride] = 0.5
        }
        return buffer
    }

    @Test("The fallback averages corresponding stereo frames", arguments: [true, false])
    func stereoFallback(interleaved: Bool) throws {
        let buffer = try stereo(interleaved: interleaved)
        let tap = CoreAudioTapCapture()
        let mixed = tap.extractMono48kSamples(from: buffer.audioBufferList, sourceFormat: buffer.format)
        #expect(mixed == [0.25, 0.375, 0.5])
    }

    @Test("The fallback cannot pass off 44.1 kHz samples as 48 kHz")
    func wrongRate() throws {
        let buffer = try stereo(interleaved: false, rate: 44_100)
        let tap = CoreAudioTapCapture()
        #expect(tap.extractMono48kSamples(from: buffer.audioBufferList, sourceFormat: buffer.format).isEmpty)
    }

    @Test("Empty buffers and a short second channel cannot inject uninitialized samples")
    func incompleteChannels() throws {
        let buffer = try stereo(interleaved: false)
        let tap = CoreAudioTapCapture()
        let pointer = buffer.mutableAudioBufferList
        let data = UnsafeMutableAudioBufferListPointer(pointer)
        data[1].mDataByteSize = 4
        #expect(tap.extractMono48kSamples(from: UnsafePointer(pointer), sourceFormat: buffer.format).isEmpty)
        data[0].mDataByteSize = 0
        #expect(tap.extractMono48kSamples(from: UnsafePointer(pointer), sourceFormat: buffer.format).isEmpty)
    }

    @Test("Pausing an idle engine does not start capture")
    func idleEngine() async {
        let engine = AudioCaptureEngine()
        await engine.setPaused(true)
        #expect(await !engine.isRecording)
        #expect(await engine.currentLevels() == AudioLevelSnapshot())
        await #expect(throws: AudioCaptureError.self) { try await engine.stopRecording() }
    }
}

extension AudioCaptureTests {
    @Test("A converter resamples 44.1 kHz mono to 48 kHz")
    func resampling() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410))
        buffer.frameLength = 4410
        let samples = try #require(buffer.floatChannelData?[0])
        samples.update(repeating: 0.25, count: 4410)
        let tap = CoreAudioTapCapture()
        tap.prepareConverter(from: format)
        // Streaming conversion buffers part of a packet across calls. Check one second of input.
        var output = [Float]()
        for _ in 0..<10 {
            output += tap.extractMono48kSamples(from: buffer.audioBufferList, sourceFormat: format)
        }
        try #require(abs(output.count - 48_000) < 480)
        #expect(abs(output[2000] - 0.25) < 0.001)
        tap.stop()
        #expect(tap.extractMono48kSamples(from: buffer.audioBufferList, sourceFormat: format).isEmpty)
    }

    private final class Session: AudioCaptureSession {
        let output: URL
        private let paused = OSAllocatedUnfairLock(initialState: false)
        init(output: URL) { self.output = output }
        func start(outputURL: URL) throws {
            guard outputURL == output else { throw AudioCaptureError.micFormatUnavailable }
        }
        func setPaused(_ value: Bool) { paused.withLock { $0 = value } }
        func levelSnapshot() -> AudioLevelSnapshot {
            AudioLevelSnapshot(micRMS: paused.withLock { $0 } ? 0 : 0.5)
        }
        func stop() async throws -> URL { output }
    }

    @Test("A failed start leaves the engine idle and a duplicate start leaves the active session intact")
    func sessionLifecycle() async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let engine = AudioCaptureEngine { Session(output: output) }
        await #expect(throws: AudioCaptureError.self) {
            try await engine.startRecording(to: output.appendingPathExtension("invalid"))
        }
        #expect(await !engine.isRecording)
        try await engine.startRecording(to: output)
        #expect(await engine.isRecording)
        await engine.setPaused(true)
        #expect(await engine.currentLevels().micRMS == 0)
        await #expect(throws: AudioCaptureError.self) { try await engine.startRecording(to: output) }
        #expect(await engine.currentLevels().micRMS == 0)
        await engine.setPaused(false)
        #expect(await engine.currentLevels().micRMS == 0.5)
        #expect(try await engine.stopRecording() == output)
        #expect(await !engine.isRecording)
        #expect(await engine.currentLevels() == AudioLevelSnapshot())
    }
}
