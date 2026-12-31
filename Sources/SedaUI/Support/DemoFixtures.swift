import Foundation
import SedaCore

enum DemoFixtures {
    static func makeSampleMeetings() -> [MeetingRecord] {
        let now = Date()
        let yesterday = now.addingTimeInterval(-86_400)
        let twoDaysAgo = now.addingTimeInterval(-172_800)
        let threeDaysAgo = now.addingTimeInterval(-259_200)

        let sprintEvent = CalendarEventContext(
            eventId: "demo-sprint",
            accountEmail: "ali@ovou.com",
            calendarId: "primary",
            calendarName: "OVOU",
            title: "Engineering Sprint Review",
            startDate: yesterday,
            endDate: yesterday.addingTimeInterval(3480),
            conferenceURL: "https://meet.google.com/demo-sprint",
            attendees: [
                Attendee(email: "ali@ovou.com", displayName: "Ali", isSelf: true, responseStatus: "accepted"),
                Attendee(email: "amir@ovou.com", displayName: "Amir Zare", isSelf: false, responseStatus: "accepted"),
                Attendee(email: "zahra@ovou.com", displayName: "Zahra", isSelf: false, responseStatus: "accepted"),
                Attendee(email: "payam@ovou.com", displayName: "Payam", isSelf: false, responseStatus: "accepted"),
            ]
        )

        let sprint = MeetingRecord(
            title: "Engineering Sprint Review",
            startedAt: yesterday,
            endedAt: yesterday.addingTimeInterval(3480),
            durationSeconds: 3480,
            status: .needsReview,
            calendarEvent: sprintEvent,
            audioPath: nil,
            markdownPath: nil,
            transcript: TranscriptResult(
                engineName: "elevenlabs-scribe-v2",
                languageCode: "fas",
                utterances: [
                    Utterance(
                        speakerId: "ch0_local",
                        startTime: 724,
                        endTime: 736,
                        text: "برای k8s-deployment باید اول تگ deploy-2026-12-08 رو بزنیم بعد PR #345 رو مرج کنیم.",
                        channel: 0
                    ),
                    Utterance(
                        speakerId: "ch1_speaker_2",
                        startTime: 738,
                        endTime: 749,
                        text: "آره موافقم، فقط قبلش staging رو چک کنیم که migration روی database-main گیر نکنه.",
                        channel: 1
                    ),
                    Utterance(
                        speakerId: "ch1_speaker_1",
                        startTime: 752,
                        endTime: 763,
                        text: "من الان چک می‌کنم و توی Slack توی چنل #web-app خبر می‌دم.",
                        channel: 1
                    ),
                    Utterance(
                        speakerId: "ch1_speaker_0",
                        startTime: 766,
                        endTime: 778,
                        text: "عالیه، پس بعد از تایید زهرا، promote-production رو استارت می‌زنیم.",
                        channel: 1
                    ),
                ],
                durationSeconds: 3480
            ),
            speakerMappings: [
                SpeakerMapping(speakerId: "ch0_local", displayName: "Ali", confidence: 1.0, source: .deterministic),
                SpeakerMapping(
                    speakerId: "ch1_speaker_0", displayName: "Amir Zare", confidence: 0.96, source: .llm,
                    reason: "Mentioned production promote"),
                SpeakerMapping(
                    speakerId: "ch1_speaker_1", displayName: "Zahra", confidence: 0.94, source: .llm,
                    reason: "Referenced by name"),
                SpeakerMapping(
                    speakerId: "ch1_speaker_2", displayName: "Payam", confidence: 0.84, source: .llm,
                    reason: "Remaining attendee"),
            ],
            summaryMarkdown:
                "- **Key Points:** Cut `deploy-2026-12-08` before merging PR #345; verify migration safety first.\n- **Action Items:** Zahra to verify migration and report in `#web-app`."
        )

        let quandriEvent = CalendarEventContext(
            eventId: "demo-quandri",
            accountEmail: "aliirani74@gmail.com",
            calendarId: "primary",
            calendarName: "Personal",
            title: "Quandri Onboarding Sync",
            startDate: twoDaysAgo,
            endDate: twoDaysAgo.addingTimeInterval(1500),
            attendees: [
                Attendee(email: "aliirani74@gmail.com", displayName: "Ali", isSelf: true),
                Attendee(email: "rachel@quandri.io", displayName: "Rachel Ward", isSelf: false),
            ]
        )

        let quandri = MeetingRecord(
            title: "Quandri Onboarding Sync",
            startedAt: twoDaysAgo,
            endedAt: twoDaysAgo.addingTimeInterval(1500),
            durationSeconds: 1500,
            status: .synced,
            calendarEvent: quandriEvent,
            transcript: TranscriptResult(
                engineName: "elevenlabs-scribe-v2",
                languageCode: "eng",
                utterances: [
                    Utterance(
                        speakerId: "ch1_speaker_0", startTime: 18, endTime: 32,
                        text:
                            "Thanks for joining Ali. We wanted to align on your laptop setup and start-date timeline.",
                        channel: 1),
                    Utterance(
                        speakerId: "ch0_local", startTime: 34, endTime: 48,
                        text:
                            "Sounds good, I am keeping an eye on the work permit update and will keep you posted right away.",
                        channel: 0),
                ],
                durationSeconds: 1500
            ),
            speakerMappings: [
                SpeakerMapping(speakerId: "ch0_local", displayName: "Ali", confidence: 1.0, source: .deterministic),
                SpeakerMapping(
                    speakerId: "ch1_speaker_0", displayName: "Rachel Ward", confidence: 1.0, source: .deterministic),
            ]
        )

        let payamEvent = CalendarEventContext(
            eventId: "demo-payam",
            accountEmail: "ali@ovou.com",
            calendarId: "primary",
            calendarName: "OVOU",
            title: "1-1 Payam",
            startDate: threeDaysAgo,
            endDate: threeDaysAgo.addingTimeInterval(1860),
            attendees: [
                Attendee(email: "ali@ovou.com", displayName: "Ali", isSelf: true),
                Attendee(email: "payam@ovou.com", displayName: "Payam", isSelf: false),
            ]
        )

        let payam = MeetingRecord(
            title: "1-1 Payam",
            startedAt: threeDaysAgo,
            endedAt: threeDaysAgo.addingTimeInterval(1860),
            durationSeconds: 1860,
            status: .synced,
            calendarEvent: payamEvent,
            transcript: TranscriptResult(
                engineName: "elevenlabs-scribe-v2",
                languageCode: "fas",
                utterances: [
                    Utterance(
                        speakerId: "ch0_local", startTime: 10, endTime: 22,
                        text: "این هفته روی delivery metrics و dashboard کار کردیم.", channel: 0),
                    Utterance(
                        speakerId: "ch1_speaker_0", startTime: 24, endTime: 36,
                        text: "خیلی خوبه، cycle time این اسپرینت چطور بود؟", channel: 1),
                ],
                durationSeconds: 1860
            ),
            speakerMappings: [
                SpeakerMapping(speakerId: "ch0_local", displayName: "Ali", confidence: 1.0, source: .deterministic),
                SpeakerMapping(
                    speakerId: "ch1_speaker_0", displayName: "Payam", confidence: 1.0, source: .deterministic),
            ]
        )

        return [sprint, quandri, payam]
    }
}
