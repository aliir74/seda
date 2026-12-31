import Foundation
import Network
import Security
import Testing
import os

@testable import SedaCore

private final class OAuthMockHTTP: HTTPClient, @unchecked Sendable {
    let handler: @Sendable (URLRequest) throws -> (Data, Int)
    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, Int)) { self.handler = handler }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (d, c) = try handler(request)
        return (d, HTTPURLResponse(url: request.url!, statusCode: c, httpVersion: nil, headerFields: nil)!)
    }
    func upload(for request: URLRequest, fromFile fileURL: URL) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request)
    }
}

@Suite("URLSessionHTTPClient and GoogleOAuthClient edge cases")
struct HTTPClientAndOAuthTests {
    @Test("URLSessionHTTPClient performs real loopback GET and file upload")
    func realLoopbackHTTP() async throws {
        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "test.http.loopback")

        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let body = #"{"ok":true}"#
                let resp =
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        defer { listener.cancel() }
        let port = try await LoopbackOAuthServer.start(listener, on: queue)

        let client = URLSessionHTTPClient(timeoutIntervalForResource: 15)
        let url = URL(string: "http://127.0.0.1:\(port)/ping")!
        let (data, resp) = try await client.data(for: URLRequest(url: url))
        #expect(resp.statusCode == 200)
        #expect(String(data: data, encoding: .utf8) == #"{"ok":true}"#)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data("hello".utf8).write(to: tmp)
        var uploadReq = URLRequest(url: url)
        uploadReq.httpMethod = "POST"
        let (uData, uResp) = try await client.upload(for: uploadReq, fromFile: tmp)
        #expect(uResp.statusCode == 200)
        #expect(String(data: uData, encoding: .utf8) == #"{"ok":true}"#)

