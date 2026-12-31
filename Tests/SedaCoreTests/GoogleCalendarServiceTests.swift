import Foundation
import Testing

@testable import SedaCore

private final class MockHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    var requests: [URLRequest] = []
    var handler: (@Sendable (URLRequest) throws -> (Data, Int))

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, Int)) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { requests.append(request) }
        let (data, code) = try handler(request)
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        return (data, resp)
    }

    func upload(for request: URLRequest, fromFile fileURL: URL) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request)
    }
}

@Suite("Google Calendar OAuth and event service")
struct GoogleCalendarServiceTests {
    @Test("PKCE pair generates URL-safe base64 S256 challenge")
    func pkceGeneration() {
        let pair = PKCEPair.generate()
        #expect(pair.verifier.count >= 40)
        #expect(!pair.verifier.contains("="))
        #expect(!pair.challenge.contains("+"))
        #expect(!pair.challenge.contains("/"))
    }

    @Test("Fetches expanded singleEvents across two Google accounts while skipping all-day and declined events")
    func multiAccountFetchAndFiltering() async throws {
        let secrets = InMemorySecretStore(initial: [
            .googleClientSecret: "sec_123",
            .googleRefreshToken(accountEmail: "ali@ovou.com"): "ref_ovou",
            .googleRefreshToken(accountEmail: "aliirani74@gmail.com"): "ref_personal",
        ])

        let mockHTTP = MockHTTPClient { req in
            let url = req.url!.absoluteString
            if url.contains("oauth2.googleapis.com/token") {
                let body = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
                let token = body.contains("ref_ovou") ? "tok_ovou" : "tok_personal"
                let json = #"{"access_token":"\#(token)","expires_in":3600}"#
                return (Data(json.utf8), 200)
            }
            if url.contains("/calendars/primary/events") {
                #expect(url.contains("singleEvents=true"))
                let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
                if auth == "Bearer tok_ovou" {
                    let json = """
                        {
                          "summary": "OVOU",
                          "items": [
                            {
                              "id": "all_day_1",
                              "summary": "Holiday",
                              "start": { "date": "2026-12-08" },
                              "end": { "date": "2026-12-09" }
                            },
                            {
                              "id": "declined_1",
                              "summary": "Optional Sync",
                              "start": { "dateTime": "2026-12-08T17:00:00Z" },
                              "end": { "dateTime": "2026-12-08T17:30:00Z" },
                              "attendees": [{ "email": "ali@ovou.com", "self": true, "responseStatus": "declined" }]
                            },
                            {
                              "id": "reza_1on1",
                              "summary": "1-1 with Reza",
                              "hangoutLink": "https://meet.google.com/aaa-bbbb-ccc",
                              "start": { "dateTime": "2026-12-08T18:00:00Z" },
                              "end": { "dateTime": "2026-12-08T18:45:00Z" },
                              "attendees": [
                                { "email": "ali@ovou.com", "displayName": "Ali", "self": true, "responseStatus": "accepted" },
                                { "email": "reza@ovou.com", "displayName": "Reza", "responseStatus": "accepted" }
                              ]
                            }
                          ]
                        }
                        """
                    return (Data(json.utf8), 200)
                } else {
                    let json = """
                        {
                          "summary": "Personal",
                          "items": [
                            {
                              "id": "quandri_sync",
                              "summary": "Quandri Onboarding",
                              "start": { "dateTime": "2026-12-08T19:00:00Z" },
                              "end": { "dateTime": "2026-12-08T19:30:00Z" }
                            }
                          ]
                        }
                        """
                    return (Data(json.utf8), 200)
                }
            }
            return (Data(), 404)
        }

        let oauth = GoogleOAuthClient(http: mockHTTP, secrets: secrets)
        let service = GoogleCalendarService(http: mockHTTP, oauth: oauth, secrets: secrets)
        let config = SedaConfig(
            googleClientId: "cid_123",
            googleAccounts: [
                GoogleAccountConfig(email: "ali@ovou.com"),
                GoogleAccountConfig(email: "aliirani74@gmail.com"),
            ]
        )

        let start = ISO8601DateFormatter().date(from: "2026-12-08T16:00:00Z")!
        let end = ISO8601DateFormatter().date(from: "2026-12-08T21:00:00Z")!
        let events = try await service.fetchEvents(from: start, to: end, config: config)

        #expect(events.count == 2)
        #expect(events[0].title == "1-1 with Reza")
        #expect(events[0].remoteAttendees.map(\.bestName) == ["Reza"])
        #expect(events[1].title == "Quandri Onboarding")

        let duringReza = ISO8601DateFormatter().date(from: "2026-12-08T18:02:00Z")!
        #expect(GoogleCalendarService.activeEvent(in: events, at: duringReza)?.eventId == "reza_1on1")
    }

