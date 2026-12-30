import Foundation
import Testing

@testable import SedaCore

private final class CapturingRunner: PostExportHookRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let result: HookExecutionResult
    private(set) var commands: [String] = []
    private(set) var environments: [[String: String]] = []

    init(
        result: HookExecutionResult = HookExecutionResult(
            exitCode: 0, stdout: "http://127.0.0.1:3773/p/t\n", stderr: "")
    ) {
        self.result = result
    }

    func run(command: String, environment: [String: String], timeoutSeconds: TimeInterval) async throws
        -> HookExecutionResult
    {
        lock.withLock {
            commands.append(command)
            environments.append(environment)
        }
        return result
    }
}

private func sampleMeeting(markdownPath: String? = "/vault/OVOU Meetings/2026-12-10-1-1 Reza.md") -> MeetingRecord {
    var record = MeetingRecord(
        title: "1-1 Reza",
        startedAt: Date(timeIntervalSince1970: 1_765_386_000),  // 2025-12-10 17:00 UTC
        status: .synced,
        speakerMappings: [
            SpeakerMapping(speakerId: "ch0_local", displayName: "Ali", confidence: 1, source: .deterministic),
            SpeakerMapping(speakerId: "ch1_speaker_0", displayName: "Reza", confidence: 0.9, source: .llm),
            SpeakerMapping(speakerId: "ch1_speaker_1", displayName: "Reza", confidence: 0.9, source: .llm),
        ]
    )
    record.markdownPath = markdownPath
    record.audioPath = "/vault/OVOU Meetings/audio/1-1 Reza.m4a"
    return record
}

private let utc = TimeZone(identifier: "UTC")!

@Suite("Meeting automation: prompt, command, launcher")
struct MeetingAutomationTests {
    @Test("Placeholders are filled and the custom prompt stays first and verbatim")
    func placeholderPrompt() {
        let prompt = MeetingAutomationBuilder.prompt(
            template:
                "/finish-meeting {{transcript_path}}\nAudio: {{audio_path}} ({{attendees}}, {{date}}, {{meeting_id}})",
            meeting: sampleMeeting(),
            timeZone: utc
        )
        #expect(prompt.hasPrefix("/finish-meeting /vault/OVOU Meetings/2026-12-10-1-1 Reza.md\n"))
        #expect(prompt.contains("Audio: /vault/OVOU Meetings/audio/1-1 Reza.m4a (Ali, Reza, 2025-12-10 17:00, "))
        #expect(!prompt.contains("Meeting: "))
    }

    @Test("A prompt without placeholders gets the meeting context appended")
    func contextBlockAppended() {
        var meeting = sampleMeeting()
        meeting.audioPath = nil
        let prompt = MeetingAutomationBuilder.prompt(
            template: "  Run the finish meeting skill.  ", meeting: meeting, timeZone: utc)
        #expect(prompt.hasPrefix("Run the finish meeting skill.\n\nMeeting: 1-1 Reza\n"))
        #expect(prompt.contains("Transcript note: /vault/OVOU Meetings/2026-12-10-1-1 Reza.md"))
        #expect(prompt.contains("Audio: (not kept)"))

        let empty = MeetingAutomationBuilder.prompt(template: "", meeting: meeting, timeZone: utc)
        #expect(empty.hasPrefix("Meeting: 1-1 Reza"))
    }

    @Test("Attendees fall back to the calendar invite when no speakers are mapped")
    func attendeesFromCalendar() {
        var meeting = sampleMeeting()
        meeting.speakerMappings = []
        meeting.calendarEvent = CalendarEventContext(
            eventId: "e", accountEmail: "me@example.com", calendarId: "primary", calendarName: "Work",
            title: "1-1", startDate: meeting.startedAt, endDate: meeting.startedAt,
            attendees: [Attendee(email: "reza@example.com", displayName: "Reza", isSelf: false, responseStatus: nil)]
        )
        let prompt = MeetingAutomationBuilder.prompt(
            template: "{{attendees}} / {{calendar}}", meeting: meeting, timeZone: utc)
        #expect(prompt == "Reza / Work")
    }

    @Test("Paths with spaces and quotes are single-quoted in the command")
    func shellQuoting() {
        let command = MeetingAutomationBuilder.command(
            template: MeetingAutomationTarget.t3Code.defaultLaunchCommand,
            workingDirectory: "/Users/me/Ali's Vault",
            promptFile: "/tmp/p 1.txt"
        )
        #expect(command == "t3-dispatch --cwd '/Users/me/Ali'\\''s Vault' --prompt-file '/tmp/p 1.txt'")
        #expect(MeetingAutomationTarget.claudeCode.defaultLaunchCommand.hasPrefix("claude "))
        #expect(MeetingAutomationTarget.codex.defaultLaunchCommand.hasPrefix("codex "))
        #expect(MeetingAutomationTarget.allCases.allSatisfy { !$0.displayName.isEmpty })
    }

