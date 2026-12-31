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

/// One person in a meeting: every speaker ID mapped to the same display name.
public struct SpeakerGroup: Sendable, Equatable, Identifiable {
    public let mappings: [SpeakerMapping]

    /// The first mapping supplies the stable group ID and display name.
    /// - Precondition: A speaker group needs at least one mapping.
    public init(mappings: [SpeakerMapping]) {
        precondition(!mappings.isEmpty)
        self.mappings = mappings
    }

    public var id: String { primary.speakerId }
    public var speakerIds: [String] { mappings.map(\.speakerId) }
    public var displayName: String { primary.displayName }
    public var isLocal: Bool { speakerIds.contains("ch0_local") }
    /// Unconfirmed while any ID in the group is still a guess, so a shaky merge stays visible.
    public var needsConfirmation: Bool { mappings.contains(where: \.needsConfirmation) }
    private var weakest: SpeakerMapping {
        mappings.dropFirst().reduce(primary) { current, next in
            next.confidence < current.confidence ? next : current
        }
    }
    public var confidence: Double { weakest.confidence }
    /// The hint of the shakiest member only, so it explains why the group is flagged
    /// (nil when that member gave no reason, rather than borrowing a confident member's evidence).
    public var reason: String? {
        weakest.reason
    }

    /// The mapping that represents the group (first appearance).
    public var primary: SpeakerMapping { mappings[0] }

