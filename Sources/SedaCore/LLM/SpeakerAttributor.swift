import Foundation

public struct SpeakerAttribution: Sendable, Equatable {
    public let mappings: [SpeakerMapping]
    /// Set when the LLM step was attempted but produced nothing usable (bad model name, HTTP error, bad JSON).
    public let warning: String?
}

public struct SpeakerAttributor: Sendable {
    /// Transcript characters sent to the LLM. About 15k tokens, enough for an hour-long meeting.
    static let transcriptCharacterBudget = 60_000
    /// Excerpts guaranteed per speaker when the full transcript does not fit the budget.
    static let excerptsPerSpeaker = 8
    /// Longest single utterance kept in the per-speaker excerpts.
    static let excerptCharacterLimit = 300
    /// Confidence ceiling for a guessed name that is not on the invite list.
    static let offListConfidenceCap = 0.5

    public init() {}

    public func attribute(
        transcript: TranscriptResult,
        calendarEvent: CalendarEventContext?,
        userDisplayName: String,
        llm: LLMProvider?
    ) async -> [SpeakerMapping] {
        await attributeWithDiagnostics(
            transcript: transcript,
            calendarEvent: calendarEvent,
            userDisplayName: userDisplayName,
            llm: llm
        ).mappings
    }

    public func attributeWithDiagnostics(
        transcript: TranscriptResult,
        calendarEvent: CalendarEventContext?,
        userDisplayName: String,
        llm: LLMProvider?
    ) async -> SpeakerAttribution {
        let speakerIds = transcript.uniqueSpeakerIds
        var mappings: [SpeakerMapping] = []

        let hasLocal = speakerIds.contains("ch0_local")
        if hasLocal {
            mappings.append(
                SpeakerMapping(
                    speakerId: "ch0_local",
                    displayName: userDisplayName,
                    confidence: 1.0,
                    source: .deterministic
                )
            )
        }

        let remoteIds = speakerIds.filter { $0 != "ch0_local" }
        guard !remoteIds.isEmpty else { return SpeakerAttribution(mappings: mappings, warning: nil) }

        let remoteAttendees = calendarEvent?.remoteAttendees ?? []

        // Deterministic 1-1 fast path: exactly 1 remote attendee and 1 remote speaker -> 0 LLM calls.
        if remoteIds.count == 1, remoteAttendees.count == 1 {
            mappings.append(
                SpeakerMapping(
                    speakerId: remoteIds[0],
                    displayName: remoteAttendees[0].bestName,
                    confidence: 1.0,
                    source: .deterministic
                )
            )
            return SpeakerAttribution(mappings: mappings, warning: nil)
        }

        // Several remote speakers or attendees: attempt LLM inference if available and attendees exist.
        var warning: String?
        if let llm, let calendarEvent, !remoteAttendees.isEmpty {
            let outcome = await inferWithLLM(
                remoteIds: remoteIds,
                transcript: transcript,
                remoteAttendees: remoteAttendees,
                userDisplayName: userDisplayName,
                meetingTitle: calendarEvent.title,
                llm: llm
            )
            switch outcome {
            case .success(let inferred):
                mappings.append(contentsOf: inferred)
                return SpeakerAttribution(mappings: mappings, warning: nil)
            case .failure(let failure):
                warning = "Speaker names could not be guessed: \(failure.message)"
            }
        }

        // Graceful fallback: clean human-readable labels ("Speaker 1", "Speaker 2", ...)
        for (idx, spkId) in remoteIds.enumerated() {
            mappings.append(
                SpeakerMapping(
                    speakerId: spkId,
                    displayName: "Speaker \(idx + 1)",
                    confidence: 0.0,
                    source: .llm,
                    reason: "Needs manual assignment"
                )
            )
        }
        return SpeakerAttribution(mappings: mappings, warning: warning)
    }