        #expect(HTTPClientError.nonHTTPResponse.errorDescription?.isEmpty == false)
        #expect(HTTPClientError.statusCode(502, "bad gateway").errorDescription?.contains("502") == true)
    }

    @Test("GoogleOAuthClient builds auth URL, exchanges code, caches tokens, and lists calendars")
    func oauthFlowsAndCalendarList() async throws {
        let secrets = InMemorySecretStore(initial: [
            .googleClientSecret: "sec",
            .googleRefreshToken(accountEmail: "demo@example.org"): "ref_tok",
        ])
        let mock = OAuthMockHTTP { req in
            let url = req.url!.absoluteString
            if url.contains("oauth2.googleapis.com/token") {
                let body = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
                if body.contains("bad_code") { return (Data("bad".utf8), 400) }
                if body.contains("server_err") { return (Data("err".utf8), 500) }
                return (Data(#"{"access_token":"at_1","expires_in":3600,"refresh_token":"rt_1"}"#.utf8), 200)
            }
            if url.contains("calendarList") {
                return (Data(#"{"items":[{"id":"primary","summary":"OVOU","primary":true}]}"#.utf8), 200)
            }
            if url.contains("/events") {
                return (Data("unauthorized".utf8), 401)
            }
            return (Data(), 404)
        }

        let oauth = GoogleOAuthClient(http: mock, secrets: secrets)
        let pkce = PKCEPair.generate()
        let authURL = await oauth.buildAuthorizationURL(
            clientId: "cid", redirectURI: "http://127.0.0.1:9999/cb", state: "st", pkce: pkce)
        #expect(authURL.absoluteString.contains("code_challenge_method=S256"))
        #expect(authURL.absoluteString.contains("openid"))

        let exchanged = try await oauth.exchangeAuthorizationCode(
            code: "good_code", clientId: "cid", clientSecret: "sec", redirectURI: "http://127.0.0.1:9999/cb",
            codeVerifier: pkce.verifier
        )
        #expect(exchanged.accessToken == "at_1")

        await #expect(throws: GoogleOAuthError.tokenExchangeFailed("HTTP 400: bad")) {
            _ = try await oauth.exchangeAuthorizationCode(
                code: "bad_code", clientId: "cid", clientSecret: "sec", redirectURI: "http://127.0.0.1:9999/cb",
                codeVerifier: pkce.verifier
            )
        }

        // Token caching + invalidation
        let t1 = try await oauth.validAccessToken(for: "demo@example.org", clientId: "cid", clientSecret: "sec")
        let t2 = try await oauth.validAccessToken(for: "demo@example.org", clientId: "cid", clientSecret: "sec")
        #expect(t1 == "at_1" && t2 == "at_1")
        await oauth.invalidateCachedToken(for: "demo@example.org")

        await #expect(throws: GoogleOAuthError.missingClientCredentials) {
            _ = try await oauth.validAccessToken(for: "demo@example.org", clientId: "", clientSecret: "")
        }

        await #expect(throws: GoogleOAuthError.invalidGrant(accountEmail: "unknown@example.org")) {
            _ = try await oauth.validAccessToken(for: "unknown@example.org", clientId: "cid", clientSecret: "sec")
        }

        let service = GoogleCalendarService(http: mock, oauth: oauth, secrets: secrets)
        let cals = try await service.listCalendars(for: "demo@example.org", clientId: "cid")
        #expect(cals.count == 1 && cals[0].summary == "OVOU")

        let cfg = SedaConfig(googleClientId: "cid", googleAccounts: [GoogleAccountConfig(email: "demo@example.org")])
        await #expect(throws: Error.self) {
            _ = try await service.fetchEvents(from: Date(), to: Date().addingTimeInterval(3600), config: cfg)
        }

        // Verify all GoogleOAuthError descriptions
        let errors: [GoogleOAuthError] = [
            .missingClientCredentials, .invalidState, .missingAuthorizationCode,
            .cancelledOrTimedOut, .invalidGrant(accountEmail: "a@b.com"),
            .tokenExchangeFailed("x"), .listenerFailed("y"),
        ]
        for err in errors {
            #expect(err.errorDescription?.isEmpty == false)
        }
    }

    @Test(
        "Full interactive loopback OAuth signInInteractively exchanges code and stores refresh token",
        .timeLimit(.minutes(1)))
    func interactiveLoopbackSignIn() async throws {
        let secrets = InMemorySecretStore()
        let mock = OAuthMockHTTP { req in
            let url = req.url!.absoluteString
            if url.contains("oauth2.googleapis.com/token") {
                let fields = String(decoding: req.httpBody ?? Data(), as: UTF8.self).components(separatedBy: "&")
                #expect(fields.contains("code=demo"))
                return (Data(#"{"access_token":"at_live","expires_in":3600,"refresh_token":"rt_live"}"#.utf8), 200)
            }
            if url.contains("userinfo") {
                return (Data(#"{"email":"demo@example.org"}"#.utf8), 200)
            }
            return (Data(), 404)
        }

        let oauth = GoogleOAuthClient(http: mock, secrets: secrets) { authURL in
            await Self.sendCallback(authURL, failure: nil)
        }

        let account = try await oauth.signInInteractively(clientId: "cid", clientSecret: "csec")
        #expect(account.email == "demo@example.org")
        #expect(try secrets.get(.googleRefreshToken(accountEmail: "demo@example.org")) == "rt_live")

        // Missing credentials throws immediately
        await #expect(throws: GoogleOAuthError.missingClientCredentials) {
            _ = try await oauth.signInInteractively(clientId: "", clientSecret: "")
        }
    }

    @Test("KeychainStore persists, updates, reads, and deletes isolated test secrets")
    func keychainStoreLifecycle() throws {
        let value = OSAllocatedUnfairLock(initialState: Data?.none)
        let operations = KeychainStore.Operations(
            read: { _, output in
                guard let data = value.withLock({ $0 }) else { return errSecItemNotFound }
                output?.pointee = data as NSData
                return errSecSuccess
            },
            update: { _, attributes in
                let bytes = (attributes as NSDictionary)[kSecValueData] as? Data
                return value.withLock { item in
                    guard item != nil else { return errSecItemNotFound }
                    item = bytes
                    return errSecSuccess
                }
            },
            add: { query, _ in
                let bytes = (query as NSDictionary)[kSecValueData] as? Data
                return value.withLock { item in
                    guard item == nil else { return errSecDuplicateItem }
                    item = bytes
                    return errSecSuccess
                }
            },
            delete: { _ in
                value.withLock { item in
                    guard item != nil else { return errSecItemNotFound }
                    item = nil
                    return errSecSuccess
                }
            })
        let store = KeychainStore(service: "fixture", operations: operations)
        #expect(KeychainStore().service == "com.aliirani.seda")

        #expect(try store.get(.elevenLabsAPIKey) == nil)
        try store.set("secret_v1", for: .elevenLabsAPIKey)
        #expect(try store.get(.elevenLabsAPIKey) == "secret_v1")
        try store.set("secret_v2", for: .elevenLabsAPIKey)
        #expect(try store.get(.elevenLabsAPIKey) == "secret_v2")
        try store.delete(.elevenLabsAPIKey)
        #expect(try store.get(.elevenLabsAPIKey) == nil)
        try store.delete(.elevenLabsAPIKey)  // idempotent delete
    }
}

extension HTTPClientAndOAuthTests {
    @Test func tokenFormsPreserveReservedCharacters() async throws {
        let mock = OAuthMockHTTP { request in
            let fields = String(decoding: request.httpBody ?? Data(), as: UTF8.self).components(separatedBy: "&")
            #expect(fields.contains("client_secret=a%2Bb%26c%3Dd%25%20%C3%A9"))
            if fields.contains("grant_type=authorization_code") {
                #expect(fields.count == 6)
                #expect(fields.contains("redirect_uri=http%3A%2F%2F127.0.0.1%2Fcallback"))
                #expect(fields.contains("code_verifier=Example-1._~%0A%F0%9F%8C%8D"))
                #expect(fields.contains("code=x%2By%26z"))
                return (Data([0xff]), 400)
            }
            #expect(fields.count == 4)
            #expect(fields.contains("refresh_token=x%2By%26z"))
            return (Data([0xff]), 503)
        }
        let client = GoogleOAuthClient(http: mock, secrets: InMemorySecretStore())
        await #expect(throws: GoogleOAuthError.tokenExchangeFailed("HTTP 400: ")) {
            _ = try await client.exchangeAuthorizationCode(
                code: "x+y&z", clientId: "id", clientSecret: "a+b&c=d% é",
                redirectURI: "http://127.0.0.1/callback", codeVerifier: "Example-1._~\n🌍")
        }
        await #expect(throws: GoogleOAuthError.tokenExchangeFailed("HTTP 503: ")) {
            _ = try await client.refreshAccessToken(
                refreshToken: "x+y&z", clientId: "id", clientSecret: "a+b&c=d% é", accountEmail: "demo@example.org")
        }
    }

    private struct ReadOnlySecrets: SecretStore {
        func get(_ key: SecretKey) -> String? { nil }
        func set(_ value: String, for key: SecretKey) { Issue.record("Unexpected token write") }
        func delete(_ key: SecretKey) { Issue.record("Unexpected token deletion") }
    }

    private static func sendCallback(_ url: URL, failure: GoogleOAuthError?) async {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        guard let redirect = items?.first(where: { $0.name == "redirect_uri" })?.value,
            let state = items?.first(where: { $0.name == "state" })?.value,
            var callback = URLComponents(string: redirect), callback.host == "127.0.0.1",
            callback.scheme == "http", callback.port != nil
        else {
            Issue.record("Missing state or invalid loopback redirect")
            return
        }
        callback.queryItems = [
            URLQueryItem(name: "state", value: failure == .invalidState ? "wrong" : state),
            URLQueryItem(name: "code", value: failure == .missingAuthorizationCode ? "" : "demo"),
        ]
        do {
            let target = try #require(callback.url)
            let (_, response) = try await URLSession.shared.data(from: target)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            if failure == nil {
                let icon = try #require(URL(string: "/favicon.ico", relativeTo: target))
                let (_, ignored) = try await URLSession.shared.data(from: icon)
                #expect((ignored as? HTTPURLResponse)?.statusCode == 404)
            }
        } catch {
            Issue.record(error)
        }
    }

    @Test(.timeLimit(.minutes(1))) func rejectedSignInCallbacksDoNotSaveTokens() async throws {
        for failure in [
            GoogleOAuthError.invalidState, .missingAuthorizationCode, .tokenExchangeFailed("userinfo HTTP 403"),
        ] {
            let secrets = ReadOnlySecrets()
            let mock = OAuthMockHTTP { request in
                #expect(failure == .tokenExchangeFailed("userinfo HTTP 403"))
                if request.url?.path == "/token" {
                    return (Data(#"{"access_token":"demo","expires_in":3600,"refresh_token":"example"}"#.utf8), 200)
                }
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer demo")
                return (Data(), 403)
            }
            let client = GoogleOAuthClient(http: mock, secrets: secrets) { url in
                await Self.sendCallback(url, failure: failure)
            }
            await #expect(throws: failure) {
                _ = try await client.signInInteractively(clientId: "demo", clientSecret: "example")
            }
        }
    }
}

extension HTTPClientAndOAuthTests {
    @Test func callbackNeedsCompleteRequestLine() {
        let line = Data("GET /oauth2callback?state=abc&code=x%2By HTTP/1.1\r\n".utf8)
        #expect(OAuthRequestLine.parse(line, complete: true) == .callback(["state": "abc", "code": "x+y"]))
        for length in 0..<line.count {
            #expect(OAuthRequestLine.parse(line.prefix(length)) == .incomplete)
            #expect(OAuthRequestLine.parse(line.prefix(length), complete: true) == nil)
        }
        #expect(OAuthRequestLine.parse(line) == .callback(["state": "abc", "code": "x+y"]))
        let oversized = Data(repeating: 65, count: OAuthRequestLine.limit)
        #expect(OAuthRequestLine.parse(oversized) == .rejected)
        #expect(OAuthRequestLine.parse(oversized, complete: true) == .rejected)
        for request in [
            "GET /favicon.ico", "GET /oauth2callback?", "POST /oauth2callback?code=x",
            "GET /oauth2callback-extra?state=x",
        ] {
            #expect(OAuthRequestLine.parse(Data("\(request) HTTP/1.1\r\n".utf8)) == .rejected)
        }
    }
}

extension HTTPClientAndOAuthTests {
    @Test(.timeLimit(.minutes(1)))
    func loopbackWaitTimesOutWithoutCallback() async throws {
        let server = try LoopbackOAuthServer()
        _ = try await server.start()
        defer { server.stop() }
        await #expect(throws: GoogleOAuthError.cancelledOrTimedOut) {
            _ = try await server.waitForCallback(timeoutSeconds: 0.05)
        }
    }

    private func sendPart(_ text: String, to connection: NWConnection, final: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: Data(text.utf8), contentContext: final ? .finalMessage : .defaultMessage,
                isComplete: true,
                completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
        }
    }

    private func readReply(_ connection: NWConnection) async throws -> Data {
        var reply = Data()
        while true {
            let (chunk, finished): (Data, Bool) = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { bytes, _, complete, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: (bytes ?? Data(), complete))
                    }
                }
            }
            reply.append(chunk)
            if finished { return reply }
        }
    }

    private func connect(port: UInt16) -> NWConnection {
        let client = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        client.start(queue: .global())
        return client
    }

    @Test(.timeLimit(.minutes(1)))
    func loopbackClosesStalledRequestWithoutEndingSignIn() async throws {
        let server = try LoopbackOAuthServer(connectionTimeout: 0.5)
        let port = try await server.start()
        defer { server.stop() }
        let stalled = connect(port: port)
        defer { stalled.cancel() }
        // A broken server deadline must fail the read instead of hanging this test.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak stalled] in stalled?.cancel() }
        try await sendPart("GET /oauth2callback?state=partial", to: stalled)
        let empty = try await readReply(stalled)
        #expect(empty.isEmpty)

        let client = connect(port: port)
        defer { client.cancel() }
        try await sendPart("GET /oauth2callback?state=next&code=ok HTTP/1.1\r\n\r\n", to: client)
        let reply = try await readReply(client)
        #expect(String(decoding: reply, as: UTF8.self).hasPrefix("HTTP/1.1 200 OK"))
        let query = try await server.waitForCallback(timeoutSeconds: 2)
        #expect(query == ["state": "next", "code": "ok"])
    }

    @Test(.timeLimit(.minutes(1)))
    func loopbackIgnoresHalfCloseAndAcceptsSplitWrites() async throws {
        let server = try LoopbackOAuthServer()
        let port = try await server.start()
        defer { server.stop() }
        async let result = server.waitForCallback(timeoutSeconds: 8)
        let abandoned = connect(port: port)
        defer { abandoned.cancel() }
        try await sendPart("GET /oauth2callback?state=unfinished", to: abandoned, final: true)
        let empty = try await readReply(abandoned)
        #expect(empty.isEmpty)

        let client = connect(port: port)
        defer { client.cancel() }
        try await sendPart("GET /oauth2callback?state=ok&code=a%", to: client)
        try await Task.sleep(for: .milliseconds(50))
        try await sendPart("2Bb HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", to: client)
        let reply = try await readReply(client)
        #expect(String(decoding: reply, as: UTF8.self).hasPrefix("HTTP/1.1 200 OK"))
        let query = try await result
        #expect(query == ["state": "ok", "code": "a+b"])
    }
}

