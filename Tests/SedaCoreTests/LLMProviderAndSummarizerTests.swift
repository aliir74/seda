import Foundation
import Testing

@testable import SedaCore

private final class StubHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    var lastRequest: URLRequest?
    let handler: @Sendable (URLRequest) throws -> (Data, Int)

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, Int)) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { lastRequest = request }
        let (data, code) = try handler(request)
        return (data, HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }

    func upload(for request: URLRequest, fromFile fileURL: URL) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request)
    }
}

@Suite("LLM providers, factory, and MeetingSummarizer")
struct LLMProviderAndSummarizerTests {
    @Test("AnthropicLLMProvider sends typed JSON, parses text, and handles errors")
    func anthropicProvider() async throws {
        let okHTTP = StubHTTP { req in
            #expect(req.value(forHTTPHeaderField: "x-api-key") == "ak_test")
            #expect(req.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
            let body = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
            #expect(body.contains("claude-sonnet"))
            return (Data(#"{"content":[{"type":"text","text":"Hello from Claude"}]}"#.utf8), 200)
        }
        let provider = AnthropicLLMProvider(http: okHTTP, apiKey: "ak_test", model: "claude-sonnet")
        #expect(try await provider.complete(systemPrompt: "sys", userPrompt: "usr") == "Hello from Claude")

        let errHTTP = StubHTTP { _ in (Data("rate limit".utf8), 500) }
        let errProvider = AnthropicLLMProvider(http: errHTTP, apiKey: "k", model: "m")
        await #expect(throws: LLMError.apiError(500, "rate limit")) {
            _ = try await errProvider.complete(systemPrompt: "s", userPrompt: "u")
        }

        let emptyHTTP = StubHTTP { _ in (Data(#"{"content":[]}"#.utf8), 200) }
        let emptyProvider = AnthropicLLMProvider(http: emptyHTTP, apiKey: "k", model: "m")
        await #expect(throws: LLMError.emptyResponse) {
            _ = try await emptyProvider.complete(systemPrompt: "s", userPrompt: "u")
        }
    }

    @Test("OpenAICompatibleLLMProvider sends typed JSON, parses content, and handles errors")
    func openAIProvider() async throws {
        let okHTTP = StubHTTP { req in
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk_test")
            return (Data(#"{"choices":[{"message":{"content":"Hello from OpenAI"}}]}"#.utf8), 200)
        }
        let provider = OpenAICompatibleLLMProvider(http: okHTTP, apiKey: "sk_test", model: "gpt-4o")
        #expect(try await provider.complete(systemPrompt: "sys", userPrompt: "usr") == "Hello from OpenAI")

        let errHTTP = StubHTTP { _ in (Data("bad".utf8), 401) }
        let errProvider = OpenAICompatibleLLMProvider(http: errHTTP, apiKey: "k", model: "m")
        await #expect(throws: LLMError.apiError(401, "bad")) {
            _ = try await errProvider.complete(systemPrompt: "s", userPrompt: "u")
        }

        let emptyHTTP = StubHTTP { _ in (Data(#"{"choices":[]}"#.utf8), 200) }
        let emptyProvider = OpenAICompatibleLLMProvider(http: emptyHTTP, apiKey: "k", model: "m")
        await #expect(throws: LLMError.emptyResponse) {
            _ = try await emptyProvider.complete(systemPrompt: "s", userPrompt: "u")
        }
    }

    @Test("GeminiLLMProvider sends typed JSON, parses candidates, and handles errors")
    func geminiProvider() async throws {
        let okHTTP = StubHTTP { req in
            #expect(req.url?.absoluteString.contains("key=gk_test") == true)
            return (Data(#"{"candidates":[{"content":{"parts":[{"text":"Hello from Gemini"}]}}]}"#.utf8), 200)
        }
        let provider = GeminiLLMProvider(http: okHTTP, apiKey: "gk_test", model: "gemini-2.5-flash")
        #expect(try await provider.complete(systemPrompt: "sys", userPrompt: "usr") == "Hello from Gemini")

        let errHTTP = StubHTTP { _ in (Data("forbidden".utf8), 403) }
        let errProvider = GeminiLLMProvider(http: errHTTP, apiKey: "k", model: "m")
        await #expect(throws: LLMError.apiError(403, "forbidden")) {
            _ = try await errProvider.complete(systemPrompt: "s", userPrompt: "u")
        }

        let emptyHTTP = StubHTTP { _ in (Data(#"{"candidates":[]}"#.utf8), 200) }
        let emptyProvider = GeminiLLMProvider(http: emptyHTTP, apiKey: "k", model: "m")
        await #expect(throws: LLMError.emptyResponse) {
            _ = try await emptyProvider.complete(systemPrompt: "s", userPrompt: "u")
        }
    }

    @Test("LLMProviderFactory builds all three providers or nil when key is missing, and MeetingSummarizer summarizes")
    func factoryAndSummarizer() async throws {
        let secrets = InMemorySecretStore(initial: [
            .llmAPIKey(.anthropic): "ak",
            .llmAPIKey(.openAI): "ok",
            .llmAPIKey(.gemini): "gk",
        ])

        #expect(
            try LLMProviderFactory.make(settings: LLMSettings(provider: .anthropic), secrets: secrets)
                is AnthropicLLMProvider)
        #expect(
            try LLMProviderFactory.make(settings: LLMSettings(provider: .openAI), secrets: secrets)
                is OpenAICompatibleLLMProvider)
        #expect(
            try LLMProviderFactory.make(settings: LLMSettings(provider: .gemini), secrets: secrets) is GeminiLLMProvider
        )
        #expect(
            try LLMProviderFactory.make(settings: LLMSettings(provider: .anthropic), secrets: InMemorySecretStore())
                == nil)

        // Error descriptions
        #expect(LLMError.missingAPIKey(.anthropic).errorDescription?.contains("anthropic") == true)
        #expect(LLMError.apiError(500, "oops").errorDescription?.contains("500") == true)
        #expect(LLMError.emptyResponse.errorDescription?.isEmpty == false)

        // MeetingSummarizer
        let okHTTP = StubHTTP { _ in
            (Data(#"{"content":[{"type":"text","text":"- **Key Points:** Shipped v1"}]}"#.utf8), 200)
        }
        let llm = AnthropicLLMProvider(http: okHTTP, apiKey: "k", model: "m")
        let emptyMeeting = MeetingRecord(title: "Empty", startedAt: Date())
        #expect(try await MeetingSummarizer().summarize(meeting: emptyMeeting, llm: llm) == "")

        let fullMeeting = MeetingRecord(
            title: "Sprint",
            startedAt: Date(),
            transcript: TranscriptResult(
                engineName: "scribe",
                utterances: [
                    Utterance(speakerId: "ch0_local", startTime: 0, endTime: 5, text: "We shipped v1", channel: 0)
                ],
                durationSeconds: 5
            ),
            speakerMappings: [
                SpeakerMapping(speakerId: "ch0_local", displayName: "Ali", confidence: 1, source: .deterministic)
            ]
        )
        let summary = try await MeetingSummarizer().summarize(meeting: fullMeeting, llm: llm)
        #expect(summary.contains("Shipped v1"))
    }
}
