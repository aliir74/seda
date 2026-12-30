import Foundation

public struct GoogleAccountConfig: Codable, Sendable, Equatable, Identifiable {
    public var id: String { email.lowercased() }
    public let email: String
    public var displayName: String?
    public var selectedCalendarIds: [String]
    public var needsReauth: Bool

    public init(
        email: String,
        displayName: String? = nil,
        selectedCalendarIds: [String] = ["primary"],
        needsReauth: Bool = false
    ) {
        self.email = email
        self.displayName = displayName
        self.selectedCalendarIds = selectedCalendarIds
        self.needsReauth = needsReauth
    }
}

public struct RoutingRule: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var accountEmail: String?
    public var calendarId: String?
    public var titleRegex: String?
    public var outputFolder: String
    public var filenameTemplate: String
    public var audioSubfolder: String?
    public var generateSummary: Bool?

    public init(
        id: UUID = UUID(),
        name: String,
        accountEmail: String? = nil,
        calendarId: String? = nil,
        titleRegex: String? = nil,
        outputFolder: String,
        filenameTemplate: String = "{{date}}-{{slug}}.md",
        audioSubfolder: String? = nil,
        generateSummary: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.accountEmail = accountEmail
        self.calendarId = calendarId
        self.titleRegex = titleRegex
        self.outputFolder = outputFolder
        self.filenameTemplate = filenameTemplate
        self.audioSubfolder = audioSubfolder
        self.generateSummary = generateSummary
    }
}

extension CodingUserInfoKey {
    // A fallback is safe for reading older settings, but saving it would erase the original value.
    static let validatingConfigSave = CodingUserInfoKey(rawValue: "Seda.validatingConfigSave")!
}

public enum AudioRetentionMode: Codable, Sendable, Equatable {
    case nextToTranscript
    case appSupport(retentionDays: Int?)
    case deleteAfterTranscription

    private enum CodingKeys: String, CodingKey {
        case kind
        case retentionDays
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "nextToTranscript":
            self = .nextToTranscript
        case "appSupport":
            let days = try container.decodeIfPresent(Int.self, forKey: .retentionDays)
            self = .appSupport(retentionDays: days)
        case "deleteAfterTranscription":
            self = .deleteAfterTranscription
        default:
            if decoder.userInfo[.validatingConfigSave] != nil {
                throw DecodingError.dataCorruptedError(
                    forKey: .kind, in: container, debugDescription: "Unknown audio retention mode")
            }
            self = .nextToTranscript
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .nextToTranscript:
            try container.encode("nextToTranscript", forKey: .kind)
        case .appSupport(let days):
            try container.encode("appSupport", forKey: .kind)
            try container.encodeIfPresent(days, forKey: .retentionDays)
        case .deleteAfterTranscription:
            try container.encode("deleteAfterTranscription", forKey: .kind)
        }
    }
}

public enum STTProviderKind: String, Codable, Sendable, Equatable, CaseIterable {
    case elevenLabsScribeV2 = "elevenlabs_scribe_v2"
}

public struct STTSettings: Codable, Sendable, Equatable {
    public var provider: STTProviderKind
    public var modelId: String
    public var forceLanguageCode: String?

    public init(
        provider: STTProviderKind = .elevenLabsScribeV2,
        modelId: String = "scribe_v2",
        forceLanguageCode: String? = nil
    ) {
        self.provider = provider
        self.modelId = modelId
        self.forceLanguageCode = forceLanguageCode
    }
}

public enum LLMProviderKind: String, Codable, Sendable, Equatable, CaseIterable {
    case anthropic
    case openAI
    case gemini
}

public struct LLMSettings: Codable, Sendable, Equatable {
    public var provider: LLMProviderKind
    public var model: String
    public var baseURL: String?
    public var enableSummaryByDefault: Bool

    public init(
        provider: LLMProviderKind = .anthropic,
        model: String = "claude-sonnet-4-5",
        baseURL: String? = nil,
        enableSummaryByDefault: Bool = false
    ) {
        self.provider = provider
        self.model = model
        self.baseURL = baseURL
        self.enableSummaryByDefault = enableSummaryByDefault
    }
}

/// Which color theme Seda draws with. `.system` follows the macOS Light/Dark setting.
public enum AppearanceMode: String, Codable, Sendable, Equatable, CaseIterable {
    case system
    case light
    case dark

    public var displayName: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
}

/// What Seda does when a call starts during a scheduled calendar meeting.
public enum ScheduledMeetingStart: String, Codable, Sendable, Equatable, CaseIterable {
    /// Post a "Start recording / Don't record" notification and wait for the user.
    case ask
    /// Start recording without asking.
    case autoStart
    /// Do nothing; the call is treated like any other call.
    case off

    public var displayName: String {
        switch self {
        case .ask: return "Ask me"
        case .autoStart: return "Start recording"
        case .off: return "Do nothing"
        }
    }
}