extension HTTPClientAndOAuthTests {
    @Test("Response validation rejects non-HTTP responses")
    func nonHTTPResponse() throws {
        let response = URLResponse(
            url: URL(fileURLWithPath: "/fixture"), mimeType: nil, expectedContentLength: 0, textEncodingName: nil)
        do {
            _ = try URLSessionHTTPClient.httpResponse(response)
            Issue.record("Accepted a non-HTTP response")
        } catch HTTPClientError.nonHTTPResponse {
            // Both transports must reject responses that cannot supply an HTTP status.
        }
    }
}

extension HTTPClientAndOAuthTests {
    @Test("Cancelling a pending sign-in ends its wait before the callback timeout", .timeLimit(.minutes(1)))
    func cancelPendingSignIn() async throws {
        let server = try LoopbackOAuthServer()
        _ = try await server.start()
        defer { server.stop() }
        let pending = Task { try await server.waitForCallback(timeoutSeconds: 4) }
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        pending.cancel()
        await #expect(throws: GoogleOAuthError.cancelledOrTimedOut) { try await pending.value }
        #expect(start.duration(to: .now) < .seconds(2))
    }

    @Test("An irrelevant request returns 404 and a repeated callback cannot replace the first", .timeLimit(.minutes(1)))
    func firstBufferedCallbackWins() async throws {
        let server = try LoopbackOAuthServer()
        let port = try await server.start()
        defer { server.stop() }
        for path in [
            "/favicon.ico", "/oauth2callback?", "/oauth2callback?x=1", "/oauth2callback?state=",
            "/oauth2callback?state=first&empty", "/oauth2callback?state=second",
        ] {
            let client = connect(port: port)
            defer { client.cancel() }
            try await sendPart("GET \(path) HTTP/1.1\r\n\r\n", to: client)
            let reply = try await readReply(client)
            let status = path.hasSuffix("first&empty") || path.hasSuffix("second") ? "200 OK" : "404 Not Found"
            #expect(String(decoding: reply, as: UTF8.self).hasPrefix("HTTP/1.1 " + status))
        }
        let query = try await server.waitForCallback(timeoutSeconds: 2)
        #expect(query == ["state": "first", "empty": ""])
        await #expect(throws: GoogleOAuthError.cancelledOrTimedOut) {
            _ = try await server.waitForCallback(timeoutSeconds: 1)
        }
    }
}

