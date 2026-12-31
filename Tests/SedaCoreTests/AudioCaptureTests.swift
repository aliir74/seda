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
        let tap = try TapSampleConverter(source: buffer.format) { _, _ in nil }
        let mixed = tap.extractMono48kSamples(from: buffer.audioBufferList)
        #expect(mixed == [0.25, 0.375, 0.5])
    }

    @Test("The fallback cannot pass off 44.1 kHz samples as 48 kHz")
    func wrongRate() throws {
        let buffer = try stereo(interleaved: false, rate: 44_100)
        #expect(throws: AudioCaptureError.self) { try TapSampleConverter(source: buffer.format) { _, _ in nil } }
        #expect(throws: AudioCaptureError.self) { try TapSampleConverter(source: nil) }
        let integer = try #require(
            AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: false))
        #expect(throws: AudioCaptureError.self) { try TapSampleConverter(source: integer) { _, _ in nil } }
        #expect(AudioCaptureError.systemFormatUnavailable.errorDescription?.contains("system audio") == true)
    }

    @Test("Empty buffers and a short second channel cannot inject uninitialized samples")
    func incompleteChannels() throws {
        let buffer = try stereo(interleaved: false)
        let tap = try TapSampleConverter(source: buffer.format) { _, _ in nil }
        let pointer = buffer.mutableAudioBufferList
        let data = UnsafeMutableAudioBufferListPointer(pointer)
        data[1].mDataByteSize = 4
        #expect(tap.extractMono48kSamples(from: UnsafePointer(pointer)).isEmpty)
        data[0].mDataByteSize = 0
        #expect(tap.extractMono48kSamples(from: UnsafePointer(pointer)).isEmpty)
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
        let tap = try TapSampleConverter(source: format)
        // Streaming conversion buffers part of a packet across calls. Check one second of input.
        var output = [Float]()
        for _ in 0..<10 {
            output += tap.extractMono48kSamples(from: buffer.audioBufferList)
        }
        try #require(abs(output.count - 48_000) < 480)
        #expect(abs(output[2000] - 0.25) < 0.001)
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

extension AudioCaptureTests {
    @Test("A changed microphone rate cannot pass through as 48 kHz")
    func changedMicRate() throws {
        let source = try stereo(interleaved: false)
        let changed = try stereo(interleaved: false, rate: 44_100)
        let mic = MicDownmixer(sourceFormat: source.format, targetSampleRate: 48_000)
        #expect(mic.downmix(changed).isEmpty)
        #expect(mic.downmix(source) == [0, 0.25, 0.5])
    }
}

extension AudioCaptureTests {
    @Test("Allocation failure cannot leak unconverted 44.1 kHz samples", arguments: [1, 2])
    func allocationFailure(failAt: Int) throws {
        let buffer = try stereo(interleaved: false, rate: 44_100)
        let mic = MicDownmixer(sourceFormat: buffer.format, targetSampleRate: 48_000)
        let tap = try TapSampleConverter(source: buffer.format)
        var calls = 0
        func allocate(_ format: AVAudioFormat, _ frames: AVAudioFrameCount) -> AVAudioPCMBuffer? {
            calls += 1
            if calls == failAt { return nil }
            return AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
        }
        #expect(mic.downmix(buffer, makeBuffer: allocate).isEmpty)
        #expect(calls == failAt)
        calls = 0
        #expect(tap.extractMono48kSamples(from: buffer.audioBufferList, makeBuffer: allocate).isEmpty)
        #expect(calls == failAt)
    }

    @Test("System audio rejects a partial frame and a missing channel buffer")
    func rejectsMalformedTapLayout() throws {
        let buffer = try stereo(interleaved: false)
        let tap = try TapSampleConverter(source: buffer.format)
        let packed = try stereo(interleaved: true)
        #expect(tap.extractMono48kSamples(from: packed.audioBufferList).isEmpty)
        let pointer = buffer.mutableAudioBufferList
        let buffers = UnsafeMutableAudioBufferListPointer(pointer)
        buffers[0].mDataByteSize -= 1
        #expect(tap.extractMono48kSamples(from: UnsafePointer(pointer)).isEmpty)
    }
}

extension AudioCaptureTests {
    @Test("If the microphone converter cannot be created, never return samples at the wrong rate")
    func missingMicConverter() throws {
        let buffer = try stereo(interleaved: false, rate: 44_100)
        let mic = MicDownmixer(sourceFormat: buffer.format, targetSampleRate: 48_000) { _, _ in nil }
        #expect(mic.downmix(buffer).isEmpty)
    }

    @Test("An empty conversion has no output samples")
    func emptyConversion() throws {
        let input = try stereo(interleaved: false, rate: 44_100)
        input.frameLength = 0
        let target = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let converter = try #require(AVAudioConverter(from: input.format, to: target))
        let output = PCMConversion.samples(
            input, using: converter, makeBuffer: AVAudioPCMBuffer.init(pcmFormat:frameCapacity:))
        #expect(output.isEmpty)
    }
}

extension AudioCaptureTests {
    @Test("A delayed pause or resume cannot reach the next audio session even at the same path")
    func pauseIdentityAtEngine() async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let engine: any AudioCapturing = AudioCaptureEngine { Session(output: output) }
        let first = UUID()
        let next = UUID()
        try await engine.startRecording(to: output, recordingID: first)
        await #expect(throws: AudioCaptureError.self) {
            try await engine.startRecording(to: output, recordingID: next)
        }
        await engine.setPaused(true, recordingID: first)
        #expect(await engine.currentLevels().micRMS == 0)
        _ = try await engine.stopRecording()
        try await engine.startRecording(to: output, recordingID: next)
        await engine.setPaused(true, recordingID: first)
        #expect(await engine.currentLevels().micRMS == 0.5)
        await engine.setPaused(true, recordingID: next)
        await engine.setPaused(false, recordingID: first)
        #expect(await engine.currentLevels().micRMS == 0)
        await engine.setPaused(false, recordingID: next)
        #expect(await engine.currentLevels().micRMS == 0.5)
        _ = try await engine.stopRecording()
    }
}

