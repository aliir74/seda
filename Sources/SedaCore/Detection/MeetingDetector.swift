import Foundation

public enum MeetingDetectorState: Sendable, Equatable {
    case idle
    case promptingAdHoc(bundleId: String)
    case recordingScheduled(event: CalendarEventContext)
    case recordingAdHoc(title: String)
}

public enum MeetingDetectorAction: Sendable, Equatable {
    case startScheduledRecording(CalendarEventContext)
    case promptAdHocCall(bundleId: String)
    case stopRecording
}

/// Pure, clock-injectable state machine for meeting detection:
/// - Active calendar event + target call app mic active -> auto-start recording
/// - No calendar event + target call app mic active for >5s -> 1-click ad-hoc prompt
/// - Target call app mic inactive for >hangupSilenceTimeoutSeconds -> auto-stop recording
public actor MeetingDetector {
    public private(set) var state: MeetingDetectorState = .idle
    private var adHocMicStartedAt: Date?
    private var micInactiveSince: Date?
    private var dismissedAdHocUntil: Date?

    public let adHocPromptDelaySeconds: TimeInterval
    public let eventGraceSeconds: TimeInterval

    public init(
        adHocPromptDelaySeconds: TimeInterval = 5,
        eventGraceSeconds: TimeInterval = 300
    ) {
        self.adHocPromptDelaySeconds = adHocPromptDelaySeconds
        self.eventGraceSeconds = eventGraceSeconds
    }

    public func tick(
        now: Date,
        activeProcesses: [ActiveCallProcess],
        calendarEvents: [CalendarEventContext],
        config: SedaConfig
    ) -> [MeetingDetectorAction] {
        let isCallAudioActive = !activeProcesses.isEmpty
        let matchingEvent = GoogleCalendarService.activeEvent(
            in: calendarEvents,
            at: now,
            graceSeconds: eventGraceSeconds
        )

        switch state {
        case .idle:
            micInactiveSince = nil
            guard isCallAudioActive else {
                adHocMicStartedAt = nil
                return []
            }

            if let event = matchingEvent, config.autoStartScheduledMeetings {
                adHocMicStartedAt = nil
                state = .recordingScheduled(event: event)
                return [.startScheduledRecording(event)]
            }

            if config.promptAdHocCalls {
                if let dismissedUntil = dismissedAdHocUntil, now < dismissedUntil {
                    return []
                }
                if adHocMicStartedAt == nil {
                    adHocMicStartedAt = now
                    return []
                }
                if let started = adHocMicStartedAt, now.timeIntervalSince(started) >= adHocPromptDelaySeconds {
                    let bundle = activeProcesses.first?.bundleId ?? "Call"
                    state = .promptingAdHoc(bundleId: bundle)
                    return [.promptAdHocCall(bundleId: bundle)]
                }
            }
            return []

        case .promptingAdHoc:
            if !isCallAudioActive {
                adHocMicStartedAt = nil
                state = .idle
                return []
            }
            // If a scheduled event comes into window while prompting, upgrade to auto-start
            if let event = matchingEvent, config.autoStartScheduledMeetings {
                adHocMicStartedAt = nil
                state = .recordingScheduled(event: event)
                return [.startScheduledRecording(event)]
            }
            return []

        case .recordingScheduled, .recordingAdHoc:
            if isCallAudioActive {
                micInactiveSince = nil
                return []
            }
            if micInactiveSince == nil {
                micInactiveSince = now
                return []
            }
            if let inactiveAt = micInactiveSince, now.timeIntervalSince(inactiveAt) >= config.hangupSilenceTimeoutSeconds {
                micInactiveSince = nil
                adHocMicStartedAt = nil
                state = .idle
                return [.stopRecording]
            }
            return []
        }
    }

    public func acceptAdHocRecording(title: String = "Ad-hoc Meeting") {
        adHocMicStartedAt = nil
        micInactiveSince = nil
        state = .recordingAdHoc(title: title)
    }

    public func dismissAdHocPrompt(now: Date, snoozeSeconds: TimeInterval = 300) {
        adHocMicStartedAt = nil
        dismissedAdHocUntil = now.addingTimeInterval(snoozeSeconds)
        state = .idle
    }

    public func manualStart(title: String = "Manual Recording", event: CalendarEventContext? = nil) {
        adHocMicStartedAt = nil
        micInactiveSince = nil
        if let event {
            state = .recordingScheduled(event: event)
        } else {
            state = .recordingAdHoc(title: title)
        }
    }

    public func manualStop() {
        adHocMicStartedAt = nil
        micInactiveSince = nil
        state = .idle
    }
}