extension HTTPClientAndOAuthTests {
    @Test("Keychain reads distinguish missing, denied, malformed and valid data")
    func keychainReadResults() throws {
        func read(_ status: OSStatus, _ data: Data?) throws -> String? {
            let operations = KeychainStore.Operations(
                read: { query, output in
                    let fields = query as NSDictionary
                    #expect(fields[kSecAttrService] as? String == "fixture")
                    #expect(fields[kSecAttrAccount] as? String == SecretKey.googleClientSecret.accountName)
                    #expect(fields[kSecReturnData] as? Bool == true)
                    #expect(fields[kSecMatchLimit] as? String == kSecMatchLimitOne as String)
                    output?.pointee = data as NSData?
                    return status
                },
                update: { _, _ in
                    Issue.record("Unexpected update")
                    return errSecParam
                },
                add: { _, _ in
                    Issue.record("Unexpected add")
                    return errSecParam
                },
                delete: { _ in
                    Issue.record("Unexpected delete")
                    return errSecParam
                })
            return try KeychainStore(service: "fixture", operations: operations).get(.googleClientSecret)
        }
        #expect(try read(errSecItemNotFound, nil) == nil)
        #expect(try read(errSecSuccess, Data("café".utf8)) == "café")
        #expect(throws: KeychainError.invalidData) { try read(errSecSuccess, nil) }
        #expect(throws: KeychainError.invalidData) { try read(errSecSuccess, Data([0xff])) }
        #expect(throws: KeychainError.unexpectedStatus(errSecInteractionNotAllowed)) {
            try read(errSecInteractionNotAllowed, Data("ignored".utf8))
        }
    }

    @Test("Keychain adds only missing items and propagates write and delete failures")
    func keychainWriteResults() throws {
        let key = SecretKey.llmAPIKey(.gemini)
        let bytes = Data("sample-π".utf8)
        func store(_ status: OSStatus, add: OSStatus = errSecSuccess) -> KeychainStore {
            let operations = KeychainStore.Operations(
                read: { _, _ in
                    Issue.record("Unexpected read")
                    return errSecParam
                },
                update: { query, attributes in
                    let fields = query as NSDictionary
                    #expect(fields[kSecAttrAccount] as? String == key.accountName)
                    #expect(fields[kSecValueData] == nil)
                    #expect((attributes as NSDictionary)[kSecValueData] as? Data == bytes)
                    return status
                },
                add: { query, output in
                    #expect(output == nil)
                    #expect(status == errSecItemNotFound)
                    let fields = query as NSDictionary
                    #expect(fields[kSecAttrService] as? String == "fixture")
                    #expect(fields[kSecAttrAccount] as? String == key.accountName)
                    #expect(fields[kSecValueData] as? Data == bytes)
                    return add
                },
                delete: { query in
                    let fields = query as NSDictionary
                    #expect(fields[kSecAttrService] as? String == "fixture")
                    #expect(fields[kSecAttrAccount] as? String == key.accountName)
                    #expect(fields[kSecClass] as? String == kSecClassGenericPassword as String)
                    return status
                })
            return KeychainStore(service: "fixture", operations: operations)
        }
        for status in [errSecSuccess, errSecItemNotFound] {
            try store(status).set("sample-π", for: key)
            try store(status).delete(key)
        }
        #expect(throws: KeychainError.unexpectedStatus(errSecDuplicateItem)) {
            try store(errSecItemNotFound, add: errSecDuplicateItem).set("sample-π", for: key)
        }
        #expect(throws: KeychainError.unexpectedStatus(errSecAuthFailed)) {
            try store(errSecAuthFailed).set("sample-π", for: key)
        }
        #expect(throws: KeychainError.unexpectedStatus(errSecAuthFailed)) {
            try store(errSecAuthFailed).delete(key)
        }
    }
}

