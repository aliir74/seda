import Foundation

public protocol HTTPClient: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func upload(for request: URLRequest, fromFile fileURL: URL) async throws -> (Data, HTTPURLResponse)
}

public enum HTTPClientError: Error, LocalizedError {
    case nonHTTPResponse
    case statusCode(Int, String)

    public var errorDescription: String? {
        switch self {
        case .nonHTTPResponse: return "Expected HTTPURLResponse"
        case .statusCode(let code, let body): return "HTTP \(code): \(body.prefix(300))"
        }
    }
}

public struct URLSessionHTTPClient: HTTPClient {
    public let session: URLSession

    public init(timeoutIntervalForResource: TimeInterval = 300) {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = timeoutIntervalForResource
        self.session = URLSession(configuration: cfg)
    }

    static func httpResponse(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw HTTPClientError.nonHTTPResponse }
        return http
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        return (data, try Self.httpResponse(response))
    }

    public func upload(for request: URLRequest, fromFile fileURL: URL) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.upload(for: request, fromFile: fileURL)
        return (data, try Self.httpResponse(response))
    }
}
