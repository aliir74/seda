@preconcurrency import AVFoundation
import Foundation

package protocol SystemAudioTap: Sendable {
    func start(onMonoSamples: @escaping @Sendable ([Float]) -> Void) throws
    func stop()
}

extension CoreAudioTapCapture: SystemAudioTap {}

protocol MicrophoneInput: AnyObject {
    var micFormat: AVAudioFormat { get }
    func installMicTap(format: AVAudioFormat, receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void)
    func removeMicTap()
    func start() throws
    func stop()
}

extension AVAudioEngine: MicrophoneInput {
    var micFormat: AVAudioFormat { inputNode.outputFormat(forBus: 0) }
    func installMicTap(format: AVAudioFormat, receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in receive(buffer) }
    }
    func removeMicTap() { inputNode.removeTap(onBus: 0) }
}

/// Real-time coordinator owning `AVAudioEngine` (mic) and `CoreAudioTapCapture`.
///
/// The mic is always opened as a plain shared input. Never enable voice processing here: it switches the
/// physical mic to a voice mode for every app, which restarts the meeting app's own mic stream (people stop
/// hearing the user) and ducks the call. `EchoWordFilter` removes speaker bleed from the transcript instead.
/// `scripts/check-mic-sharing.sh` guards this in CI.
final class AudioCaptureCoordinator: AudioCaptureSession, @unchecked Sendable {
    private let audioEngine: any MicrophoneInput
    private let systemTap: any SystemAudioTap

    init(audioEngine: any MicrophoneInput = AVAudioEngine(), systemTap: any SystemAudioTap = CoreAudioTapCapture()) {
        self.audioEngine = audioEngine
        self.systemTap = systemTap
    }

    // Serialize engine changes with session state. Audio callbacks use their own writer directly.
    private let control = DispatchQueue(label: "Seda.AudioCaptureCoordinator.control")
    private var writer: DualChannelWriter?
    private var micDownmixer: MicDownmixer?
    private var configObserver: NSObjectProtocol?

    func start(outputURL: URL) throws {
        try control.sync { try startSession(outputURL: outputURL) }
    }

    private func startSession(outputURL: URL) throws {
        guard writer == nil else { throw AudioCaptureError.engineAlreadyRunning }
        let writer = try DualChannelWriter(outputURL: outputURL)
        self.writer = writer

        do {
            try configureAndStartMicEngine(writer: writer)
        } catch {
            self.writer = nil
            throw error
        }

        // Automatically recover mic capture if audio hardware changes mid-call (e.g. AirPods connect/disconnect)
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self, weak writer] _ in
            // Hardware can post synchronously during teardown. Never wait on the posting thread
            // or let a delayed notification restart a different recording.
            self?.control.async { [weak self, weak writer] in
                guard let self, let writer, self.writer === writer else { return }
                self.stopMic()
                try? self.configureAndStartMicEngine(writer: writer)
            }
        }

        do {
            try systemTap.start { monoSamples in
                writer.appendRight(monoSamples)
            }
        } catch {
            teardownMicEngine()
            self.writer = nil
            throw error
        }
    }

    private func configureAndStartMicEngine(writer: DualChannelWriter) throws {
        let tapFormat = audioEngine.micFormat
        // A device mid-disconnect can report 0 Hz / 0 channels; installTap raises on that format.
        // The configuration-change observer retries once the device settles.
        guard tapFormat.sampleRate.isFinite, tapFormat.sampleRate > 0, tapFormat.channelCount > 0 else {
            throw AudioCaptureError.micFormatUnavailable
        }
        // Mics can be multi-channel; MicDownmixer takes channel 0 before resampling.
        let downmixer = MicDownmixer(sourceFormat: tapFormat, targetSampleRate: DualChannelWriter.sampleRate)

        // A removed tap can still deliver queued buffers after a reconnect or a new recording.
        // Only this installation owns this downmixer, even when the format stays the same.
        micDownmixer = downmixer
        audioEngine.installMicTap(format: tapFormat) { [weak writer, weak downmixer] buffer in
            guard let writer, let downmixer else { return }
            let mono = downmixer.downmix(buffer)
            if !mono.isEmpty {
                writer.appendLeft(mono)
            }
        }

        do {
            try audioEngine.start()
        } catch {
            stopMic()
            throw error
        }
    }

    private func teardownMicEngine() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        stopMic()
    }

    private func stopMic() {
        guard micDownmixer != nil else { return }
        audioEngine.removeMicTap()
        audioEngine.stop()
        micDownmixer = nil
    }

    func setPaused(_ paused: Bool) {
        control.sync { writer?.setPaused(paused, discardBoundaryBuffers: true) }
    }

    func levelSnapshot() -> AudioLevelSnapshot {
        control.sync { writer?.levelSnapshot() ?? AudioLevelSnapshot() }
    }

    func stop() async throws -> URL {
        let closing = try control.sync {
            guard let writer else { throw AudioCaptureError.notRecording }
            systemTap.stop()
            teardownMicEngine()
            self.writer = nil
            return writer
        }
        return try await closing.finish()
    }
}
