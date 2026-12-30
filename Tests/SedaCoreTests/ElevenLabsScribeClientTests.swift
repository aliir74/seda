import Foundation
import Testing

@testable import SedaCore

private struct FakeSplitter: AudioSplitting {
    let leftURL: URL?
    let rightURL: URL?
    let duration: TimeInterval

    func splitStereoToMonoTracks(audioURL: URL) async throws -> SplitAudioTracks {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fake-split-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return SplitAudioTracks(leftURL: leftURL, rightURL: rightURL, durationSeconds: duration, tempDirectory: dir)
    }
}

private final class CapturingUploadHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    var uploadedBodies: [String] = []
    var responses: [(Data, Int, [String: String])]

    init(responses: [(Data, Int, [String: String])]) {
        self.responses = responses
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    func upload(for request: URLRequest, fromFile fileURL: URL) async throws -> (Data, HTTPURLResponse) {
        let body = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        let next: (Data, Int, [String: String]) = lock.withLock {
            uploadedBodies.append(body)
            return responses.removeFirst()
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: next.1, httpVersion: nil, headerFields: next.2)!
        return (next.0, resp)
    }
}

@Suite("ElevenLabs Scribe v2 dual-track client")
struct ElevenLabsScribeClientTests {
    @Test(
        "Splits Ch0 (diarize=false) and Ch1 (diarize=true), omits language_code, and merges Persian + English chronologically"
    )
    func dualTrackMergeAndMultipart() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let left = tmpDir.appendingPathComponent("left.m4a")
        let right = tmpDir.appendingPathComponent("right.m4a")
        try Data("left-audio".utf8).write(to: left)
        try Data("right-audio".utf8).write(to: right)

        let ch0Resp = """
            {
              "language_code": "fas",
              "words": [
                {"text": "برای", "start": 1.0, "end": 1.4, "type": "word"},
                {"text": "k8s-deployment", "start": 1.5, "end": 2.2, "type": "word"}
              ]
            }
            """
        let ch1Resp = """
            {
              "language_code": "fas",
              "words": [
                {"text": "آره", "start": 3.0, "end": 3.3, "type": "word", "speaker_id": "speaker_0"},
                {"text": "موافقم", "start": 3.4, "end": 3.9, "type": "word", "speaker_id": "speaker_0"},
                {"text": "staging", "start": 5.0, "end": 5.6, "type": "word", "speaker_id": "speaker_1"}
              ]
            }
            """

        let http = CapturingUploadHTTP(responses: [
            (Data(ch0Resp.utf8), 200, [:]),
            (Data(ch1Resp.utf8), 200, [:]),
        ])
        let secrets = InMemorySecretStore(initial: [.elevenLabsAPIKey: "el_key"])
        let client = ElevenLabsScribeClient(
            http: http,
            secrets: secrets,
            splitter: FakeSplitter(leftURL: left, rightURL: right, duration: 10)
        )

        let result = try await client.transcribe(audioURL: left, hints: TranscriptionHints())

        #expect(http.uploadedBodies.count == 2)
        // Ch0: diarize=false, no language_code
        #expect(http.uploadedBodies[0].contains("name=\"diarize\"\r\n\r\nfalse"))
        #expect(!http.uploadedBodies[0].contains("name=\"language_code\""))
        // Ch1: diarize=true, no language_code
        #expect(http.uploadedBodies[1].contains("name=\"diarize\"\r\n\r\ntrue"))
        #expect(!http.uploadedBodies[1].contains("name=\"language_code\""))

        #expect(result.utterances.count == 3)
        #expect(result.utterances[0].speakerId == "ch0_local")
        #expect(result.utterances[0].text == "برای k8s-deployment")
        #expect(result.utterances[1].speakerId == "ch1_speaker_0")
        #expect(result.utterances[1].text == "آره موافقم")
        #expect(result.utterances[2].speakerId == "ch1_speaker_1")
        #expect(result.utterances[2].text == "staging")
        // No speaker-count hint was given, so Scribe picks the count itself.
        #expect(!http.uploadedBodies[1].contains("name=\"num_speakers\""))
        #expect(result.micChannelSilent == false)
    }

    @Test("Silent mic channel (no left track) is flagged on the transcript")
    func silentMicIsFlagged() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let right = tmpDir.appendingPathComponent("right.m4a")
        try Data("audio".utf8).write(to: right)

        let ch1Resp =
            #"{"words": [{"text": "hi", "start": 1.0, "end": 1.2, "type": "word", "speaker_id": "speaker_0"}]}"#
        let http = CapturingUploadHTTP(responses: [(Data(ch1Resp.utf8), 200, [:])])
        let client = ElevenLabsScribeClient(
            http: http,
            secrets: InMemorySecretStore(initial: [.elevenLabsAPIKey: "el_key"]),
            splitter: FakeSplitter(leftURL: nil, rightURL: right, duration: 5)
        )
        let result = try await client.transcribe(audioURL: right, hints: TranscriptionHints(expectedSpeakerCount: 2))
        #expect(result.micChannelSilent == true)
        #expect(http.uploadedBodies[0].contains("name=\"num_speakers\"\r\n\r\n2"))
    }

    @Test("Maps HTTP 401 to STTError.unauthorized")
    func unauthorizedError() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let left = tmpDir.appendingPathComponent("left.m4a")
        try Data("audio".utf8).write(to: left)

        let http = CapturingUploadHTTP(responses: [(Data("bad key".utf8), 401, [:])])
        let secrets = InMemorySecretStore(initial: [.elevenLabsAPIKey: "bad"])
        let client = ElevenLabsScribeClient(
            http: http,
            secrets: secrets,
            splitter: FakeSplitter(leftURL: left, rightURL: nil, duration: 5)
        )

        await #expect(throws: STTError.unauthorized) {
            _ = try await client.transcribe(audioURL: left, hints: TranscriptionHints())
        }
    }
}
