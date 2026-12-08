@preconcurrency import AVFoundation
import Foundation
import os

/// Real-time coordinator owning `AVAudioEngine` (mic + optional VoiceProcessingIO AEC) and `CoreAudioTapCapture`.
private final class AudioCaptureCoordinator: @unchecked Sendable {
    private let audioEngine = AVAudioEngine()
    private let systemTap = CoreAudioTapCapture()
    private var writer: DualChannelWriter?
    private var micConverter: AVAudioConverter?
    private let targetMonoFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: DualChannelWriter.sampleRate,
        channels: 1,
        interleaved: false
    )!

    func start(outputURL: URL, voiceProcessingEnabled: Bool) throws {
        let writer = try DualChannelWriter(outputURL: outputURL)
        self.writer = writer

        let inputNode = audioEngine.inputNode
        if voiceProcessingEnabled {
            // Connecting inputNode -> mainMixerNode -> outputNode with output volume = 0 prevents
            // macOS AUVoiceIO -10876 failures and disables unwanted ducking of Chrome/Meet audio.
            let mixer = audioEngine.mainMixerNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            audioEngine.connect(inputNode, to: mixer, format: inputFormat)
            mixer.outputVolume = 0.0

            do {
                try inputNode.setVoiceProcessingEnabled(true)
                inputNode.isVoiceProcessingAGCEnabled = false
                inputNode.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                    enableAdvancedDucking: false,
                    duckingLevel: .min
                )
            } catch {
                // Fall back gracefully to raw mic capture if hardware rejects VoiceProcessingIO
                try? inputNode.setVoiceProcessingEnabled(false)
            }
        }

        let tapFormat = inputNode.outputFormat(forBus: 0)
        self.micConverter = AVAudioConverter(from: tapFormat, to: targetMonoFormat)

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: tapFormat) { [weak self] buffer, _ in
            guard let self, let writer = self.writer else { return }
            let mono = self.convertToMono48k(buffer: buffer)
            if !mono.isEmpty {
                writer.appendLeft(mono)
            }
        }

        try audioEngine.start()

        do {
            try systemTap.start { monoSamples in
                writer.appendRight(monoSamples)
            }
        } catch {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            throw error
        }
    }

    func levelSnapshot() -> AudioLevelSnapshot {
        writer?.levelSnapshot() ?? AudioLevelSnapshot()
    }

    func stop() async throws -> URL {
        systemTap.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        micConverter = nil

        guard let writer else {
            throw AudioCaptureError.notRecording
        }
        self.writer = nil
        return try await writer.finish()
    }

    private func convertToMono48k(buffer: AVAudioPCMBuffer) -> [Float] {
        guard buffer.frameLength > 0 else { return [] }
        if let converter = micConverter {
            let ratio = targetMonoFormat.sampleRate / buffer.format.sampleRate
            let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetMonoFormat, frameCapacity: outCapacity) else {
                return []
            }
            var error: NSError?
            var consumed = false
            converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            if error == nil, let ch = outBuffer.floatChannelData?[0], outBuffer.frameLength > 0 {
                return Array(UnsafeBufferPointer(start: ch, count: Int(outBuffer.frameLength)))
            }
        }

        if let ch = buffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength)))
        }
        return []
    }
}

/// Thin actor control/telemetry facade over the real-time `AudioCaptureCoordinator`.
public actor AudioCaptureEngine {
    private var coordinator: AudioCaptureCoordinator?
    public private(set) var isRecording: Bool = false

    public init() {}

    public func startRecording(to outputURL: URL, voiceProcessingEnabled: Bool = true) throws {
        guard !isRecording else {
            throw AudioCaptureError.engineAlreadyRunning
        }
        let coord = AudioCaptureCoordinator()
        try coord.start(outputURL: outputURL, voiceProcessingEnabled: voiceProcessingEnabled)
        self.coordinator = coord
        self.isRecording = true
    }

    public func currentLevels() -> AudioLevelSnapshot {
        coordinator?.levelSnapshot() ?? AudioLevelSnapshot()
    }

    public func stopRecording() async throws -> URL {
        guard isRecording, let coordinator else {
            throw AudioCaptureError.notRecording
        }
        self.coordinator = nil
        self.isRecording = false
        return try await coordinator.stop()
    }
}