extension AudioCaptureTests {
    @Test("The default recording session rejects remote output before starting either audio source")
    func invalidRecordingDestination() async throws {
        let engine = AudioCaptureEngine()
        let url = try #require(URL(string: "https://example.invalid/capture.m4a"))
        do {
            try await engine.startRecording(to: url)
            Issue.record("Accepted a remote recording URL")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteInvalidFileName)
        }
        #expect(await !engine.isRecording)
        #expect(await engine.currentLevels() == AudioLevelSnapshot())
    }

    @Test("The microphone adapter forwards synthetic PCM in offline mode")
    func offlineInputTap() async throws {
        let engine = AVAudioEngine()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        // Enter manual mode before accessing any nodes. No device input or output.
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try #require(engine.isInManualRenderingMode && engine.manualRenderingMode == .offline)
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        input.frameLength = input.frameCapacity
        let channel = try #require(input.floatChannelData?[0])
        channel.update(repeating: 0.25, count: Int(input.frameLength))
        let configured = engine.inputNode.setManualRenderingInputPCMFormat(format) { _ in input.audioBufferList }
        try #require(configured)
        engine.connect(engine.inputNode, to: engine.mainMixerNode, format: format)
        try #require(engine.micFormat == format)
        let received = OSAllocatedUnfairLock(initialState: [Float]())
        engine.installMicTap(format: format) { buffer in
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData else { return }
            let sample = samples[0][0]
            received.withLock { $0.append(sample) }
        }
        defer {
            engine.stop()
            engine.removeMicTap()
        }
        try engine.start()
        for _ in 0..<8 {
            try #require(try engine.renderOffline(4096, to: output) == .success)
        }
        for _ in 0..<100 {
            if received.withLock({ !$0.isEmpty }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let values = received.withLock { $0 }
        try #require(!values.isEmpty)
        #expect(values.allSatisfy { $0 == 0.25 })
        engine.stop()
        engine.removeMicTap()
        // A second installation on the same bus requires removal of the first tap.
        engine.installMicTap(format: format) { _ in Issue.record("Stopped engine delivered samples") }
    }
}
