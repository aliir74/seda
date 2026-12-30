import Foundation

public struct GoogleCalendarListItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let summary: String
    public let primary: Bool?

    public init(id: String, summary: String, primary: Bool? = nil) {
        self.id = id
        self.summary = summary
        self.primary = primary
    }
}

public protocol CalendarEventsProviding: Sendable {
    func fetchEvents(from start: Date, to end: Date, config: SedaConfig) async throws -> [CalendarEventContext]
}

public actor GoogleCalendarService: CalendarEventsProviding {
    private let http: HTTPClient
    private let oauth: GoogleOAuthClient
    private let secrets: SecretStore

    public init(http: HTTPClient = URLSessionHTTPClient(), oauth: GoogleOAuthClient, secrets: SecretStore) {
        self.http = http
        self.oauth = oauth
        self.secrets = secrets
    }

    public func listCalendars(for accountEmail: String, clientId: String) async throws -> [GoogleCalendarListItem] {
        let clientSecret = (try secrets.get(.googleClientSecret)) ?? ""
        let token = try await oauth.validAccessToken(for: accountEmail, clientId: clientId, clientSecret: clientSecret)
        let url = URL(string: "https://www.googleapis.com/calendar/v3/users/me/calendarList")!
        let data = try await calendarData(url, accountEmail: accountEmail, token: token)
        struct ListResp: Decodable { let items: [GoogleCalendarListItem]? }
        return try JSONDecoder().decode(ListResp.self, from: data).items ?? []
    }

    public func fetchEvents(from start: Date, to end: Date, config: SedaConfig) async throws -> [CalendarEventContext] {
        let clientSecret = (try secrets.get(.googleClientSecret)) ?? ""
        guard !config.googleClientId.isEmpty, !clientSecret.isEmpty else { return [] }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let timeMin = iso.string(from: start)
        let timeMax = iso.string(from: end)

        var allEvents: [CalendarEventContext] = []

        for account in config.googleAccounts where !account.needsReauth {
            let token = try await oauth.validAccessToken(
                for: account.email,
                clientId: config.googleClientId,
                clientSecret: clientSecret
            )

            let calIds = account.selectedCalendarIds.isEmpty ? ["primary"] : account.selectedCalendarIds
            for calId in calIds {
                let events = try await fetchCalendarEvents(
                    accountEmail: account.email,
                    calendarId: calId,
                    timeMin: timeMin,
                    timeMax: timeMax,
                    accessToken: token
                )
                allEvents.append(contentsOf: events)
            }
        }

        return allEvents.sorted { $0.startDate < $1.startDate }
    }

    public static func activeEvent(
        in events: [CalendarEventContext],
        at now: Date,
        graceSeconds: TimeInterval = 300
    ) -> CalendarEventContext? {
        let candidates = events.filter { event in
            let windowStart = event.startDate.addingTimeInterval(-graceSeconds)
            let windowEnd = event.endDate.addingTimeInterval(graceSeconds)
            return now >= windowStart && now <= windowEnd
        }
        // A meeting in progress beats one only inside its grace window (the one that just ended,
        // or the next one starting soon); among grace matches, the nearest wins. Ties keep list order.
        func distance(_ event: CalendarEventContext) -> TimeInterval {
            if now < event.startDate { return event.startDate.timeIntervalSince(now) }
            if now > event.endDate { return now.timeIntervalSince(event.endDate) }
            return 0
        }
        return candidates.enumerated().min { lhs, rhs in
            let (dl, dr) = (distance(lhs.element), distance(rhs.element))
            return dl == dr ? lhs.offset < rhs.offset : dl < dr
        }?.element
    }

    private func calendarData(
        _ url: URL, accountEmail: String, token: String, unauthorizedMessage: String? = nil
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await http.data(for: request)
        if response.statusCode == 401 {
            await oauth.invalidateCachedToken(for: accountEmail, matching: token)
            if let unauthorizedMessage { throw HTTPClientError.statusCode(401, unauthorizedMessage) }
        }
        guard (200..<300).contains(response.statusCode) else {
            throw HTTPClientError.statusCode(response.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    private func fetchCalendarEvents(
        accountEmail: String,
        calendarId: String,
        timeMin: String,
        timeMax: String,
        accessToken: String
    ) async throws -> [CalendarEventContext] {
        let encodedCal = calendarId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? calendarId
        var components = URLComponents(string: "https://www.googleapis.com/calendar/v3/calendars/\(encodedCal)/events")!
        components.queryItems = [
            URLQueryItem(name: "singleEvents", value: "true"),
            URLQueryItem(name: "orderBy", value: "startTime"),
            URLQueryItem(name: "timeMin", value: timeMin),
            URLQueryItem(name: "timeMax", value: timeMax),
        ]

        let data = try await calendarData(
            components.url!, accountEmail: accountEmail, token: accessToken, unauthorizedMessage: "Unauthorized")
        let decoded = try JSONDecoder().decode(GoogleEventsResponse.self, from: data)
        let calName = decoded.summary ?? accountEmail
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFallback = ISO8601DateFormatter()
        isoFallback.formatOptions = [.withInternetDateTime]

        var results: [CalendarEventContext] = []
        for item in decoded.items ?? [] {
            // Skip cancelled events and all-day events (which have `date` instead of `dateTime`)
            if item.status == "cancelled" { continue }
            guard let startStr = item.start?.dateTime, let endStr = item.end?.dateTime else { continue }
            guard let startDate = iso.date(from: startStr) ?? isoFallback.date(from: startStr),
                let endDate = iso.date(from: endStr) ?? isoFallback.date(from: endStr)
            else {
                continue
            }

            let attendees: [Attendee] = (item.attendees ?? []).compactMap { raw in
                guard let email = raw.email else { return nil }
                return Attendee(
                    email: email,
                    displayName: raw.displayName,
                    isSelf: raw.isSelf ?? (email.caseInsensitiveCompare(accountEmail) == .orderedSame),
                    responseStatus: raw.responseStatus
                )
            }

            // Skip events the user explicitly declined
            if attendees.contains(where: { $0.isSelf && $0.responseStatus == "declined" }) {
                continue
            }

            results.append(
                CalendarEventContext(
                    eventId: item.id,
                    accountEmail: accountEmail,
                    calendarId: calendarId,
                    calendarName: calName,
                    title: item.summary ?? "Untitled Meeting",
                    startDate: startDate,
                    endDate: endDate,
                    conferenceURL: item.hangoutLink
                        ?? item.conferenceData?.entryPoints?.first(where: { $0.entryPointType == "video" })?.uri,
                    attendees: attendees
                )
            )
        }
        return results
    }
}

private struct GoogleEventsResponse: Decodable {
    let summary: String?
    let items: [GoogleEventItem]?
}

private struct GoogleEventItem: Decodable {
    let id: String
    let status: String?
    let summary: String?
    let hangoutLink: String?
    let conferenceData: ConferenceData?
    let start: EventDateTime?
    let end: EventDateTime?
    let attendees: [GoogleAttendee]?

    struct EventDateTime: Decodable {
        let date: String?
        let dateTime: String?
    }

    struct ConferenceData: Decodable {
        let entryPoints: [EntryPoint]?
        struct EntryPoint: Decodable {
            let entryPointType: String?
            let uri: String?
        }
    }

    struct GoogleAttendee: Decodable {
        let email: String?
        let displayName: String?
        let isSelf: Bool?
        let responseStatus: String?

        enum CodingKeys: String, CodingKey {
            case email
            case displayName
            case isSelf = "self"
            case responseStatus
        }
    }
}
