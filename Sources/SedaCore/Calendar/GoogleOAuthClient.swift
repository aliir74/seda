import AppKit
import CryptoKit
import Foundation
import Network

public enum GoogleOAuthError: Error, LocalizedError, Equatable {
    case missingClientCredentials
    case invalidState
    case missingAuthorizationCode
    case cancelledOrTimedOut
    case invalidGrant(accountEmail: String)
    case tokenExchangeFailed(String)
    case listenerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingClientCredentials:
            return "Google OAuth Client ID and Client Secret are required in Settings → Calendars."
        case .invalidState:
            return "OAuth state mismatch; possible CSRF or stale callback."
        case .missingAuthorizationCode:
            return "Google OAuth callback did not contain an authorization code."
        case .cancelledOrTimedOut:
            return "Google sign-in timed out before completing."
        case .invalidGrant(let email):
            return "Google session for \(email) expired (invalid_grant). Please reconnect in Settings."
        case .tokenExchangeFailed(let msg):
            return "Google token exchange failed: \(msg)"
        case .listenerFailed(let msg):
            return "Failed to start local OAuth callback listener: \(msg)"
        }
    }
}

public struct OAuthTokenResponse: Codable, Sendable, Equatable {
    public let accessToken: String
    public let expiresIn: Int
    public let refreshToken: String?
    public let idToken: String?
    public let tokenType: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case idToken = "id_token"
        case tokenType = "token_type"
    }
}

public struct PKCEPair: Sendable, Equatable {
    public let verifier: String
    public let challenge: String

    public static func generate() -> PKCEPair {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = Data(bytes).base64URLEncodedString()
        let digest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = Data(digest).base64URLEncodedString()
        return PKCEPair(verifier: verifier, challenge: challenge)
    }
}

