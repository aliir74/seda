import Foundation

/// Where Seda hands a finished meeting off to an AI agent.
public enum MeetingAutomationTarget: String, Codable, Sendable, Equatable, CaseIterable {
    case t3Code = "t3_code"
    case claudeCode = "claude_code"
    case codex

    public var displayName: String {
        switch self {
        case .t3Code: return "T3 Code thread"
        case .claudeCode: return "Claude Code (Terminal)"
        case .codex: return "Codex (Terminal)"
        }
    }

    /// The launch command used when the settings leave it blank. `{{cwd}}` and `{{prompt_file}}`
    /// are replaced with shell-quoted paths, so the prompt never passes through shell parsing.
    public var defaultLaunchCommand: String {
        switch self {
        case .t3Code: return "t3-dispatch --cwd {{cwd}} --prompt-file {{prompt_file}}"
        case .claudeCode: return "claude \"$(cat {{prompt_file}})\""
        case .codex: return "codex \"$(cat {{prompt_file}})\""
        }
    }

    /// T3 starts its thread in the background and returns; the CLIs are interactive sessions,
    /// so they open in a Terminal window where you can answer their questions.
    public var opensTerminal: Bool { self != .t3Code }
}

public struct MeetingAutomationSettings: Codable, Sendable, Equatable {
    public static let defaultPrompt = "/finish-meeting {{transcript_path}}"

    public var enabled: Bool
    public var target: MeetingAutomationTarget
    public var prompt: String
    /// Folder the agent starts in. Empty means the folder of the exported note.
    public var workingDirectory: String
    /// Replaces `target.defaultLaunchCommand` when set.
    public var launchCommand: String?

    public init(
        enabled: Bool = false,
        target: MeetingAutomationTarget = .t3Code,
        prompt: String = MeetingAutomationSettings.defaultPrompt,
        workingDirectory: String = "",
        launchCommand: String? = nil
    ) {
        self.enabled = enabled
        self.target = target
        self.prompt = prompt
        self.workingDirectory = workingDirectory
        self.launchCommand = launchCommand
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, target, prompt, workingDirectory, launchCommand
    }

    // Every key is optional so an older or hand-edited config.json never fails to load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        if decoder.userInfo[.validatingConfigSave] != nil {
            target = try c.decodeIfPresent(MeetingAutomationTarget.self, forKey: .target) ?? .t3Code
        } else {
            let rawTarget = try c.decodeIfPresent(String.self, forKey: .target)
            target = rawTarget.flatMap(MeetingAutomationTarget.init(rawValue:)) ?? .t3Code
        }
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? Self.defaultPrompt
        workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory) ?? ""
        launchCommand = try c.decodeIfPresent(String.self, forKey: .launchCommand)
    }

    public var effectiveLaunchCommand: String {
        let trimmed = launchCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? target.defaultLaunchCommand : trimmed
    }
}

public enum MeetingAutomationError: LocalizedError, Equatable {
    case noExportedNote
    case commandFailed(exitCode: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .noExportedNote:
            return "The meeting has no exported note to send."
        case .commandFailed(let code, let message):
            let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Launch command exited with \(code)" + (detail.isEmpty ? "." : ": \(detail)")
        }
    }
}

public struct MeetingAutomationResult: Sendable, Equatable {
    public let target: MeetingAutomationTarget
    /// What the launch command printed (for T3, the new thread's URL).
    public let output: String

    public init(target: MeetingAutomationTarget, output: String) {
        self.target = target
        self.output = output
    }
}

public protocol MeetingAutomationLaunching: Sendable {
    func launch(meeting: MeetingRecord, settings: MeetingAutomationSettings) async throws -> MeetingAutomationResult
}

extension String {
    /// Scan the original template once. Values can themselves contain literal braces.
    func fillingPlaceholders(_ values: [String: String]) -> String {
        // A following half-space can share a grapheme with the closing brace.
        replacing(/\{\{[a-z_]+\}\}/.matchingSemantics(.unicodeScalar)) { match in
            let key = String(match.output)
            return values[key] ?? key
        }
    }
}

/// Builds the agent prompt and the shell command; pure, so the rules are unit tested.
public enum MeetingAutomationBuilder {
    /// The custom prompt stays first and verbatim (a slash command only works at the start).
    /// Placeholders are filled in; a prompt with none gets a meeting context block appended.
    public static func prompt(
        template: String,
        meeting: MeetingRecord,
        timeZone: TimeZone = .current
    ) -> String {
        let values = values(for: meeting, timeZone: timeZone)
        let text = template.trimmingCharacters(in: .whitespacesAndNewlines)
        if values.keys.contains(where: { text.unicodeScalars.contains($0.unicodeScalars) }) {
            return text.fillingPlaceholders(values)
        }
        let block = """
            Meeting: {{title}}
            Date: {{date}}
            Transcript note: {{transcript_path}}
            Audio: {{audio_path}}
            Attendees: {{attendees}}
            """.fillingPlaceholders(values)
        return text.isEmpty ? block : text + "\n\n" + block
    }

