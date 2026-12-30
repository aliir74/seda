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
