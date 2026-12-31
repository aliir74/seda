import Foundation
import Testing

@testable import SedaCore

@Suite("VaultRouter and surgical MarkdownExporter")
struct MarkdownExporterTests {
    @Test("Calendar routing respects regex > calendar > default precedence and co-locates audio by default")
    func routingPrecedence() {
        let config = SedaConfig(
            defaultOutputFolder: "/tmp/vault/Meetings",
            routingRules: [
                RoutingRule(
                    name: "OVOU",
                    accountEmail: "ali@ovou.com",
                    outputFolder: "/tmp/vault/Projects/OVOU/OVOU Meetings",
                    generateSummary: true
                ),
                RoutingRule(
                    name: "1-1 Reza Override",
                    titleRegex: "1-1.*Reza",
                    outputFolder: "/tmp/vault/Projects/OVOU/Reza",
                    filenameTemplate: "{{date}}-{{slug}}.md",
                    audioSubfolder: nil,
                    generateSummary: false
                ),
            ],
            audioRetentionMode: .nextToTranscript
        )

        let router = VaultRouter()
        let start = Date(timeIntervalSince1970: 1_765_200_000)
        let event = CalendarEventContext(
            eventId: "e1",
            accountEmail: "ali@ovou.com",
            calendarId: "primary",
            calendarName: "OVOU",
            title: "1-1 with Reza",
            startDate: start,
            endDate: start.addingTimeInterval(1800)
        )
        let meeting = MeetingRecord(title: "1-1 with Reza", startedAt: start, calendarEvent: event)
        let target = router.resolve(meeting: meeting, config: config, timeZone: TimeZone(secondsFromGMT: 0)!)

        #expect(target.matchedRuleName == "1-1 Reza Override")
        #expect(target.markdownURL.path == "/tmp/vault/Projects/OVOU/Reza/2025-12-08-1-1-with-reza.md")
        #expect(target.audioTargetURL?.path == "/tmp/vault/Projects/OVOU/Reza/2025-12-08-1-1-with-reza.m4a")
        #expect(target.audioWikilink == "2025-12-08-1-1-with-reza.m4a")
        #expect(target.generateSummary == false)
    }

    @Test("Initial export quotes YAML wikilinks and puts Persian utterance on its own paragraph line")
    func initialExportFormatting() {
        let exporter = MarkdownExporter()
        let start = Date(timeIntervalSince1970: 1_765_200_000)
        let meeting = MeetingRecord(
            title: "Engineering Sprint Review",
            startedAt: start,
            durationSeconds: 3480,
            transcript: TranscriptResult(
                engineName: "elevenlabs-scribe-v2",
                languageCode: "fas",
                utterances: [
                    Utterance(
                        speakerId: "ch0_local", startTime: 724, endTime: 735,
                        text: "برای k8s-deployment باید اول تگ deploy رو بزنیم.", channel: 0),
                    Utterance(
                        speakerId: "ch1_speaker_0", startTime: 738, endTime: 745,
                        text: "آره موافقم، staging رو هم چک کنیم.", channel: 1),
                ],
                durationSeconds: 3480
            ),
            speakerMappings: [
                SpeakerMapping(speakerId: "ch0_local", displayName: "Ali", confidence: 1.0, source: .deterministic),
                SpeakerMapping(speakerId: "ch1_speaker_0", displayName: "Speaker 1", confidence: 0.5, source: .llm),
            ],
            updatedAt: start
        )

        let md = exporter.renderFullDocument(
            meeting: meeting, audioWikilink: "2025-12-08-sprint.m4a", timeZone: TimeZone(secondsFromGMT: 0)!)

        #expect(md.contains("audio: \"[[2025-12-08-sprint.m4a]]\""))
        #expect(md.contains("**[12:04] Ali**\nبرای k8s-deployment باید اول تگ deploy رو بزنیم."))
        #expect(md.contains("**[12:18] Speaker 1**\nآره موافقم، staging رو هم چک کنیم."))
    }

    @Test(
        "Surgical update renames speaker in frontmatter and transcript while preserving manual user notes and body horizontal rules"
    )
    func surgicalUpdatePreservesManualNotes() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let mdURL = tmpDir.appendingPathComponent("sprint.md")

        let exporter = MarkdownExporter()
        let start = Date(timeIntervalSince1970: 1_765_200_000)
        var meeting = MeetingRecord(
            title: "Sprint Review",
            startedAt: start,
            durationSeconds: 1800,
            transcript: TranscriptResult(
                engineName: "elevenlabs-scribe-v2",
                utterances: [
                    Utterance(speakerId: "ch1_speaker_0", startTime: 12, endTime: 18, text: "سلام بچه‌ها", channel: 1)
                ],
                durationSeconds: 1800
            ),
            speakerMappings: [
                SpeakerMapping(speakerId: "ch1_speaker_0", displayName: "Speaker 1", confidence: 0.7, source: .llm)
            ],
            updatedAt: start
        )

        try exporter.export(meeting: meeting, to: mdURL, audioWikilink: "sprint.m4a")

        // User edits the Obsidian note manually above and below the transcript block, including a `---` divider
        var userEdited = try String(contentsOf: mdURL, encoding: .utf8)
        userEdited = userEdited.replacingOccurrences(
            of: MarkdownExporter.transcriptStart,
            with: "## My Manual Prep Notes\n- Ask about staging migration\n\n---\n\n\(MarkdownExporter.transcriptStart)"
        )
        userEdited += "\n## My Follow-up Thoughts\n- Remember to message Zahra\n"
        try userEdited.write(to: mdURL, atomically: true, encoding: .utf8)

        // Now user renames Speaker 1 -> Payam in Review UI
        meeting.speakerMappings[0].displayName = "Payam"
        meeting.speakerMappings[0].source = .manual
        meeting.speakerMappings[0].confidence = 1.0
        try exporter.export(meeting: meeting, to: mdURL, audioWikilink: "sprint.m4a")

        let finalContent = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(finalContent.contains("## My Manual Prep Notes"))
        #expect(finalContent.contains("- Ask about staging migration"))
        #expect(finalContent.contains("## My Follow-up Thoughts"))
        #expect(finalContent.contains("- Remember to message Zahra"))
        #expect(finalContent.contains("**[00:12] Payam**\nسلام بچه‌ها"))
        #expect(!finalContent.contains("**[00:12] Speaker 1**"))
        #expect(finalContent.contains("  - \"Payam\""))
        #expect(!finalContent.contains("  - \"Speaker 1\""))
    }
}
