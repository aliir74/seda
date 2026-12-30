import Foundation

public protocol LLMProvider: Sendable {
    func complete(systemPrompt: String, userPrompt: String) async throws -> String
}

public enum LLMError: Error, LocalizedError, Equatable {
    case missingAPIKey(LLMProviderKind)
    case apiError(Int, String)
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let kind):
            return "API key missing for \(kind.rawValue). Configure it in Settings → Transcription & AI."
        case .apiError(let code, let body):
            return "LLM API error (HTTP \(code)): \(body.prefix(300))"
        case .emptyResponse:
            return "LLM returned an empty response."
        }
    }
}

public struct AnthropicLLMProvider: LLMProvider {
    private struct RequestBody: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }
        let model: String
        let maxTokens: Int
        let system: String
        let messages: [Message]

        enum CodingKeys: String, CodingKey {
            case model
            case maxTokens = "max_tokens"
            case system
            case messages
        }
    }

    private struct ResponseBody: Decodable {
        struct Block: Decodable {
            let type: String
            let text: String?
        }
        let content: [Block]
    }

    private let http: HTTPClient
    private let apiKey: String
    private let model: String
    private let endpoint: URL

    public init(
        http: HTTPClient = URLSessionHTTPClient(),
        apiKey: String,
        model: String,
        baseURL: String? = nil
    ) {
        self.http = http
        self.apiKey = apiKey
        self.model = model
        self.endpoint = URL(string: baseURL ?? "https://api.anthropic.com/v1/messages")!
    }

    public func complete(systemPrompt: String, userPrompt: String) async throws -> String {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let payload = RequestBody(
            model: model,
            maxTokens: 1024,
            system: systemPrompt,
            messages: [.init(role: "user", content: userPrompt)]
        )
        req.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await http.data(for: req)
        guard (200..<300).contains(response.statusCode) else {
            throw LLMError.apiError(response.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        let decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
        let text = decoded.content.compactMap(\.text).joined(separator: "\n").trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw LLMError.emptyResponse }
        return text
    }
}

public struct OpenAICompatibleLLMProvider: LLMProvider {
    private struct RequestBody: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }
        let model: String
        let messages: [Message]
    }

    private struct ResponseBody: Decodable {
        struct Choice: Decodable {
            struct Msg: Decodable { let content: String? }
            let message: Msg
        }
        let choices: [Choice]
    }

    private let http: HTTPClient
    private let apiKey: String
    private let model: String
    private let endpoint: URL

    public init(
        http: HTTPClient = URLSessionHTTPClient(),
        apiKey: String,
        model: String,
        baseURL: String? = nil
    ) {
        self.http = http
        self.apiKey = apiKey
        self.model = model
        self.endpoint = URL(string: baseURL ?? "https://api.openai.com/v1/chat/completions")!
    }

    public func complete(systemPrompt: String, userPrompt: String) async throws -> String {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let payload = RequestBody(
            model: model,
            messages: [
                .init(role: "system", content: systemPrompt),
                .init(role: "user", content: userPrompt),
            ]
        )
        req.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await http.data(for: req)
        guard (200..<300).contains(response.statusCode) else {
            throw LLMError.apiError(response.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        let decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
        let text = decoded.choices.first?.message.content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { throw LLMError.emptyResponse }
        return text
    }
}

public struct GeminiLLMProvider: LLMProvider {
    private struct RequestBody: Encodable {
        struct Part: Encodable { let text: String }
        struct Content: Encodable { let parts: [Part] }
        let systemInstruction: Content
        let contents: [Content]

        enum CodingKeys: String, CodingKey {
            case systemInstruction = "system_instruction"
            case contents
        }
    }

    private struct ResponseBody: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable { let text: String? }
                let parts: [Part]
            }
            let content: Content
        }
        let candidates: [Candidate]?
    }

    private let http: HTTPClient
    private let apiKey: String
    private let model: String

    public init(http: HTTPClient = URLSessionHTTPClient(), apiKey: String, model: String) {
        self.http = http
        self.apiKey = apiKey
        self.model = model
    }

    public func complete(systemPrompt: String, userPrompt: String) async throws -> String {
        let urlStr = "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent?key=\(apiKey)"
        var req = URLRequest(url: URL(string: urlStr)!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let payload = RequestBody(
            systemInstruction: .init(parts: [.init(text: systemPrompt)]),
            contents: [.init(parts: [.init(text: userPrompt)])]
        )
        req.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await http.data(for: req)
        guard (200..<300).contains(response.statusCode) else {
            throw LLMError.apiError(response.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        let decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
        let text =
            decoded.candidates?.first?.content.parts.compactMap(\.text).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { throw LLMError.emptyResponse }
        return text
    }
}

public struct LLMProviderFactory: Sendable {
    public static func make(
        settings: LLMSettings,
        secrets: SecretStore,
        http: HTTPClient = URLSessionHTTPClient()
    ) throws -> LLMProvider? {
        guard let apiKey = try secrets.get(.llmAPIKey(settings.provider)), !apiKey.isEmpty else {
            return nil
        }
        switch settings.provider {
        case .anthropic:
            return AnthropicLLMProvider(http: http, apiKey: apiKey, model: settings.model, baseURL: settings.baseURL)
        case .openAI:
            return OpenAICompatibleLLMProvider(
                http: http, apiKey: apiKey, model: settings.model, baseURL: settings.baseURL)
        case .gemini:
            return GeminiLLMProvider(http: http, apiKey: apiKey, model: settings.model)
        }
    }
}