    private func inferWithLLM(
        remoteIds: [String],
        transcript: TranscriptResult,
        remoteAttendees: [Attendee],
        userDisplayName: String,
        meetingTitle: String,
        llm: LLMProvider
    ) async -> Result<[SpeakerMapping], AttributionFailure> {
        let attendeeList =
            remoteAttendees
            .map { "- \($0.bestName) (\($0.email))" }
            .joined(separator: "\n")

        let systemPrompt = """
            You attribute diarized remote speaker IDs in a bilingual (Persian/English) meeting transcript to calendar attendees.
            The diarizer is imperfect: it can split ONE person into several speaker IDs (for example when their audio changes mid-call). When two IDs are the same person, give both IDs the same name.
            Not every invited attendee necessarily joined or spoke.
            Use evidence: who is addressed by name and who answers, self-references, topic continuity, and when each ID starts and stops talking.
            Return ONLY valid JSON mapping each speakerId to {"name": "...", "confidence": 0.0-1.0, "reason": "short reason"}.
            Use only names from the attendee list. If unsure, use low confidence (<0.6).
            """
        let userPrompt = """
            Meeting: \(meetingTitle)
            Local user (already identified as ch0_local): \(userDisplayName)

            Remote attendees:
            \(attendeeList)

            Speaker IDs to attribute: \(remoteIds.joined(separator: ", "))

            Transcript:
            \(Self.transcriptForPrompt(transcript, userDisplayName: userDisplayName))
            """

        let raw: String
        do {
            raw = try await llm.complete(systemPrompt: systemPrompt, userPrompt: userPrompt)
        } catch {
            return .failure(AttributionFailure(message: error.localizedDescription))
        }

        let jsonStr = extractJSONObject(from: raw)
        guard let data = jsonStr.data(using: .utf8),
            let parsed = try? JSONDecoder().decode([String: LLMGuess].self, from: data)
        else {
            return .failure(AttributionFailure(message: "the AI model did not return valid JSON."))
        }

        // Any spelling of an invitee (name, email, email local part) maps to their one display name.
        var canonicalName: [String: String] = [:]
        for attendee in remoteAttendees {
            for alias in [attendee.bestName, attendee.email, String(attendee.email.split(separator: "@").first ?? "")] {
                let key = alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !key.isEmpty, canonicalName[key] == nil { canonicalName[key] = attendee.bestName }
            }
        }
        var matchedAny = false
        let mappings = remoteIds.enumerated().map { idx, spkId in
            let rawName = parsed[spkId]?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let guess = parsed[spkId], !rawName.isEmpty, !Self.isAbstention(rawName, confidence: guess.confidence) {
                matchedAny = true
                let invitee = canonicalName[rawName.lowercased()]
                let name = invitee ?? rawName
                var confidence = min(max(guess.confidence, 0.0), 1.0)
                var reason = guess.reason
                // A name off the invite list is never auto-confirmed.
                if invitee == nil {
                    confidence = min(confidence, Self.offListConfidenceCap)
                    reason = "Not on the invite list. " + (reason ?? "")
                }
                return SpeakerMapping(
                    speakerId: spkId,
                    displayName: name,
                    confidence: confidence,
                    source: .llm,
                    reason: reason
                )
            }
            return SpeakerMapping(
                speakerId: spkId,
                displayName: "Speaker \(idx + 1)",
                confidence: 0.0,
                source: .llm,
                reason: "Not matched by LLM"
            )
        }
        guard matchedAny else {
            return .failure(AttributionFailure(message: "the AI model returned no speaker guesses."))
        }
        return .success(mappings)
    }

    /// "Unknown"-style answers or zero confidence are the model declining to guess, not a name.
    static func isAbstention(_ name: String, confidence: Double) -> Bool {
        let declined: Set<String> = ["unknown", "unsure", "n/a", "none", "?"]
        return confidence <= 0 || declined.contains(name.lowercased())
    }

    /// Renders the transcript as `[mm:ss] speakerId: text` lines. When it exceeds the character
    /// budget, keeps the opening of the meeting and appends excerpts for every speaker so each
    /// ID still has evidence.
    static func transcriptForPrompt(_ transcript: TranscriptResult, userDisplayName: String) -> String {
        func line(_ u: Utterance) -> String {
            let total = Int(u.startTime)
            let stamp = String(format: "%02d:%02d", total / 60, total % 60)
            let label = u.speakerId == "ch0_local" ? "ch0_local (\(userDisplayName))" : u.speakerId
            return "[\(stamp)] \(label): \(u.text)"
        }

        let allLines = transcript.utterances.map(line)
        let full = allLines.joined(separator: "\n")
        if full.count <= transcriptCharacterBudget { return full }

        // Excerpts get at most half the budget, each utterance clipped, so the total stays bounded.
        let bySpeaker = Dictionary(grouping: transcript.utterances, by: \.speakerId)
        let speakerIds = transcript.uniqueSpeakerIds
        let perSpeakerBudget = (transcriptCharacterBudget / 2) / max(speakerIds.count, 1)
        var excerpts: [String] = ["", "Additional excerpts per speaker:"]
        for utterances in speakerIds.compactMap({ bySpeaker[$0] }) {
            var used = 0
            for u in utterances.prefix(excerptsPerSpeaker) {
                var entry = line(u)
                if entry.count > excerptCharacterLimit { entry = String(entry.prefix(excerptCharacterLimit)) + "…" }
                if used + entry.count + 1 > perSpeakerBudget, used > 0 { break }
                if entry.count + 1 > perSpeakerBudget {
                    entry = String(entry.prefix(max(perSpeakerBudget - 2, 0))) + "…"
                }
                excerpts.append(entry)
                used += entry.count + 1
            }
        }
        let tail = String(excerpts.joined(separator: "\n").prefix(transcriptCharacterBudget - 40))
        let headBudget = max(transcriptCharacterBudget - tail.count - 40, 0)

        var head: [String] = []
        var used = 0
        for entry in allLines {
            // Skip a line that alone does not fit; shorter later lines still carry evidence.
            if used + entry.count + 1 > headBudget { continue }
            head.append(entry)
            used += entry.count + 1
        }
        return (head + ["[... transcript truncated ...]"]).joined(separator: "\n") + "\n" + tail
    }

    private func extractJSONObject(from raw: String) -> String {
        guard let start = raw.firstIndex(of: "{"),
            let end = raw.lastIndex(of: "}"),
            start < end
        else {
            return raw
        }
        return String(raw[start...end])
    }
}

struct AttributionFailure: Error, Equatable {
    let message: String
}

private struct LLMGuess: Decodable {
    let name: String
    let confidence: Double
    let reason: String?
}