    /// Grouping key: same name (case-insensitive). The local mic never groups with a remote ID,
    /// so a remote speaker who shares the user's name cannot hide or rename the mic channel.
    static func key(for mapping: SpeakerMapping) -> String {
        let name = mapping.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return mapping.speakerId == "ch0_local" ? "local:" + name : "remote:" + name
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
    /// True when the local mic channel (Ch0) held no audible signal, so the local user is absent.
    /// Optional so records saved before this field existed still decode.
    public let micChannelSilent: Bool?

    public init(
        engineName: String,
        languageCode: String? = nil,
        utterances: [Utterance],
        durationSeconds: TimeInterval,
        micChannelSilent: Bool? = nil
    ) {
        self.engineName = engineName
        self.languageCode = languageCode
        self.utterances = utterances
        self.durationSeconds = durationSeconds
        self.micChannelSilent = micChannelSilent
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
    // Absent for legacy records and audio deliberately retained on an earlier export.
    var pendingAudioDeletion: String?
    public var pinAudio: Bool
    public var lastError: String?
    /// Non-fatal problems found while processing (silent mic, failed speaker attribution).
    /// Optional so records saved before this field existed still decode.
    public var notices: [String]?
    public var updatedAt: Date

    /// Every top-level key this build writes. `MeetingStore.save` keeps any other key already in
    /// the file (see `ForwardCompatibleJSON`); a test checks this list against a full record.
    public static let knownKeys: Set<String> = [
        "id", "title", "startedAt", "endedAt", "durationSeconds", "status", "calendarEvent",
        "audioPath", "markdownPath", "transcript", "speakerMappings", "summaryMarkdown",
        "pinAudio", "pendingAudioDeletion", "lastError", "notices", "updatedAt",
    ]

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
        notices: [String]? = nil,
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
        self.notices = notices
        self.updatedAt = updatedAt
    }

    /// The group's name, so every ID of one person prints the same spelling everywhere.
    public func resolvedSpeakerName(for speakerId: String) -> String {
        guard let index = speakerMappings.firstIndex(where: { $0.speakerId == speakerId }) else { return speakerId }
        let mapping = speakerMappings[index]
        let key = SpeakerGroup.key(for: mapping)
        let earlier = speakerMappings[..<index].first { SpeakerGroup.key(for: $0) == key }
        return earlier?.displayName ?? mapping.displayName
    }

    /// Unconfirmed people (not raw speaker IDs), so one person split across two IDs counts once.
    public var unconfirmedSpeakerCount: Int {
        speakerGroups.filter(\.needsConfirmation).count
    }

    /// Speaker mappings grouped by display name (case-insensitive), in first-appearance order.
    /// The diarizer can split one person into several IDs; once those IDs share a name they show
    /// as one speaker. Raw IDs stay untouched in the transcript, so a wrong merge stays reversible.
    public var speakerGroups: [SpeakerGroup] {
        var order: [String] = []
        var buckets: [String: [SpeakerMapping]] = [:]
        for mapping in speakerMappings {
            let key = SpeakerGroup.key(for: mapping)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(mapping)
        }
        return order.compactMap { key in buckets[key].map(SpeakerGroup.init(mappings:)) }
    }

    /// Confirms `newName` for `speakerId` and, unless `onlyThisId`, every ID already grouped with it.
    /// `onlyThisId` splits one ID out of a wrong merge.
    public mutating func renameSpeakerGroup(containing speakerId: String, to newName: String, onlyThisId: Bool = false)
    {
        let ids = onlyThisId ? [speakerId] : Set(speakerIdsInGroup(of: speakerId))
        // Merging into an existing person keeps that person's spelling ("zahra", not "Zahra").
        let isLocal = speakerId == "ch0_local"
        let newKey = SpeakerGroup.key(
            for: SpeakerMapping(speakerId: speakerId, displayName: newName, confidence: 1, source: .manual))
        let newName =
            speakerMappings.first {
                !ids.contains($0.speakerId) && ($0.speakerId == "ch0_local") == isLocal
                    && SpeakerGroup.key(for: $0) == newKey
            }?.displayName ?? newName
        var found = false
        for idx in speakerMappings.indices where ids.contains(speakerMappings[idx].speakerId) {
            found = true
            speakerMappings[idx].displayName = newName
            speakerMappings[idx].confidence = 1.0
            speakerMappings[idx].source = .manual
            speakerMappings[idx].reason = nil
        }
        if !found {
            speakerMappings.append(
                SpeakerMapping(speakerId: speakerId, displayName: newName, confidence: 1.0, source: .manual)
            )
        }
        if status == .needsReview && unconfirmedSpeakerCount == 0 {
            status = .synced
        }
    }

    /// Compare the edit target independently of ordering and attribution metadata.
    public struct SpeakerEditTarget: Equatable, Sendable {
        public let names: [String: String]
        // A fresh transcription can reuse speaker IDs and fallback names.
        private let utterances: [Utterance]?
        fileprivate init(names: [String: String], utterances: [Utterance]?) {
            self.names = names
            self.utterances = utterances
        }
    }

    public func speakerEditTarget(containing speakerId: String) -> SpeakerEditTarget {
        let ids = Set(speakerIdsInGroup(of: speakerId))
        var names: [String: String] = [:]
        for mapping in speakerMappings where ids.contains(mapping.speakerId) {
            names[mapping.speakerId] = mapping.displayName
        }
        return SpeakerEditTarget(names: names, utterances: transcript?.utterances)
    }

    /// All speaker IDs that share a display name with `speakerId` (including itself).
    public func speakerIdsInGroup(of speakerId: String) -> [String] {
        guard let mapping = speakerMappings.first(where: { $0.speakerId == speakerId }) else {
            return [speakerId]
        }
        let key = SpeakerGroup.key(for: mapping)
        return speakerMappings.filter { SpeakerGroup.key(for: $0) == key }.map(\.speakerId)
    }

    public var resolvedSpeakerNames: [String] {
        speakerGroups.map(\.displayName)
    }
}

/// Audio metadata can be indefinite or too large to convert directly to Int.
public enum MeetingTime {
    case minutes, elapsed, timestamp

    private static func whole(_ value: Double) -> Int {
        guard value > 0 else { return 0 }
        return Int(exactly: value.rounded(.down)) ?? 0
    }

    public static func roundedMinutes(_ seconds: TimeInterval) -> Int {
        whole((seconds / 60).rounded())
    }

    public func label(_ seconds: TimeInterval) -> String {
        let total = Self.whole(seconds)
        let hours = total / 3600
        let minutes = self == .minutes ? total / 60 : total / 60 % 60
        let clock = String(format: "%02lld:%02lld", Int64(minutes), Int64(total % 60))
        guard hours > 0, self != .minutes else { return clock }
        let prefix = self == .elapsed ? String(hours) : String(format: "%02lld", Int64(hours))
        return prefix + ":" + clock
    }
}
