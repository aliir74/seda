import Foundation

public struct MarkdownExporter: Sendable {
    public static let summaryStart = "<!-- seda:summary:start -->"
    public static let summaryEnd = "<!-- seda:summary:end -->"
    public static let transcriptStart = "<!-- seda:transcript:start -->"
    public static let transcriptEnd = "<!-- seda:transcript:end -->"

    public init() {}

    public func renderFullDocument(
        meeting: MeetingRecord,
        audioWikilink: String?,
        timeZone: TimeZone = .current
    ) -> String {
        var sections: [String] = []
        sections.append(renderFrontmatter(meeting: meeting, audioWikilink: audioWikilink, timeZone: timeZone))
        sections.append("# \(meeting.title)")

        if let summary = meeting.summaryMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            sections.append(renderSummaryBlock(summary))
        }

        sections.append(renderTranscriptBlock(meeting: meeting))
        return sections.joined(separator: "\n\n") + "\n"
    }

    public func export(
        meeting: MeetingRecord,
        to markdownURL: URL,
        audioWikilink: String?,
        timeZone: TimeZone = .current
    ) throws {
        let dir = markdownURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        if FileManager.default.fileExists(atPath: markdownURL.path) {
            let existing = try String(contentsOf: markdownURL, encoding: .utf8)
            let updated = surgicalUpdate(
                existingMarkdown: existing,
                meeting: meeting,
                audioWikilink: audioWikilink,
                timeZone: timeZone
            )
            try updated.write(to: markdownURL, atomically: true, encoding: .utf8)
        } else {
            let content = renderFullDocument(meeting: meeting, audioWikilink: audioWikilink, timeZone: timeZone)
            try content.write(to: markdownURL, atomically: true, encoding: .utf8)
        }
    }

    /// Surgically updates YAML frontmatter keys owned by Seda and the fenced transcript/summary blocks
    /// while preserving all manual user notes outside those blocks.
    public func surgicalUpdate(
        existingMarkdown: String,
        meeting: MeetingRecord,
        audioWikilink: String?,
        timeZone: TimeZone = .current
    ) -> String {
        var text = existingMarkdown
        // Strip UTF-8 BOM if present and normalize CRLF to LF
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        text = text.replacingOccurrences(of: "\r\n", with: "\n")

        // 1. Update or prepend YAML frontmatter (strictly anchored at line 0)
        text = updateFrontmatter(in: text, meeting: meeting, audioWikilink: audioWikilink, timeZone: timeZone)

        // 2. Update summary block if meeting has a summary
        if let summary = meeting.summaryMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            let block = renderSummaryBlock(summary)
            text = spliceBlock(
                in: text, startMarker: Self.summaryStart, endMarker: Self.summaryEnd, replacement: block,
                insertBeforeMarker: Self.transcriptStart)
        }

        // 3. Update transcript block (preserving all surrounding notes)
        let transcriptBlock = renderTranscriptBlock(meeting: meeting)
        text = spliceBlock(
            in: text, startMarker: Self.transcriptStart, endMarker: Self.transcriptEnd, replacement: transcriptBlock,
            insertBeforeMarker: nil)

        if !text.hasSuffix("\n") {
            text.append("\n")
        }
        return text
    }

    public func renderFrontmatter(
        meeting: MeetingRecord,
        audioWikilink: String?,
        timeZone: TimeZone = .current
    ) -> String {
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.timeZone = timeZone
        dateFormatter.formatOptions = [.withInternetDateTime]

        var lines: [String] = ["---"]
        lines.append("title: \(yamlQuote(meeting.title))")
        lines.append("date: \(yamlQuote(dateFormatter.string(from: meeting.startedAt)))")
        if let calName = meeting.calendarEvent?.calendarName {
            lines.append("calendar: \(yamlQuote(calName))")
        }
        lines.append("duration: \(yamlQuote(formatDuration(meeting.durationSeconds)))")
        if let attendees = meeting.calendarEvent?.attendees, !attendees.isEmpty {
            lines.append("attendees:")
            for attendee in attendees {
                lines.append("  - \(yamlQuote(attendee.bestName))")
            }
        }
        let speakers = meeting.resolvedSpeakerNames
        if !speakers.isEmpty {
            lines.append("speakers:")
            for speaker in speakers {
                lines.append("  - \(yamlQuote(speaker))")
            }
        }
        if let audioWikilink {
            lines.append("audio: \(yamlQuote("[[\(audioWikilink)]]"))")
        }
        if let engine = meeting.transcript?.engineName {
            lines.append("stt_engine: \(yamlQuote(engine))")
        }
        lines.append("seda_id: \(yamlQuote(meeting.id.uuidString))")
        lines.append("updated_at: \(yamlQuote(dateFormatter.string(from: meeting.updatedAt)))")
        lines.append("---")
        return lines.joined(separator: "\n")
    }

    public func renderSummaryBlock(_ summary: String) -> String {
        """
        \(Self.summaryStart)
        ## Summary

        \(summary)
        \(Self.summaryEnd)
        """
    }

    public func renderTranscriptBlock(meeting: MeetingRecord) -> String {
        var lines: [String] = [Self.transcriptStart, "## Transcript", ""]
        let utterances = meeting.transcript?.utterances ?? []
        if utterances.isEmpty {
            lines.append("_No transcript utterances._")
        } else {
            for utterance in utterances {
                let speaker = meeting.resolvedSpeakerName(for: utterance.speakerId)
                let ts = formatTimestamp(utterance.startTime)
                // Two-line format: speaker + timestamp header on line 1, utterance text on line 2
                // so Obsidian's Unicode Bidi Algorithm renders Persian paragraphs RTL naturally.
                lines.append("**[\(ts)] \(speaker)**")
                lines.append(utterance.text)
                lines.append("")
            }
        }
        lines.append(Self.transcriptEnd)
        return lines.joined(separator: "\n")
    }

    private func updateFrontmatter(
        in text: String,
        meeting: MeetingRecord,
        audioWikilink: String?,
        timeZone: TimeZone
    ) -> String {
        let lines = text.components(separatedBy: "\n")
        guard lines.first == "---" else {
            let fm = renderFrontmatter(meeting: meeting, audioWikilink: audioWikilink, timeZone: timeZone)
            return fm + "\n\n" + text
        }

        // Find closing "---" line after index 0
        guard let closingIndex = lines.dropFirst().firstIndex(of: "---") else {
            let fm = renderFrontmatter(meeting: meeting, audioWikilink: audioWikilink, timeZone: timeZone)
            return fm + "\n\n" + text
        }

        let existingFmLines = Array(lines[1..<closingIndex])
        let bodyLines = Array(lines[(closingIndex + 1)...])

        let ownedKeys: Set<String> = ["speakers", "stt_engine", "updated_at", "audio"]
        var preservedLines: [String] = []
        var skippingOwnedBlock = false

        for line in existingFmLines {
            let isIndented = line.hasPrefix(" ") || line.hasPrefix("\t")
            if isIndented {
                if !skippingOwnedBlock {
                    preservedLines.append(line)
                }
                continue
            }
            if let colonIdx = line.firstIndex(of: ":") {
                let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                if ownedKeys.contains(key) {
                    skippingOwnedBlock = true
                    continue
                }
            }
            skippingOwnedBlock = false
            preservedLines.append(line)
        }

        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.timeZone = timeZone
        dateFormatter.formatOptions = [.withInternetDateTime]

        let speakers = meeting.resolvedSpeakerNames
        if !speakers.isEmpty {
            preservedLines.append("speakers:")
            for speaker in speakers {
                preservedLines.append("  - \(yamlQuote(speaker))")
            }
        }
        if let audioWikilink {
            preservedLines.append("audio: \(yamlQuote("[[\(audioWikilink)]]"))")
        }
        if let engine = meeting.transcript?.engineName {
            preservedLines.append("stt_engine: \(yamlQuote(engine))")
        }
        preservedLines.append("updated_at: \(yamlQuote(dateFormatter.string(from: meeting.updatedAt)))")

        let rebuiltFm = (["---"] + preservedLines + ["---"]).joined(separator: "\n")
        let body = bodyLines.joined(separator: "\n")
        return rebuiltFm + "\n" + body
    }

    private func spliceBlock(
        in text: String,
        startMarker: String,
        endMarker: String,
        replacement: String,
        insertBeforeMarker: String?
    ) -> String {
        if let startRange = text.range(of: startMarker),
            let endRange = text.range(of: endMarker, range: startRange.upperBound..<text.endIndex)
        {
            var copy = text
            copy.replaceSubrange(startRange.lowerBound..<endRange.upperBound, with: replacement)
            return copy
        }

        // Markers missing or malformed: never truncate existing user content; safely insert or append.
        if let anchor = insertBeforeMarker, let anchorRange = text.range(of: anchor) {
            var copy = text
            copy.insert(contentsOf: replacement + "\n\n", at: anchorRange.lowerBound)
            return copy
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed + "\n\n" + replacement
    }

    private func yamlQuote(_ value: String) -> String {
        let escaped =
            value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
        return "\"\(escaped)\""
    }

    public func formatTimestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(0, Int((seconds / 60.0).rounded()))
        if totalMinutes >= 60 {
            return "\(totalMinutes / 60)h \(totalMinutes % 60)m"
        }
        return "\(totalMinutes)m"
    }
}
