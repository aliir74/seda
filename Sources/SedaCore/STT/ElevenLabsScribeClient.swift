import Foundation

public struct ElevenLabsScribeClient: STTProvider {
    public let engineName = "elevenlabs-scribe-v2"
    private static let endpoint = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!

    private let http: HTTPClient
    private let secrets: SecretStore
    private let splitter: AudioSplitting
    private let maxRetries: Int

    public init(
        http: HTTPClient = URLSessionHTTPClient(timeoutIntervalForResource: 300),
        secrets: SecretStore,
        splitter: AudioSplitting = AudioChannelSplitter(),
        maxRetries: Int = 2
    ) {
        self.http = http
        self.secrets = secrets
        self.splitter = splitter
        self.maxRetries = maxRetries
    }

    public func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult {
        guard let apiKey = try secrets.get(.elevenLabsAPIKey), !apiKey.isEmpty else {
            throw STTError.missingAPIKey
        }

        let split = try await splitter.splitStereoToMonoTracks(audioURL: audioURL)
        defer { split.cleanup() }

        guard split.leftURL != nil || split.rightURL != nil else {
            throw STTError.emptyAudio
        }

        var allWords: [TimedWord] = []
        var detectedLanguage: String?

        if let leftURL = split.leftURL {
            let resp = try await transcribeMonoTrack(
                fileURL: leftURL,
                apiKey: apiKey,
                diarize: false,
                hints: hints
            )
            detectedLanguage = detectedLanguage ?? resp.languageCode
            let words = (resp.words ?? []).filter { $0.type != "spacing" }.map { word in
                TimedWord(
                    speakerId: "ch0_local",
                    channel: 0,
                    start: word.start ?? 0,
                    end: word.end ?? word.start ?? 0,
                    text: word.text
                )
            }
            allWords.append(contentsOf: words)
        }

        if let rightURL = split.rightURL {
            let resp = try await transcribeMonoTrack(
                fileURL: rightURL,
                apiKey: apiKey,
                diarize: true,
                hints: hints
            )
            detectedLanguage = detectedLanguage ?? resp.languageCode
            let words = (resp.words ?? []).filter { $0.type != "spacing" }.map { word in
                let rawSpeaker = word.speakerId ?? "speaker_0"
                return TimedWord(
                    speakerId: "ch1_\(rawSpeaker)",
                    channel: 1,
                    start: word.start ?? 0,
                    end: word.end ?? word.start ?? 0,
                    text: word.text
                )
            }
            allWords.append(contentsOf: words)
        }

        let utterances = Self.mergeWordsIntoUtterances(EchoWordFilter.removingEcho(from: allWords))
        return TranscriptResult(
            engineName: engineName,
            languageCode: detectedLanguage,
            utterances: utterances,
            durationSeconds: split.durationSeconds,
            micChannelSilent: split.leftURL == nil
        )
    }

    private func transcribeMonoTrack(
        fileURL: URL,
        apiKey: String,
        diarize: Bool,
        hints: TranscriptionHints
    ) async throws -> ScribeAPIResponse {
        let boundary = "SedaBoundary-\(UUID().uuidString)"
        let multipartFile = try buildMultipartFile(
            fileURL: fileURL,
            boundary: boundary,
            diarize: diarize,
            hints: hints
        )
        defer { try? removeSingleFileIfPresent(multipartFile) }

        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var attempt = 0
        var (data, response) = try await http.upload(for: req, fromFile: multipartFile)
        while response.statusCode == 429 {
            let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
                .flatMap { $0 >= 0 ? $0 : nil }
            guard attempt < maxRetries else {
                throw STTError.rateLimited(retryAfterSeconds: retryAfter)
            }
            attempt += 1
            let waitSec = min(retryAfter ?? (attempt * 2), 15)
            try await Task.sleep(for: .seconds(waitSec))
            (data, response) = try await http.upload(for: req, fromFile: multipartFile)
        }
        switch response.statusCode {
        case 200..<300:
            do {
                return try JSONDecoder().decode(ScribeAPIResponse.self, from: data)
            } catch {
                throw STTError.decodingFailed(error.localizedDescription)
            }
        case 401:
            throw STTError.unauthorized
        default:
            let body = String(data: data, encoding: .utf8) ?? ""
            throw STTError.apiError(response.statusCode, body)
        }
    }

