import Foundation

public struct ResolvedExportTarget: Sendable, Equatable {
    public let markdownURL: URL
    public let audioTargetURL: URL?
    public let audioWikilink: String?
    public let generateSummary: Bool
    public let matchedRuleName: String?

    public init(
        markdownURL: URL,
        audioTargetURL: URL?,
        audioWikilink: String?,
        generateSummary: Bool,
        matchedRuleName: String?
    ) {
        self.markdownURL = markdownURL
        self.audioTargetURL = audioTargetURL
        self.audioWikilink = audioWikilink
        self.generateSummary = generateSummary
        self.matchedRuleName = matchedRuleName
    }
}

public struct VaultRouter: Sendable {
    public let appSupportRecordingsDir: URL

    public init(appSupportRecordingsDir: URL? = nil) {
        if let appSupportRecordingsDir {
            self.appSupportRecordingsDir = appSupportRecordingsDir
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.appSupportRecordingsDir = appSupport.appendingPathComponent("Seda/recordings", isDirectory: true)
        }
    }

    public func resolve(meeting: MeetingRecord, config: SedaConfig, timeZone: TimeZone = .current) -> ResolvedExportTarget {
        let matchedRule = matchRule(meeting: meeting, rules: config.routingRules)
        let folderPath = matchedRule?.outputFolder.nilIfBlank ?? config.defaultOutputFolder.nilIfBlank ?? NSTemporaryDirectory()
        let folderURL = URL(fileURLWithPath: (folderPath as NSString).expandingTildeInPath, isDirectory: true)
        let template = matchedRule?.filenameTemplate.nilIfBlank ?? config.defaultFilenameTemplate
        let filename = renderFilename(template: template, meeting: meeting, timeZone: timeZone)
        let markdownURL = folderURL.appendingPathComponent(filename)
        let stem = markdownURL.deletingPathExtension().lastPathComponent
        let audioFilename = "\(stem).m4a"

        let audioTargetURL: URL?
        let audioWikilink: String?
        switch config.audioRetentionMode {
        case .nextToTranscript:
            if let sub = matchedRule?.audioSubfolder?.nilIfBlank {
                let subDir = folderURL.appendingPathComponent(sub, isDirectory: true)
                audioTargetURL = subDir.appendingPathComponent(audioFilename)
                audioWikilink = "\(sub)/\(audioFilename)"
            } else {
                audioTargetURL = folderURL.appendingPathComponent(audioFilename)
                audioWikilink = audioFilename
            }
        case .appSupport:
            audioTargetURL = appSupportRecordingsDir.appendingPathComponent(audioFilename)
            audioWikilink = nil
        case .deleteAfterTranscription:
            audioTargetURL = nil
            audioWikilink = nil
        }

        let generateSummary = matchedRule?.generateSummary ?? config.llm.enableSummaryByDefault
        return ResolvedExportTarget(
            markdownURL: markdownURL,
            audioTargetURL: audioTargetURL,
            audioWikilink: audioWikilink,
            generateSummary: generateSummary,
            matchedRuleName: matchedRule?.name
        )
    }

    private func matchRule(meeting: MeetingRecord, rules: [RoutingRule]) -> RoutingRule? {
        // Precedence: rules with titleRegex first, then account/calendar rules, preserving user order within each tier
        let regexRules = rules.filter { $0.titleRegex?.nilIfBlank != nil }
        let calendarRules = rules.filter { $0.titleRegex?.nilIfBlank == nil }

        for rule in regexRules {
            if ruleMatches(rule, meeting: meeting) { return rule }
        }
        for rule in calendarRules {
            if ruleMatches(rule, meeting: meeting) { return rule }
        }
        return nil
    }

    private func ruleMatches(_ rule: RoutingRule, meeting: MeetingRecord) -> Bool {
        if let account = rule.accountEmail?.nilIfBlank {
            guard let eventAccount = meeting.calendarEvent?.accountEmail,
                  eventAccount.caseInsensitiveCompare(account) == .orderedSame else {
                return false
            }
        }
        if let calId = rule.calendarId?.nilIfBlank {
            guard let eventCal = meeting.calendarEvent?.calendarId,
                  eventCal.caseInsensitiveCompare(calId) == .orderedSame else {
                return false
            }
        }
        if let pattern = rule.titleRegex?.nilIfBlank {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return false
            }
            let range = NSRange(meeting.title.startIndex..<meeting.title.endIndex, in: meeting.title)
            guard regex.firstMatch(in: meeting.title, range: range) != nil else {
                return false
            }
        }
        return true
    }

    public func renderFilename(template: String, meeting: MeetingRecord, timeZone: TimeZone = .current) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = timeZone
        df.dateFormat = "yyyy-MM-dd"
        let dateStr = df.string(from: meeting.startedAt)

        let slug = Self.slugify(meeting.title)
        let safeTitle = Self.sanitizeFilename(meeting.title)

        var rendered = template
            .replacingOccurrences(of: "{{date}}", with: dateStr)
            .replacingOccurrences(of: "{{slug}}", with: slug)
            .replacingOccurrences(of: "{{title}}", with: safeTitle)
        if !rendered.lowercased().hasSuffix(".md") {
            rendered += ".md"
        }
        return rendered
    }

    public static func slugify(_ raw: String) -> String {
        let lowered = raw.lowercased()
        let allowed = CharacterSet.alphanumerics
        var out = ""
        var prevDash = false
        for scalar in lowered.unicodeScalars {
            if allowed.contains(scalar) {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash {
                out.append("-")
                prevDash = true
            }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "meeting" : trimmed
    }

    public static func sanitizeFilename(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let cleaned = raw.components(separatedBy: forbidden).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Meeting" : cleaned
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
