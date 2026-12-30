import Foundation

protocol AudioCaptureSession: Sendable {
    func start(outputURL: URL) throws
    func setPaused(_ paused: Bool)
    func levelSnapshot() -> AudioLevelSnapshot
    func stop() async throws -> URL
}

public protocol AudioCapturing: Sendable {
    var isRecording: Bool { get async }
    func startRecording(to outputURL: URL) async throws
    func setPaused(_ paused: Bool) async
    func startRecording(to outputURL: URL, recordingID: UUID) async throws
    func setPaused(_ paused: Bool, recordingID: UUID) async
    func currentLevels() async -> AudioLevelSnapshot
    func stopRecording() async throws -> URL
}

// Keep existing capture providers source compatible. Providers that queue work
// across sessions should check the ID where the pause is applied.
extension AudioCapturing {
    public func startRecording(to outputURL: URL, recordingID: UUID) async throws {
        try await startRecording(to: outputURL)
    }

    public func setPaused(_ paused: Bool, recordingID: UUID) async {
        await setPaused(paused)
    }
}

/// Thin actor control/telemetry facade over the real-time `AudioCaptureCoordinator`.
public actor AudioCaptureEngine: AudioCapturing {
    private let makeSession: @Sendable () -> any AudioCaptureSession
    private var coordinator: (any AudioCaptureSession)?
    private var activeRecordingID: UUID?
    public var isRecording: Bool { coordinator != nil }

    public init() {
        makeSession = { AudioCaptureCoordinator() }
    }

    init(makeSession: @escaping @Sendable () -> any AudioCaptureSession) {
        self.makeSession = makeSession
    }

    public func startRecording(to outputURL: URL) throws {
        try startSession(to: outputURL, recordingID: UUID())
    }

    public func startRecording(to outputURL: URL, recordingID: UUID) async throws {
        try startSession(to: outputURL, recordingID: recordingID)
    }

    private func startSession(to outputURL: URL, recordingID: UUID) throws {
        guard !isRecording else {
            throw AudioCaptureError.engineAlreadyRunning
        }
        let coord = makeSession()
        try coord.start(outputURL: outputURL)
        self.coordinator = coord
        activeRecordingID = recordingID
    }

    public func setPaused(_ paused: Bool) { coordinator?.setPaused(paused) }

    public func setPaused(_ paused: Bool, recordingID: UUID) async {
        guard activeRecordingID == recordingID else { return }
        coordinator?.setPaused(paused)
    }

    public func currentLevels() -> AudioLevelSnapshot {
        coordinator?.levelSnapshot() ?? AudioLevelSnapshot()
    }

    public func stopRecording() async throws -> URL {
        guard let coordinator else {
            throw AudioCaptureError.notRecording
        }
        self.coordinator = nil
        activeRecordingID = nil
        return try await coordinator.stop()
    }
}