public actor GoogleOAuthClient {
    private static let authEndpoint = "https://accounts.google.com/o/oauth2/v2/auth"
    private static let tokenEndpoint = "https://oauth2.googleapis.com/token"
    private static let userInfoEndpoint = "https://www.googleapis.com/oauth2/v2/userinfo"
    private static let scopes = "https://www.googleapis.com/auth/calendar.readonly openid email"

    private let http: HTTPClient
    private let secrets: SecretStore
    private let openBrowser: (@Sendable (URL) async -> Void)?
    private var accessTokenCache: [String: (token: String, expiresAt: Date)] = [:]

    public init(
        http: HTTPClient = URLSessionHTTPClient(),
        secrets: SecretStore,
        openBrowser: (@Sendable (URL) async -> Void)? = nil
    ) {
        self.http = http
        self.secrets = secrets
        self.openBrowser = openBrowser
    }

    public func buildAuthorizationURL(
        clientId: String,
        redirectURI: String,
        state: String,
        pkce: PKCEPair
    ) -> URL {
        var components = URLComponents(string: Self.authEndpoint)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.scopes),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent select_account"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        return components.url!
    }

    // Check cancellation after the main actor hop, immediately before launching the browser.
    @MainActor static func launchBrowser(
        _ url: URL, override: (@Sendable (URL) async -> Void)?, open: (URL) -> Bool = NSWorkspace.shared.open
    ) async throws {
        guard !Task.isCancelled else { throw GoogleOAuthError.cancelledOrTimedOut }
        if let override {
            await override(url)
        } else {
            _ = open(url)
        }
    }

    /// Runs RFC 8252 loopback OAuth 2.0 PKCE sign-in on IPv4 `127.0.0.1` ephemeral port.
    public func signInInteractively(clientId: String, clientSecret: String) async throws -> GoogleAccountConfig {
        guard !clientId.isEmpty, !clientSecret.isEmpty else {
            throw GoogleOAuthError.missingClientCredentials
        }

        let pkce = PKCEPair.generate()
        let state = UUID().uuidString
        let server = try LoopbackOAuthServer()
        defer { server.stop() }
        let port = try await server.start()

        let redirectURI = "http://127.0.0.1:\(port)/oauth2callback"
        let authURL = buildAuthorizationURL(clientId: clientId, redirectURI: redirectURI, state: state, pkce: pkce)

        try await Self.launchBrowser(authURL, override: openBrowser)

        let callbackQuery = try await server.waitForCallback(timeoutSeconds: 180)
        guard callbackQuery["state"] == state else {
            throw GoogleOAuthError.invalidState
        }
        guard let code = callbackQuery["code"], !code.isEmpty else {
            throw GoogleOAuthError.missingAuthorizationCode
        }

        let tokenResp = try await exchangeAuthorizationCode(
            code: code,
            clientId: clientId,
            clientSecret: clientSecret,
            redirectURI: redirectURI,
            codeVerifier: pkce.verifier
        )

        let email = try await fetchUserEmail(accessToken: tokenResp.accessToken)
        if let refresh = tokenResp.refreshToken {
            try secrets.set(refresh, for: .googleRefreshToken(accountEmail: email))
        }
        accessTokenCache[email.lowercased()] = (
            tokenResp.accessToken,
            Date().addingTimeInterval(TimeInterval(max(60, tokenResp.expiresIn - 60)))
        )
        return GoogleAccountConfig(email: email, selectedCalendarIds: ["primary"], needsReauth: false)
    }

    public func validAccessToken(
        for accountEmail: String,
        clientId: String,
        clientSecret: String,
        now: Date = Date()
    ) async throws -> String {
        let key = accountEmail.lowercased()
        if let cached = accessTokenCache[key], cached.expiresAt > now {
            return cached.token
        }
        guard !clientId.isEmpty, !clientSecret.isEmpty else {
            throw GoogleOAuthError.missingClientCredentials
        }
        guard let refreshToken = try secrets.get(.googleRefreshToken(accountEmail: accountEmail)), !refreshToken.isEmpty
        else {
            throw GoogleOAuthError.invalidGrant(accountEmail: accountEmail)
        }

        let refreshed = try await refreshAccessToken(
            refreshToken: refreshToken,
            clientId: clientId,
            clientSecret: clientSecret,
            accountEmail: accountEmail
        )
        let expiresAt = now.addingTimeInterval(TimeInterval(max(60, refreshed.expiresIn - 60)))
        accessTokenCache[key] = (refreshed.accessToken, expiresAt)
        return refreshed.accessToken
    }

    // A late 401 for an earlier request must not evict a newer token.
    func invalidateCachedToken(for accountEmail: String, matching rejected: String) {
        guard accessTokenCache[accountEmail.lowercased()]?.token == rejected else { return }
        invalidateCachedToken(for: accountEmail)
    }

    public func invalidateCachedToken(for accountEmail: String) {
        accessTokenCache.removeValue(forKey: accountEmail.lowercased())
    }

    public func exchangeAuthorizationCode(
        code: String,
        clientId: String,
        clientSecret: String,
        redirectURI: String,
        codeVerifier: String
    ) async throws -> OAuthTokenResponse {
        var req = URLRequest(url: URL(string: Self.tokenEndpoint)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formEncoded([
            "grant_type": "authorization_code",
            "code": code,
            "client_id": clientId,
            "client_secret": clientSecret,
            "redirect_uri": redirectURI,
            "code_verifier": codeVerifier,
        ])

        let (data, response) = try await http.data(for: req)
        guard (200..<300).contains(response.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw GoogleOAuthError.tokenExchangeFailed("HTTP \(response.statusCode): \(body)")
        }
        return try JSONDecoder().decode(OAuthTokenResponse.self, from: data)
    }

    public func refreshAccessToken(
        refreshToken: String,
        clientId: String,
        clientSecret: String,
        accountEmail: String
    ) async throws -> OAuthTokenResponse {
        var req = URLRequest(url: URL(string: Self.tokenEndpoint)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formEncoded([
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientId,
            "client_secret": clientSecret,
        ])

        let (data, response) = try await http.data(for: req)
        guard (200..<300).contains(response.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if body.contains("invalid_grant") {
                throw GoogleOAuthError.invalidGrant(accountEmail: accountEmail)
            }
            throw GoogleOAuthError.tokenExchangeFailed("HTTP \(response.statusCode): \(body)")
        }
        return try JSONDecoder().decode(OAuthTokenResponse.self, from: data)
    }

    private func fetchUserEmail(accessToken: String) async throws -> String {
        var req = URLRequest(url: URL(string: Self.userInfoEndpoint)!)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await http.data(for: req)
        guard (200..<300).contains(response.statusCode) else {
            throw GoogleOAuthError.tokenExchangeFailed("userinfo HTTP \(response.statusCode)")
        }
        struct UserInfo: Decodable { let email: String }
        return try JSONDecoder().decode(UserInfo.self, from: data).email
    }

    private func formEncoded(_ params: [String: String]) -> Data {
        // Form parsers treat a literal + as a space and & as a field separator.
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)
        let hex = Array("0123456789ABCDEF".utf8)
        func encode(_ text: String) -> String {
            var bytes: [UInt8] = []
            for byte in text.utf8 {
                if unreserved.contains(byte) {
                    bytes.append(byte)
                } else {
                    bytes.append(UInt8(ascii: "%"))
                    bytes.append(hex[Int(byte >> 4)])
                    bytes.append(hex[Int(byte & 15)])
                }
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        let fields = params.map { key, value in "\(encode(key))=\(encode(value))" }
        return Data(fields.joined(separator: "&").utf8)
    }
}

enum OAuthRequestLine: Equatable {
    case incomplete, rejected
    case callback([String: String])

    static let limit = 8192

    /// Reject oversized lines even at EOF. Close shorter truncated lines without a reply.
    static func parse(_ data: Data, complete: Bool = false) -> Self? {
        guard let end = data.range(of: Data([13, 10])) else {
            guard data.count < limit else { return .rejected }
            return complete ? nil : .incomplete
        }
        let parts = String(decoding: data[..<end.lowerBound], as: UTF8.self).split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", parts[2].hasPrefix("HTTP/"),
            parts[1].hasPrefix("/oauth2callback?"),
            let items = URLComponents(string: String(parts[1]))?.queryItems
        else { return .rejected }
        var query: [String: String] = [:]
        for item in items {
            query[item.name] = item.value ?? ""
        }
        guard let state = query["state"], !state.isEmpty else { return .rejected }
        return .callback(query)
    }
}

/// Minimal IPv4-only (`127.0.0.1`) loopback HTTP listener for RFC 8252 OAuth callbacks.
final class LoopbackOAuthServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.aliirani.seda.oauth-loopback")
    // One listener serves one sign-in. All state transitions run on queue.
    private enum Callback {
        case idle
        case buffered([String: String])
        case waiting(CheckedContinuation<[String: String], Error>)
        case finished
    }
    private var callback = Callback.idle

    private let connectionTimeout: TimeInterval

    init(connectionTimeout: TimeInterval = 10) throws {
        self.connectionTimeout = connectionTimeout
        let params = NWParameters.tcp
        if let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: params)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        return try await Self.start(listener, on: queue)
    }

    static func start(_ listener: NWListener, on queue: DispatchQueue) async throws -> UInt16 {
        let (states, updates) = AsyncStream<(NWListener.State, UInt16?)>.makeStream()
        listener.stateUpdateHandler = { [weak listener] state in
            updates.yield((state, listener?.port?.rawValue))
        }
        defer {
            listener.stateUpdateHandler = nil
            updates.finish()
        }
        listener.start(queue: queue)
        return try await waitForPort(states)
    }

    // A cancelled task stops waiting even if Network never sends another state.
    static func waitForPort(_ states: AsyncStream<(NWListener.State, UInt16?)>) async throws -> UInt16 {
        for await (state, port) in states {
            switch state {
            case .ready:
                guard let port, port != 0 else {
                    throw GoogleOAuthError.listenerFailed("No local port assigned")
                }
                return port
            case .failed(let error):
                throw GoogleOAuthError.listenerFailed(error.localizedDescription)
            case .cancelled:
                throw GoogleOAuthError.cancelledOrTimedOut
            default:
                continue
            }
        }
        throw GoogleOAuthError.cancelledOrTimedOut
    }

    func waitForCallback(timeoutSeconds: TimeInterval) async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async { [self] in
                    switch self.callback {
                    case .buffered(let query):
                        self.callback = .finished
                        cont.resume(returning: query)
                    case .idle:
                        self.callback = .waiting(cont)
                        self.queue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                            self?.endWait()
                        }
                    case .waiting, .finished:
                        cont.resume(throwing: GoogleOAuthError.cancelledOrTimedOut)
                    }
                }
            }
        } onCancel: {
            self.stop()
        }
    }

    private func endWait() {
        let previous = callback
        callback = .finished
        if case .waiting(let pending) = previous {
            pending.resume(throwing: GoogleOAuthError.cancelledOrTimedOut)
        }
    }

    func stop() {
        listener.cancel()
        queue.async { self.endWait() }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + connectionTimeout) { [weak connection] in connection?.cancel() }
        readRequest(connection, buffer: Data())
    }

    private func readRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: OAuthRequestLine.limit - buffer.count) {
            [weak self] data, _, complete, error in
            // Network may deliver EOF with the final bytes or as a separate empty receive.
            let bytes = buffer + (data ?? Data())
            guard let self, error == nil,
                let request = OAuthRequestLine.parse(bytes, complete: data == nil || complete)
            else {
                connection.cancel()
                return
            }
            let queryMap: [String: String]
            switch request {
            case .incomplete:
                self.readRequest(connection, buffer: bytes)
                return
            case .rejected:
                let reply = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            case .callback(let query):
                queryMap = query
            }
            let html =
                "<html><body style='font-family:-apple-system;padding:32px'><h2>Seda connected</h2><p>You can close this tab and return to Seda.</p></body></html>"
            let response =
                "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
            // Keep the connection alive until Network has processed the entire response.
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })

            switch self.callback {
            case .waiting(let pending):
                self.callback = .finished
                pending.resume(returning: queryMap)
            case .idle:
                self.callback = .buffered(queryMap)
            case .buffered, .finished:
                break
            }
        }
    }
}

extension Data {
    fileprivate func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
