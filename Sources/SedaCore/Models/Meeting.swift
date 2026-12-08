import Foundation

public struct Attendee: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { email.lowercased() }
    public let email: String
    public let displayName: String?
    public let isSelf: Bool
    public let responseStatus: String?

    public init(
        email: String,
        displayName: String? = nil,
        isSelf: Bool = false,
        responseStatus: String? = nil
    ) {
        self.email = email
        self.displayName = displayName
        self.isSelf = isSelf
        self.responseStatus = responseStatus
    }

    public var bestName: String {
        if let displayName, !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return displayName
        }
        return email.split(separator: "@").first.map(String.init) ?? email
    }
}

public struct CalendarEventContext: Codable, Sendable, Equatable {
    public let eventId: String
    public let accountEmail: String
    public let calendarId: String
    public let calendarName: String
    public let title: String
    public let startDate: Date
    public let endDate: Date
    public let conferenceURL: String?
    public let attendees: [Attendee]

    public init(
        eventId: String,
        accountEmail: String,
        calendarId: String,
        calendarName: String,
        title: String,
        startDate: Date,
        endDate: Date,
        conferenceURL: String? = nil,
        attendees: [Attendee] = []
    ) {
        self.eventId = eventId
        self.accountEmail = accountEmail
        self.calendarId = calendarId
        self.calendarName = calendarName
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.conferenceURL = conferenceURL
        self.attendees = attendees
    }

    public var remoteAttendees: [Attendee] {
        attendees.filter { !$0.isSelf && $0.responseStatus != "declined" }
    }
}

public enum SpeakerAttributionSource: String, Codable, Sendable, Equatable {
    case deterministic
    case llm
    case manual
}

public struct SpeakerMapping: Codable, Sendable, Equatable, Identifiable {
    public var id: String { speakerId }
    public let speakerId: String
    public var displayName: String
    public var confidence: Double
    public var source: SpeakerAttributionSource
    public var reason: String?

    public init(
        speakerId: String,
        displayName: String,
        confidence: Double,
        source: SpeakerAttributionSource,
        reason: String? = nil
    ) {
        self.speakerId = speakerId
        self.displayName = displayName
        self.confidence = confidence
        self.source = source
        self.reason = reason
    }

    public var needsConfirmation: Bool {
        source == .llm && confidence < 0.9
    }
}

public struct Utterance: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let speakerId: String
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public let text: String
    public let channel: Int

    public init(
        id: UUID = UUID(),
        speakerId: String,
        startTime: TimeInterval,
        endTime: TimeInterval,
        text: String,
        channel: Int
    ) {
        self.id = id
        self.speakerId = speakerId
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.channel = channel
    }
}

public struct TranscriptResult: Codable, Sendable, Equatable {
    public let engineName: String
    public let languageCode: String?
    public let utterances: [Utterance]
    public let durationSeconds: TimeInterval

    public init(
        engineName: String,
        languageCode: String? = nil,
        utterances: [Utterance],
        durationSeconds: TimeInterval
    ) {
        self.engineName = engineName
        self.languageCode = languageCode
        self.utterances = utterances
        self.durationSeconds = durationSeconds
    }

    public var uniqueSpeakerIds: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for u in utterances {
            if seen.insert(u.speakerId).inserted {
                ordered.append(u.speakerId)
            }
        }
        return ordered
    }
}

public enum RecordingStatus: String, Codable, Sendable, Equatable {
    case recording
    case transcribing
    case needsReview
    case synced
    case failed
}

public struct MeetingRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var title: String
    public let startedAt: Date
    public var endedAt: Date?
    public var durationSeconds: TimeInterval
    public var status: RecordingStatus
    public var calendarEvent: CalendarEventContext?
    public var audioPath: String?
    public var markdownPath: String?
    public var transcript: TranscriptResult?
    public var speakerMappings: [SpeakerMapping]
    public var summaryMarkdown: String?
    public var pinAudio: Bool
    public var lastError: String?
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        startedAt: Date,
        endedAt: Date? = nil,
        durationSeconds: TimeInterval = 0,
        status: RecordingStatus = .recording,
        calendarEvent: CalendarEventContext? = nil,
        audioPath: String? = nil,
        markdownPath: String? = nil,
        transcript: TranscriptResult? = nil,
        speakerMappings: [SpeakerMapping] = [],
        summaryMarkdown: String? = nil,
        pinAudio: Bool = false,
        lastError: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.status = status
        self.calendarEvent = calendarEvent
        self.audioPath = audioPath
        self.markdownPath = markdownPath
        self.transcript = transcript
        self.speakerMappings = speakerMappings
        self.summaryMarkdown = summaryMarkdown
        self.pinAudio = pinAudio
        self.lastError = lastError
        self.updatedAt = updatedAt
    }

    public func resolvedSpeakerName(for speakerId: String) -> String {
        if let mapping = speakerMappings.first(where: { $0.speakerId == speakerId }) {
            return mapping.displayName
        }
        return speakerId
    }

    public var unconfirmedSpeakerCount: Int {
        speakerMappings.filter(\.needsConfirmation).count
    }

    public var resolvedSpeakerNames: [String] {
        var seen = Set<String>()
        var names: [String] = []
        for mapping in speakerMappings {
            if seen.insert(mapping.displayName).inserted {
                names.append(mapping.displayName)
            }
        }
        return names
    }
}