extension HTTPClientAndOAuthTests {
    @Test("Listener startup ends on failure, cancellation or an unusable port")
    func listenerStartupStates() async throws {
        typealias Event = (NWListener.State, UInt16?)
        func start(_ events: [Event]) async throws -> UInt16 {
            let (states, updates) = AsyncStream<Event>.makeStream()
            for event in events { updates.yield(event) }
            updates.finish()
            return try await LoopbackOAuthServer.waitForPort(states)
        }
        let error = NWError.posix(.EADDRINUSE)
        let port = try await start([(.setup, nil), (.waiting(error), nil), (.ready, 1234), (.cancelled, nil)])
        #expect(port == 1234)
        for missing in [nil, UInt16(0)] {
            await #expect(throws: GoogleOAuthError.listenerFailed("No local port assigned")) {
                try await start([(.ready, missing)])
            }
        }
        await #expect(throws: GoogleOAuthError.listenerFailed(error.localizedDescription)) {
            try await start([(.failed(error), nil)])
        }
        await #expect(throws: GoogleOAuthError.cancelledOrTimedOut) {
            try await start([(.cancelled, nil), (.ready, 1234)])
        }
    }

    @Test("Cancelling startup needs no further listener event", .timeLimit(.minutes(1)))
    func cancelListenerStartup() async {
        let (states, updates) = AsyncStream<(NWListener.State, UInt16?)>.makeStream()
        defer { updates.finish() }
        let startup = Task { try await LoopbackOAuthServer.waitForPort(states) }
        startup.cancel()
        await #expect(throws: GoogleOAuthError.cancelledOrTimedOut) { try await startup.value }
    }
}