    static func values(for meeting: MeetingRecord, timeZone: TimeZone) -> [String: String] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"

        var names: [String] = []
        for mapping in meeting.speakerMappings where !names.contains(mapping.displayName) {
            names.append(mapping.displayName)
        }
        if names.isEmpty, let attendees = meeting.calendarEvent?.attendees {
            names = attendees.map(\.bestName)
        }

        return [
            "{{transcript_path}}": meeting.markdownPath ?? "",
            "{{audio_path}}": meeting.audioPath ?? "(not kept)",
            "{{title}}": meeting.title,
            "{{date}}": formatter.string(from: meeting.startedAt),
            "{{attendees}}": names.joined(separator: ", "),
            "{{calendar}}": meeting.calendarEvent?.calendarName ?? "",
            "{{meeting_id}}": meeting.id.uuidString,
        ]
    }

    /// Fills `{{cwd}}` and `{{prompt_file}}` with single-quoted paths.
    public static func command(template: String, workingDirectory: String, promptFile: String) -> String {
        template.fillingPlaceholders([
            "{{cwd}}": shellQuote(workingDirectory),
            "{{prompt_file}}": shellQuote(promptFile),
        ])
    }

    /// The `.command` script Terminal runs for the interactive CLIs.
    public static func terminalScript(command: String, workingDirectory: String) -> String {
        """
        #!/bin/zsh -l
        cd \(shellQuote(workingDirectory)) || exit 1
        \(command)

        """
    }

    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func expandedPath(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }
}

/// Writes the prompt to a file and runs the launch command: in the background for T3,
/// or as a `.command` script opened in Terminal for Claude Code and Codex.
public struct MeetingAutomationLauncher: MeetingAutomationLaunching {
    private let runner: PostExportHookRunning
    private let workDirectory: URL
    private let timeZone: TimeZone

    public init(
        runner: PostExportHookRunning = PostExportHookRunner(),
        workDirectory: URL? = nil,
        timeZone: TimeZone = .current
    ) {
        self.runner = runner
        if let workDirectory {
            self.workDirectory = workDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.workDirectory = appSupport.appendingPathComponent("Seda/automation", isDirectory: true)
        }
        self.timeZone = timeZone
    }

    public func launch(meeting: MeetingRecord, settings: MeetingAutomationSettings) async throws
        -> MeetingAutomationResult
    {
        guard let markdownPath = meeting.markdownPath, !markdownPath.isEmpty else {
            throw MeetingAutomationError.noExportedNote
        }
        let configured = settings.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let cwd =
            configured.isEmpty
            ? URL(fileURLWithPath: markdownPath).deletingLastPathComponent().path
            : MeetingAutomationBuilder.expandedPath(configured)

        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        let promptURL = workDirectory.appendingPathComponent("\(meeting.id.uuidString)-prompt.txt")
        let prompt = MeetingAutomationBuilder.prompt(template: settings.prompt, meeting: meeting, timeZone: timeZone)
        try Data(prompt.utf8).write(to: promptURL, options: .atomic)

        let command = MeetingAutomationBuilder.command(
            template: settings.effectiveLaunchCommand,
            workingDirectory: cwd,
            promptFile: promptURL.path
        )
        let env = [
            "SEDA_PROMPT_FILE": promptURL.path,
            "SEDA_MARKDOWN_PATH": markdownPath,
            "SEDA_AUDIO_PATH": meeting.audioPath ?? "",
            "SEDA_MEETING_ID": meeting.id.uuidString,
            "SEDA_TITLE": meeting.title,
        ]

        let shellCommand: String
        if settings.target.opensTerminal {
            let scriptURL = workDirectory.appendingPathComponent(
                "\(meeting.id.uuidString)-\(settings.target.rawValue).command")
            let script = MeetingAutomationBuilder.terminalScript(command: command, workingDirectory: cwd)
            try Data(script.utf8).write(to: scriptURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
            shellCommand = "/usr/bin/open -a Terminal " + MeetingAutomationBuilder.shellQuote(scriptURL.path)
        } else {
            shellCommand = "cd \(MeetingAutomationBuilder.shellQuote(cwd)) && \(command)"
        }

        let result = try await runner.run(command: shellCommand, environment: env, timeoutSeconds: 90)
        guard result.exitCode == 0 else {
            let message = result.stderr.isEmpty ? result.stdout : result.stderr
            throw MeetingAutomationError.commandFailed(exitCode: result.exitCode, message: String(message.suffix(400)))
        }
        return MeetingAutomationResult(
            target: settings.target,
            output: result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
