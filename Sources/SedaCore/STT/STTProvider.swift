import Foundation

public struct TranscriptionHints: Sendable, Equatable {
    public let modelId: String
    public let forceLanguageCode: String?
    /// Sent to Scribe as `num_speakers`. Scribe treats it as a target, so an over-count makes it
    /// split one person into two. Pass it only when the remote speaker count is actually known.
    public let expectedSpeakerCount: Int?

    public init(
        modelId: String = "scribe_v2",
        forceLanguageCode: String? = nil,
        expectedSpeakerCount: Int? = nil
    ) {
        self.modelId = modelId
        self.forceLanguageCode = forceLanguageCode
        self.expectedSpeakerCount = expectedSpeakerCount
    }
}

public protocol STTProvider: Sendable {
    var engineName: String { get }
    func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult
}

public enum STTError: Error, LocalizedError, Equatable {
    case missingAPIKey
    case emptyAudio
    case unauthorized
    case rateLimited(retryAfterSeconds: Int?)
    case apiError(Int, String)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "ElevenLabs API key is missing. Add it in Settings → Transcription & AI."
        case .emptyAudio:
            return "Audio recording contains no audible speech on either channel."
        case .unauthorized:
            return "ElevenLabs API key was rejected (HTTP 401)."
        case .rateLimited(let seconds):
            return "ElevenLabs rate limit hit (HTTP 429)\(seconds.map { ", retry after \($0)s" } ?? "")."
        case .apiError(let code, let body):
            return "ElevenLabs API failed (HTTP \(code)): \(body.prefix(300))"
        case .decodingFailed(let msg):
            return "Failed to decode Scribe response: \(msg)"
        }
    }
}