public struct SedaConfig: Codable, Sendable, Equatable {
    public var userDisplayName: String
    public var defaultOutputFolder: String
    public var defaultFilenameTemplate: String
    public var routingRules: [RoutingRule]
    public var audioRetentionMode: AudioRetentionMode
    /// Legacy flag, kept only so older builds still decode the file. This build never reads it: voice
    /// processing cut the user's mic in live calls, so a stored `true` must not turn it back on.
    /// Written as `false` by default so an older build does not enable it either.
    public var voiceProcessingEnabled: Bool
    public var googleClientId: String
    public var googleAccounts: [GoogleAccountConfig]
    public var stt: STTSettings
    public var llm: LLMSettings
    public var postExportHookCommand: String?
    /// Legacy flag, kept only so builds before 0.6 still decode the file. It mirrors
    /// `scheduledMeetingStart == .autoStart`; this build never reads it, so a stored `true`
    /// from the old default does not keep auto-starting.
    public var autoStartScheduledMeetings: Bool
    public var promptAdHocCalls: Bool
    public var hangupSilenceTimeoutSeconds: TimeInterval
    /// Optional so a config.json written before this setting existed still decodes.
    public var meetingAutomation: MeetingAutomationSettings?
    /// Optional so a config.json written before this setting existed still decodes.
    public var appearanceMode: AppearanceMode?
    /// Optional so a config.json written before this setting existed still decodes (as `.ask`).
    public var scheduledMeetingStartMode: ScheduledMeetingStart?

    public init(
        userDisplayName: String = NSFullUserName().isEmpty ? "Me" : NSFullUserName(),
        defaultOutputFolder: String = "",
        defaultFilenameTemplate: String = "{{date}}-{{slug}}.md",
        routingRules: [RoutingRule] = [],
        audioRetentionMode: AudioRetentionMode = .nextToTranscript,
        voiceProcessingEnabled: Bool = false,
        googleClientId: String = "",
        googleAccounts: [GoogleAccountConfig] = [],
        stt: STTSettings = STTSettings(),
        llm: LLMSettings = LLMSettings(),
        postExportHookCommand: String? = nil,
        scheduledMeetingStart: ScheduledMeetingStart = .ask,
        promptAdHocCalls: Bool = true,
        hangupSilenceTimeoutSeconds: TimeInterval = 20,
        meetingAutomation: MeetingAutomationSettings? = nil,
        appearanceMode: AppearanceMode? = nil
    ) {
        self.scheduledMeetingStartMode = scheduledMeetingStart
        self.autoStartScheduledMeetings = scheduledMeetingStart == .autoStart
        self.userDisplayName = userDisplayName
        self.defaultOutputFolder = defaultOutputFolder
        self.defaultFilenameTemplate = defaultFilenameTemplate
        self.routingRules = routingRules
        self.audioRetentionMode = audioRetentionMode
        self.voiceProcessingEnabled = voiceProcessingEnabled
        self.googleClientId = googleClientId
        self.googleAccounts = googleAccounts
        self.stt = stt
        self.llm = llm
        self.postExportHookCommand = postExportHookCommand
        self.promptAdHocCalls = promptAdHocCalls
        self.hangupSilenceTimeoutSeconds = hangupSilenceTimeoutSeconds
        self.meetingAutomation = meetingAutomation
        self.appearanceMode = appearanceMode
    }

    /// Every top-level key this build writes. `ConfigManager.save` keeps any other key already in
    /// the file, so an older build never deletes a newer build's settings. A test checks this list
    /// against a fully populated config, so a new property cannot be left out.
    public static let knownKeys: Set<String> = [
        "userDisplayName", "defaultOutputFolder", "defaultFilenameTemplate", "routingRules",
        "audioRetentionMode", "voiceProcessingEnabled", "googleClientId", "googleAccounts",
        "stt", "llm", "postExportHookCommand", "autoStartScheduledMeetings", "promptAdHocCalls",
        "hangupSilenceTimeoutSeconds", "meetingAutomation", "appearanceMode", "scheduledMeetingStartMode",
    ]

    /// Non-optional view of `meetingAutomation` for settings bindings.
    public var automation: MeetingAutomationSettings {
        get { meetingAutomation ?? MeetingAutomationSettings() }
        set { meetingAutomation = newValue }
    }

    /// What to do when a scheduled meeting's call starts. Defaults to `.ask`.
    public var scheduledMeetingStart: ScheduledMeetingStart {
        get { scheduledMeetingStartMode ?? .ask }
        set {
            scheduledMeetingStartMode = newValue
            autoStartScheduledMeetings = newValue == .autoStart
        }
    }

    /// Non-optional view of `appearanceMode` for settings bindings. Defaults to `.system`.
    public var appearance: AppearanceMode {
        get { appearanceMode ?? .system }
        set { appearanceMode = newValue }
    }
}

public actor ConfigManager {
    public let configURL: URL
    private var cached: SedaConfig?

    public init(configURL: URL? = nil) {
        if let configURL {
            self.configURL = configURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.configURL = appSupport.appendingPathComponent("Seda/config.json")
        }
    }

    public func load() throws -> SedaConfig {
        if let cached { return cached }
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            let config = SedaConfig()
            cached = config
            return config
        }
        let data = try Data(contentsOf: configURL)
        let decoder = JSONDecoder()
        let config = try decoder.decode(SedaConfig.self, from: data)
        cached = config
        return config
    }

    public func save(_ config: SedaConfig) throws {
        let dir = configURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try ForwardCompatibleJSON.preservingUnknownKeys(
            encoded: try encoder.encode(config),
            existingFileAt: configURL,
            knownKeys: SedaConfig.knownKeys
        ) { existing in
            let decoder = JSONDecoder()
            decoder.userInfo[.validatingConfigSave] = true
            _ = try decoder.decode(SedaConfig.self, from: existing)
        }
        try data.write(to: configURL, options: .atomic)
        cached = config
    }
}
