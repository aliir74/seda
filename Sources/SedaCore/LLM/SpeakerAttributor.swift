import Foundation

public struct SpeakerAttributor: Sendable {
    public init() {}

    public func attribute(
        transcript: TranscriptResult,
        calendarEvent: CalendarEventContext?,
        userDisplayName: String,
        llm: LLMProvider?
    ) async -> [SpeakerMapping] {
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
        guard !remoteIds.isEmpty else { return mappings }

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
            return mappings
        }

        // 3+ speakers or multiple remote attendees: attempt LLM inference if available and attendees exist.
        if let llm, !remoteAttendees.isEmpty {
            let inferred = await inferWithLLM(
                remoteIds: remoteIds,
                transcript: transcript,
                remoteAttendees: remoteAttendees,
                userDisplayName: userDisplayName,
                meetingTitle: calendarEvent?.title ?? "Meeting",
                llm: llm
            )
            if !inferred.isEmpty {
                mappings.append(contentsOf: inferred)
                return mappings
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
        return mappings
    }

    private func inferWithLLM(
        remoteIds: [String],
        transcript: TranscriptResult,
        remoteAttendees: [Attendee],
        userDisplayName: String,
        meetingTitle: String,
        llm: LLMProvider
    ) async -> [SpeakerMapping] {
        let attendeeList = remoteAttendees
            .map { "- \($0.bestName) (\($0.email))" }
            .joined(separator: "\n")

        var excerpts: [String] = []
        for spkId in remoteIds {
            let samples = transcript.utterances
                .filter { $0.speakerId == spkId }
                .prefix(4)
                .map { "  - \($0.text)" }
                .joined(separator: "\n")
            excerpts.append("\(spkId):\n\(samples)")
        }

        let systemPrompt = """
        You attribute diarized remote speaker IDs in a bilingual (Persian/English) meeting transcript to calendar attendees.
        Return ONLY valid JSON mapping each speakerId to {"name": "...", "confidence": 0.0-1.0, "reason": "short reason"}.
        Do not invent names outside the attendee list; if unsure, use low confidence (<0.6).
        """
        let userPrompt = """
        Meeting: \(meetingTitle)
        Local user (already identified as ch0_local): \(userDisplayName)

        Remote attendees:
        \(attendeeList)

        Remote speaker excerpts:
        \(excerpts.joined(separator: "\n\n"))
        """

        guard let raw = try? await llm.complete(systemPrompt: systemPrompt, userPrompt: userPrompt) else {
            return []
        }

        let jsonStr = extractJSONObject(from: raw)
        guard let data = jsonStr.data(using: .utf8),
              let parsed = try? JSONDecoder().decode([String: LLMGuess].self, from: data) else {
            return []
        }

        return remoteIds.enumerated().map { idx, spkId in
            if let guess = parsed[spkId], !guess.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return SpeakerMapping(
                    speakerId: spkId,
                    displayName: guess.name.trimmingCharacters(in: .whitespacesAndNewlines),
                    confidence: min(max(guess.confidence, 0.0), 1.0),
                    source: .llm,
                    reason: guess.reason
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
    }

    private func extractJSONObject(from raw: String) -> String {
        guard let start = raw.firstIndex(of: "{"),
              let end = raw.lastIndex(of: "}"),
              start < end else {
            return raw
        }
        return String(raw[start...end])
    }
}

private struct LLMGuess: Decodable {
    let name: String
    let confidence: Double
    let reason: String?
}