    @Test("Settings decode from partial JSON and old configs without the key")
    func settingsDecoding() throws {
        let partial = try JSONDecoder().decode(
            MeetingAutomationSettings.self, from: Data(#"{"enabled":true,"target":"bogus"}"#.utf8))
        #expect(partial.enabled)
        #expect(partial.target == .t3Code)
        #expect(partial.prompt == MeetingAutomationSettings.defaultPrompt)
        #expect(partial.effectiveLaunchCommand == MeetingAutomationTarget.t3Code.defaultLaunchCommand)

        var custom = MeetingAutomationSettings(target: .codex, launchCommand: "  my-codex  ")
        #expect(custom.effectiveLaunchCommand == "my-codex")
        custom.launchCommand = "   "
        #expect(custom.effectiveLaunchCommand == MeetingAutomationTarget.codex.defaultLaunchCommand)

        // A config.json written before the automation setting existed still loads.
        let encoded = try JSONEncoder().encode(SedaConfig())
        var legacyJSON = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyJSON.removeValue(forKey: "meetingAutomation")
        let legacy = try JSONDecoder().decode(SedaConfig.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        #expect(legacy.meetingAutomation == nil)
        #expect(legacy.automation.enabled == false)

        var config = SedaConfig()
        config.automation.enabled = true
        let roundTrip = try JSONDecoder().decode(SedaConfig.self, from: JSONEncoder().encode(config))
        #expect(roundTrip.automation.enabled)
    }

    @Test("T3 runs the dispatch command in the working folder and returns its output")
    func launchT3() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let runner = CapturingRunner()
        let launcher = MeetingAutomationLauncher(runner: runner, workDirectory: tmp, timeZone: utc)
        let meeting = sampleMeeting()

        let result = try await launcher.launch(
            meeting: meeting,
            settings: MeetingAutomationSettings(enabled: true, target: .t3Code, workingDirectory: "/vault")
        )
        #expect(result.target == .t3Code)
        #expect(result.output == "http://127.0.0.1:3773/p/t")

        let promptFile = tmp.appendingPathComponent("\(meeting.id.uuidString)-prompt.txt")
        #expect(
            try String(contentsOf: promptFile, encoding: .utf8)
                == "/finish-meeting /vault/OVOU Meetings/2026-12-10-1-1 Reza.md")
        #expect(runner.commands == ["cd '/vault' && t3-dispatch --cwd '/vault' --prompt-file '\(promptFile.path)'"])
        #expect(runner.environments.first?["SEDA_PROMPT_FILE"] == promptFile.path)
        #expect(runner.environments.first?["SEDA_MARKDOWN_PATH"] == meeting.markdownPath)
    }

    @Test("Claude Code and Codex open a .command script in Terminal, in the note's folder by default")
    func launchTerminal() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let runner = CapturingRunner(result: HookExecutionResult(exitCode: 0, stdout: "", stderr: ""))
        let launcher = MeetingAutomationLauncher(runner: runner, workDirectory: tmp, timeZone: utc)
        let meeting = sampleMeeting()

        let result = try await launcher.launch(
            meeting: meeting, settings: MeetingAutomationSettings(enabled: true, target: .claudeCode))
        #expect(result.output.isEmpty)

        let script = tmp.appendingPathComponent("\(meeting.id.uuidString)-claude_code.command")
        #expect(runner.commands == ["/usr/bin/open -a Terminal '\(script.path)'"])
        let body = try String(contentsOf: script, encoding: .utf8)
        let promptFile = tmp.appendingPathComponent("\(meeting.id.uuidString)-prompt.txt").path
        #expect(body == "#!/bin/zsh -l\ncd '/vault/OVOU Meetings' || exit 1\nclaude \"$(cat '\(promptFile)')\"\n")
        let perms = try FileManager.default.attributesOfItem(atPath: script.path)[.posixPermissions] as? NSNumber
        #expect(perms?.intValue == 0o700)

        _ = try await launcher.launch(
            meeting: meeting,
            settings: MeetingAutomationSettings(enabled: true, target: .codex, workingDirectory: "~/Vault"))
        let codexBody = try String(
            contentsOf: tmp.appendingPathComponent("\(meeting.id.uuidString)-codex.command"), encoding: .utf8
        )
        #expect(codexBody.contains("cd '\(NSHomeDirectory())/Vault' || exit 1\ncodex "))
    }

    @Test("A failing command or a meeting without a note throws a readable error")
    func launchFailures() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let failing = CapturingRunner(
            result: HookExecutionResult(exitCode: 127, stdout: "", stderr: "zsh: command not found: t3-dispatch\n"))
        let launcher = MeetingAutomationLauncher(runner: failing, workDirectory: tmp)

