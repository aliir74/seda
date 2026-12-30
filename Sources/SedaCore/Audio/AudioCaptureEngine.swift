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
    func currentLevels() async -> AudioLevelSnapshot
    func stopRecording() async throws -> URL
}

/// Thin actor control/telemetry facade over the real-time `AudioCaptureCoordinator`.
public actor AudioCaptureEngine: AudioCapturing {
    private let makeSession: @Sendable () -> any AudioCaptureSession
    private var coordinator: (any AudioCaptureSession)?
    public private(set) var isRecording: Bool = false

    public init() {
        makeSession = { AudioCaptureCoordinator() }
    }

    init(makeSession: @escaping @Sendable () -> any AudioCaptureSession) {
        self.makeSession = makeSession
    }

    public func startRecording(to outputURL: URL) throws {
        guard !isRecording else {
            throw AudioCaptureError.engineAlreadyRunning
        }
        let coord = makeSession()
        try coord.start(outputURL: outputURL)
        self.coordinator = coord
        self.isRecording = true
    }

    public func setPaused(_ paused: Bool) { coordinator?.setPaused(paused) }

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
