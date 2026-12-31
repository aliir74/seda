import Foundation

public struct MeetingSummarizer: Sendable {
    public init() {}

    public func summarize(
        meeting: MeetingRecord,
        llm: LLMProvider
    ) async throws -> String {
        guard let transcript = meeting.transcript, !transcript.utterances.isEmpty else {
            return ""
        }

        let lines = transcript.utterances.prefix(250).map { u in
            let speaker = meeting.resolvedSpeakerName(for: u.speakerId)
            return "\(speaker): \(u.text)"
        }.joined(separator: "\n")

        let systemPrompt = """
            Write a concise meeting summary in clean Markdown with two short sections:
            - **Key Points** (3-5 bullets)
            - **Action Items** (owner + task, or "None")
            Keep technical terms in English. Match the primary language of the meeting (English or Persian) unless mixed, in which case concise English bullets with original names/terms are preferred. No filler.
            """
        let userPrompt = """
            Meeting: \(meeting.title)
            Transcript:
            \(lines)
            """
        return try await llm.complete(systemPrompt: systemPrompt, userPrompt: userPrompt)
    }
}