        await #expect(
            throws: MeetingAutomationError.commandFailed(
                exitCode: 127, message: "zsh: command not found: t3-dispatch\n")
        ) {
            try await launcher.launch(meeting: sampleMeeting(), settings: MeetingAutomationSettings(enabled: true))
        }
        #expect(
            MeetingAutomationError.commandFailed(exitCode: 127, message: "nope\n").errorDescription
                == "Launch command exited with 127: nope")
        #expect(
            MeetingAutomationError.commandFailed(exitCode: 1, message: "").errorDescription
                == "Launch command exited with 1.")

        let stdoutOnly = MeetingAutomationLauncher(
            runner: CapturingRunner(result: HookExecutionResult(exitCode: 2, stdout: "bad cwd", stderr: "")),
            workDirectory: tmp
        )
        await #expect(throws: MeetingAutomationError.commandFailed(exitCode: 2, message: "bad cwd")) {
            try await stdoutOnly.launch(meeting: sampleMeeting(), settings: MeetingAutomationSettings(enabled: true))
        }

        await #expect(throws: MeetingAutomationError.noExportedNote) {
            try await launcher.launch(
                meeting: sampleMeeting(markdownPath: nil), settings: MeetingAutomationSettings(enabled: true))
        }
        #expect(MeetingAutomationError.noExportedNote.errorDescription?.isEmpty == false)
        #expect(failing.commands.count == 1)
    }
}

extension MeetingAutomationTests {
    @Test("Template values stay literal even when they contain another placeholder")
    func literalTemplateValues() {
        var meeting = sampleMeeting(markdownPath: "/notes/{{title}}.md")
        meeting.title = "Discuss {{transcript_path}}"
        let prompt = MeetingAutomationBuilder.prompt(
            template: "{{title}} | {{transcript_path}} | {{title}} | {{unknown}}", meeting: meeting, timeZone: utc)
        #expect(
            prompt == "Discuss {{transcript_path}} | /notes/{{title}}.md | Discuss {{transcript_path}} | {{unknown}}")
        let command = MeetingAutomationBuilder.command(
            template: "tool {{cwd}} {{prompt_file}}", workingDirectory: "/vault/{{prompt_file}}",
            promptFile: "/tmp/my prompt")
        #expect(command == "tool '/vault/{{prompt_file}}' '/tmp/my prompt'")
        meeting.title = "{{date}} notes"
        #expect(
            VaultRouter().renderFilename(template: "{{date}} {{title}}", meeting: meeting, timeZone: utc)
                == "2025-12-10 {{date}} notes.md")
    }
}

extension MeetingAutomationTests {
    @Test("Missing settings keep automation disabled and an omitted recording leaves no audio path")
    func missingAutomationValues() async throws {
        let settings = try JSONDecoder().decode(MeetingAutomationSettings.self, from: Data("{}".utf8))
        #expect(!settings.enabled)
        var meeting = sampleMeeting(markdownPath: nil)
        meeting.audioPath = nil
        let block = MeetingAutomationBuilder.prompt(template: "{{custom}}", meeting: meeting, timeZone: utc)
        #expect(
            block == """
                {{custom}}

                Meeting: 1-1 Reza
                Date: 2025-12-10 17:00
                Transcript note:\u{20}
                Audio: (not kept)
                Attendees: Ali, Reza
                """)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let runner = CapturingRunner()
        let launcher = MeetingAutomationLauncher(runner: runner, workDirectory: tmp, timeZone: utc)
        meeting.markdownPath = "/vault/{{prompt_file}}/meeting.md"
        _ = try await launcher.launch(meeting: meeting, settings: MeetingAutomationSettings(enabled: true))
        #expect(runner.environments.first?["SEDA_AUDIO_PATH"] == "")
        #expect(runner.commands.first?.contains("--cwd '/vault/{{prompt_file}}'") == true)
        let prompt = tmp.appendingPathComponent("\(meeting.id.uuidString)-prompt.txt")
        #expect(try String(contentsOf: prompt, encoding: .utf8) == "/finish-meeting /vault/{{prompt_file}}/meeting.md")
    }
}

extension MeetingAutomationTests {
    @Test("Blank rule values fall back to the default template and temporary directory")
    func blankRuleDefaults() {
        let config = SedaConfig(
            defaultOutputFolder: " ", defaultFilenameTemplate: "{{title}}",
            routingRules: [RoutingRule(name: "Fallback", outputFolder: " ", filenameTemplate: " ")])
        let target = VaultRouter().resolve(meeting: sampleMeeting(), config: config, timeZone: utc)
        #expect(target.matchedRuleName == "Fallback")
        #expect(target.markdownURL == FileManager.default.temporaryDirectory.appendingPathComponent("1-1 Reza.md"))
    }
}

extension MeetingAutomationTests {
    @Test("A half-space or combining accent after a placeholder remains literal", arguments: ["\u{200C}", "\u{0301}"])
    func adjacentUnicode(suffix: String) {
        let meeting = sampleMeeting()
        let template = "{{title}}" + suffix + "notes"
        let expected = meeting.title + suffix + "notes"
        let prompt = MeetingAutomationBuilder.prompt(template: template, meeting: meeting, timeZone: utc)
        #expect(prompt.unicodeScalars.elementsEqual(expected.unicodeScalars))
        let filename = VaultRouter().renderFilename(template: template, meeting: meeting, timeZone: utc)
        #expect(filename.unicodeScalars.elementsEqual((expected + ".md").unicodeScalars))
    }
}