    func buildMultipartFile(
        fileURL: URL,
        boundary: String,
        diarize: Bool,
        hints: TranscriptionHints,
        directory: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        let tempFile = directory.appendingPathComponent("seda-multipart-\(UUID().uuidString).tmp")
        try Data().write(to: tempFile, options: .withoutOverwriting)
        // The caller takes over cleanup only after the entire upload body has been written.
        var complete = false
        defer { if !complete { try? removeSingleFileIfPresent(tempFile) } }
        let handle = try FileHandle(forWritingTo: tempFile)
        defer { try? handle.close() }

        func writeField(_ name: String, _ value: String) throws {
            let chunk = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
            try handle.write(contentsOf: Data(chunk.utf8))
        }

        try writeField("model_id", hints.modelId)
        try writeField("diarize", diarize ? "true" : "false")
        try writeField("timestamps_granularity", "word")
        // Omit language_code by default so Scribe v2 auto-detects Persian + English code-switching cleanly.
        if let lang = hints.forceLanguageCode, !lang.isEmpty {
            try writeField("language_code", lang)
        }
        if diarize, let count = hints.expectedSpeakerCount, count > 0 {
            try writeField("num_speakers", String(count))
        }

        let fileHeader =
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\nContent-Type: audio/mp4\r\n\r\n"
        try handle.write(contentsOf: Data(fileHeader.utf8))

        let reader = try FileHandle(forReadingFrom: fileURL)
        defer { try? reader.close() }
        while true {
            let data = try reader.read(upToCount: 65_536) ?? Data()
            if data.isEmpty { break }
            try handle.write(contentsOf: data)
        }

        let footer = "\r\n--\(boundary)--\r\n"
        try handle.write(contentsOf: Data(footer.utf8))
        complete = true
        return tempFile
    }

    public static func mergeWordsIntoUtterances(_ words: [TimedWord], maxGapSeconds: TimeInterval = 2.0) -> [Utterance]
    {
        let sorted = words.sorted { lhs, rhs in
            if lhs.start == rhs.start { return lhs.channel < rhs.channel }
            return lhs.start < rhs.start
        }
        guard !sorted.isEmpty else { return [] }

        var utterances: [Utterance] = []
        var currentSpeaker = sorted[0].speakerId
        var currentChannel = sorted[0].channel
        var currentStart = sorted[0].start
        var currentEnd = sorted[0].end
        var buffer: [String] = [sorted[0].text]

        for word in sorted.dropFirst() {
            let sameSpeaker = word.speakerId == currentSpeaker
            let smallGap = (word.start - currentEnd) <= maxGapSeconds
            if sameSpeaker && smallGap {
                buffer.append(word.text)
                currentEnd = max(currentEnd, word.end)
            } else {
                utterances.append(
                    Utterance(
                        speakerId: currentSpeaker,
                        startTime: currentStart,
                        endTime: currentEnd,
                        text: joinWords(buffer),
                        channel: currentChannel
                    )
                )
                currentSpeaker = word.speakerId
                currentChannel = word.channel
                currentStart = word.start
                currentEnd = word.end
                buffer = [word.text]
            }
        }

        utterances.append(
            Utterance(
                speakerId: currentSpeaker,
                startTime: currentStart,
                endTime: currentEnd,
                text: joinWords(buffer),
                channel: currentChannel
            )
        )
        return utterances
    }

    private static func joinWords(_ words: [String]) -> String {
        words
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

public struct TimedWord: Sendable, Equatable {
    public let speakerId: String
    public let channel: Int
    public let start: TimeInterval
    public let end: TimeInterval
    public let text: String
}

private struct ScribeAPIResponse: Decodable {
    let languageCode: String?
    let text: String?
    let words: [ScribeWord]?

    enum CodingKeys: String, CodingKey {
        case languageCode = "language_code"
        case text
        case words
    }
}

private struct ScribeWord: Decodable {
    let text: String
    let start: Double?
    let end: Double?
    let type: String?
    let speakerId: String?

    enum CodingKeys: String, CodingKey {
        case text
        case start
        case end
        case type
        case speakerId = "speaker_id"
    }
}
