@preconcurrency import AVFoundation
import Foundation

/// Real-time coordinator owning `AVAudioEngine` (mic) and `CoreAudioTapCapture`.
///
/// The mic is always opened as a plain shared input. Never enable voice processing here: it switches the
/// physical mic to a voice mode for every app, which restarts the meeting app's own mic stream (people stop
/// hearing the user) and ducks the call. `EchoWordFilter` removes speaker bleed from the transcript instead.
/// `scripts/check-mic-sharing.sh` guards this in CI.
final class AudioCaptureCoordinator: AudioCaptureSession, @unchecked Sendable {
    private let audioEngine = AVAudioEngine()
    private let systemTap = CoreAudioTapCapture()
    private var writer: DualChannelWriter?
    private var micDownmixer: MicDownmixer?
    private var configObserver: NSObjectProtocol?

    func start(outputURL: URL) throws {
        let writer = try DualChannelWriter(outputURL: outputURL)
        self.writer = writer

        try configureAndStartMicEngine()

        // Automatically recover mic capture if audio hardware changes mid-call (e.g. AirPods connect/disconnect)
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            guard let self, self.writer != nil else { return }
            self.audioEngine.inputNode.removeTap(onBus: 0)
            self.audioEngine.stop()
            try? self.configureAndStartMicEngine()
        }

        do {
            try systemTap.start { monoSamples in
                writer.appendRight(monoSamples)
            }
        } catch {
            teardownMicEngine()
            throw error
        }
    }

    private func configureAndStartMicEngine() throws {
        let inputNode = audioEngine.inputNode
        let tapFormat = inputNode.outputFormat(forBus: 0)
        // A device mid-disconnect can report 0 Hz / 0 channels; installTap raises on that format.
        // The configuration-change observer retries once the device settles.
        guard tapFormat.sampleRate > 0, tapFormat.channelCount > 0 else {
            throw AudioCaptureError.micFormatUnavailable
        }
        // Mics can be multi-channel; MicDownmixer takes channel 0 before resampling.
        self.micDownmixer = MicDownmixer(sourceFormat: tapFormat, targetSampleRate: DualChannelWriter.sampleRate)

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: tapFormat) { [weak self] buffer, _ in
            guard let self, let writer = self.writer, let downmixer = self.micDownmixer else { return }
            let mono = downmixer.downmix(buffer)
            if !mono.isEmpty {
                writer.appendLeft(mono)
            }
        }

        try audioEngine.start()
    }

    private func teardownMicEngine() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        micDownmixer = nil
    }

    func setPaused(_ paused: Bool) { writer?.setPaused(paused, discardBoundaryBuffers: true) }

    func levelSnapshot() -> AudioLevelSnapshot {
        writer?.levelSnapshot() ?? AudioLevelSnapshot()
    }

    func stop() async throws -> URL {
        systemTap.stop()
        teardownMicEngine()

        guard let writer else {
            throw AudioCaptureError.notRecording
        }
        self.writer = nil
        return try await writer.finish()
    }
}