extension HTTPClientAndOAuthTests {
    @Test("Cancelled sign-in cannot open the browser or exchange a token", .timeLimit(.minutes(1)))
    func cancelledInteractiveSignIn() async {
        let http = OAuthMockHTTP { _ in
            Issue.record("Cancelled sign-in sent a token request")
            return (Data(), 400)
        }
        let client = GoogleOAuthClient(http: http, secrets: ReadOnlySecrets()) { _ in
            Issue.record("Cancelled sign-in opened the browser")
        }
        let signIn = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.signInInteractively(clientId: "fixture", clientSecret: "fixture")
        }
        await #expect(throws: GoogleOAuthError.cancelledOrTimedOut) { try await signIn.value }
    }
}

extension HTTPClientAndOAuthTests {
    @MainActor @Test("Browser handoff checks cancellation on the main actor")
    func browserHandoff() async throws {
        let url = try #require(URL(string: "https://example.invalid/authorize?state=fixture"))
        var opened: [URL] = []
        func capture(_ url: URL) -> Bool {
            opened.append(url)
            return true
        }
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await GoogleOAuthClient.launchBrowser(url, override: nil, open: capture)
        }
        await #expect(throws: GoogleOAuthError.cancelledOrTimedOut) { try await cancelled.value }
        #expect(opened.isEmpty)
        try await GoogleOAuthClient.launchBrowser(url, override: nil, open: capture)
        #expect(opened == [url])
    }
}