    @Test("Refresh token invalid_grant throws typed GoogleOAuthError.invalidGrant")
    func invalidGrantError() async throws {
        let secrets = InMemorySecretStore(initial: [
            .googleClientSecret: "sec_123",
            .googleRefreshToken(accountEmail: "ali@ovou.com"): "expired_ref",
        ])
        let mockHTTP = MockHTTPClient { _ in
            (Data(#"{"error":"invalid_grant"}"#.utf8), 400)
        }
        let oauth = GoogleOAuthClient(http: mockHTTP, secrets: secrets)

        await #expect(throws: GoogleOAuthError.invalidGrant(accountEmail: "ali@ovou.com")) {
            _ = try await oauth.validAccessToken(for: "ali@ovou.com", clientId: "cid", clientSecret: "sec_123")
        }
    }
}

extension GoogleCalendarServiceTests {
    @Test("Only a 401 forces the next calendar request to refresh", arguments: [401, 503], [true, false])
    func calendarErrors(status: Int, listing: Bool) async throws {
        let email = "test@example.com"
        let secrets = InMemorySecretStore(initial: [
            .googleClientSecret: "secret", .googleRefreshToken(accountEmail: email): "refresh",
        ])
        let client = MockHTTPClient { request in
            if request.url?.host == "oauth2.googleapis.com" {
                return (Data(#"{"access_token":"cached","expires_in":3600}"#.utf8), 200)
            }
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer cached")
            return (Data("failure".utf8), status)
        }
        let oauth = GoogleOAuthClient(http: client, secrets: secrets)
        let service = GoogleCalendarService(http: client, oauth: oauth, secrets: secrets)
        let config = SedaConfig(googleClientId: "client", googleAccounts: [GoogleAccountConfig(email: email)])
        for _ in 0..<2 {
            do {
                if listing {
                    _ = try await service.listCalendars(for: email, clientId: "client")
                } else {
                    _ = try await service.fetchEvents(from: .now, to: .now, config: config)
                }
                Issue.record("Expected an HTTP failure")
            } catch HTTPClientError.statusCode(let code, let message) {
                #expect(code == status)
                #expect(message == (listing || status != 401 ? "failure" : "Unauthorized"))
            }
        }
        await oauth.invalidateCachedToken(for: email, matching: "obsolete")
        if status == 503 {
            _ = try await oauth.validAccessToken(for: email, clientId: "client", clientSecret: "secret")
        }
        let refreshes = client.requests.filter { $0.url?.host == "oauth2.googleapis.com" }
        #expect(refreshes.count == (status == 401 ? 2 : 1))
    }

    @Test("Calendar fallback skips cancelled and malformed entries and selects the video link")
    func eventFallbacks() async throws {
        let email = "test@example.com"
        let secrets = InMemorySecretStore(initial: [
            .googleClientSecret: "secret", .googleRefreshToken(accountEmail: email): "refresh",
        ])
        let client = MockHTTPClient { request in
            if request.url?.host == "oauth2.googleapis.com" {
                return (Data(#"{"access_token":"cached","expires_in":3600}"#.utf8), 200)
            }
            if request.url?.lastPathComponent == "calendarList" { return (Data("{}".utf8), 200) }
            #expect(request.url?.path.hasSuffix("/primary/events") == true)
            let json = """
                {"items":[
                    {"id":"cancelled","status":"cancelled"},
                    {"id":"broken","start":{"dateTime":"invalid"},"end":{"dateTime":"invalid"}},
                    {"id":"valid","start":{"dateTime":"2026-12-08T18:00:00.100Z"},
                    "end":{"dateTime":"2026-12-08T18:45:00.100Z"},
                    "attendees":[{},{"email":"TEST@example.com"}],
                    "conferenceData":{"entryPoints":[{"entryPointType":"phone","uri":"tel:123"},
                    {"entryPointType":"video","uri":"https://example.com/video"}]}}
                ]}
                """
            return (Data(json.utf8), 200)
        }
        let oauth = GoogleOAuthClient(http: client, secrets: secrets)
        let service = GoogleCalendarService(http: client, oauth: oauth, secrets: secrets)
        let accounts = [
            GoogleAccountConfig(email: "skip@example.com", needsReauth: true),
            GoogleAccountConfig(email: email, selectedCalendarIds: []),
        ]
        let config = SedaConfig(googleClientId: "client", googleAccounts: accounts)
        let calendars = try await service.listCalendars(for: email, clientId: "client")
        #expect(calendars.isEmpty)
        let events = try await service.fetchEvents(from: .now, to: .now, config: config)
        #expect(events.map(\.eventId) == ["valid"])
        let event = try #require(events.first)
        #expect(event.title == "Untitled Meeting")
        #expect(event.calendarName == email)
        #expect(event.attendees.map(\.isSelf) == [true])
        #expect(event.conferenceURL == "https://example.com/video")
    }
}

extension GoogleCalendarServiceTests {
    @Test("A calendar ID occupies one path component and an omitted events array is empty")
    func calendarPathComponent() async throws {
        let email = "fixture@example.test"
        let secrets = InMemorySecretStore(initial: [
            .googleClientSecret: "secret", .googleRefreshToken(accountEmail: email): "refresh",
        ])
        let http = MockHTTPClient { request in
            if request.url?.host == "oauth2.googleapis.com" {
                return (Data(#"{"access_token":"fixture","expires_in":3600}"#.utf8), 200)
            }
            return (Data("{}".utf8), 200)
        }
        let oauth = GoogleOAuthClient(http: http, secrets: secrets)
        let service = GoogleCalendarService(http: http, oauth: oauth, secrets: secrets)
        let id = "team/a?b#c%2F +@"
        let account = GoogleAccountConfig(email: email, selectedCalendarIds: [id])
        let config = SedaConfig(googleClientId: "client", googleAccounts: [account])
        let events = try await service.fetchEvents(
            from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 60), config: config)
        #expect(events.isEmpty)
        #expect(http.requests.count == 2)
        let url = try #require(http.requests.last?.url)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.percentEncodedPath == "/calendar/v3/calendars/team%2Fa%3Fb%23c%252F%20+@/events")
        #expect(components.fragment == nil)
        #expect(components.queryItems?.map(\.name) == ["singleEvents", "orderBy", "timeMin", "timeMax"])
        #expect(
            components.queryItems?.compactMap(\.value) == [
                "true", "startTime", "1970-01-01T00:00:00Z", "1970-01-01T00:01:00Z",
            ])
    }

    @Test("Missing client secrets skip event refresh and prevent calendar listing without network access")
    func missingCalendarSecret() async throws {
        let secrets = InMemorySecretStore(initial: [:])
        let http = MockHTTPClient { _ in
            Issue.record("Unexpected network request")
            return (Data(), 500)
        }
        let oauth = GoogleOAuthClient(http: http, secrets: secrets)
        let service = GoogleCalendarService(http: http, oauth: oauth, secrets: secrets)
        let email = "fixture@example.test"
        let config = SedaConfig(googleClientId: "client", googleAccounts: [GoogleAccountConfig(email: email)])
        let events = try await service.fetchEvents(from: .now, to: .now, config: config)
        #expect(events.isEmpty)
        await #expect(throws: GoogleOAuthError.missingClientCredentials) {
            _ = try await service.listCalendars(for: email, clientId: "client")
        }
        #expect(http.requests.isEmpty)
    }
}
