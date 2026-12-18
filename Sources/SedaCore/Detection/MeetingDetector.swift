import Foundation

public enum MeetingDetectorState: Sendable, Equatable {
    case idle
    case promptingAdHoc(bundleId: String)
    case promptingScheduled(event: CalendarEventContext)
    case recordingScheduled(event: CalendarEventContext)
    case recordingAdHoc(title: String)
}

public enum MeetingDetectorAction: Sendable, Equatable {
    case startScheduledRecording(CalendarEventContext)
    case promptAdHocCall(bundleId: String)
    /// Ask the user whether to record this scheduled meeting (Settings: "Ask me").
    case promptScheduledRecording(CalendarEventContext)
    /// The call or the event window ended while a prompt was showing: take the prompt down.
    case clearPrompt
    case expireScheduledPrompt
    case stopRecording
}

/// Pure, clock-injectable state machine for meeting detection:
/// - Active calendar event (from 5 min before its start) + target call app mic active ->
///   ask "Start recording?" once (default), auto-start, or nothing, per `config.scheduledMeetingStart`
/// - No calendar event + target call app mic active for >5s -> 1-click ad-hoc prompt
/// - Target call app mic inactive for >hangupSilenceTimeoutSeconds -> auto-stop recording
/// - Manual stop or "Don't record" -> no start or prompt for that calendar event and no ad-hoc prompt
///   until the call ends (call audio quiet for hangupSilenceTimeoutSeconds); other events in the same
///   call still start or prompt
public actor MeetingDetector {
    public private(set) var state: MeetingDetectorState = .idle
    private var adHocMicStartedAt: Date?
    private var micInactiveSince: Date?
    private var dismissedAdHocUntil: Date?
    /// Events the user stopped by hand; they must not auto-start again during the same call.
    public private(set) var suppressedEventIds: Set<String> = []
    /// Set by a manual stop, so the same call never re-prompts as ad-hoc.
    public private(set) var suppressedUntilCallEnds = false
    /// When call audio went quiet after a manual stop; suppression clears once it stays quiet long enough.
    private var suppressionQuietSince: Date?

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
        // Drop stopped events before picking, so a stopped event in its grace window cannot hide the next one.
        let matchingEvent = GoogleCalendarService.activeEvent(
            in: calendarEvents.filter { !suppressedEventIds.contains($0.eventId) },
            at: now,
            graceSeconds: eventGraceSeconds
        )

        switch state {
        case .idle:
            micInactiveSince = nil
            guard isCallAudioActive else {
                adHocMicStartedAt = nil
                clearSuppressionIfCallEnded(now: now, config: config)
                return []
            }
            suppressionQuietSince = nil

            if let event = matchingEvent, let action = scheduledAction(for: event, config: config) {
                return [action]
            }

            if suppressedUntilCallEnds {
                return []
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
                return [.clearPrompt]
            }
            // A scheduled event came into its window while prompting: it replaces the ad-hoc prompt.
            if let event = matchingEvent, let action = scheduledAction(for: event, config: config) {
                return [.clearPrompt, action]
            }
            return []

        case .promptingScheduled(let event):
            // Audio gaps and calendar refreshes must not dismiss an unanswered reminder.
            if config.scheduledMeetingStart == .off {
                adHocMicStartedAt = nil
                state = .idle
                return [.clearPrompt]
            }
            if matchingEvent?.eventId != event.eventId, now > event.endDate.addingTimeInterval(eventGraceSeconds) {
                state = .idle
                return [.expireScheduledPrompt] + tick(now: now, activeProcesses: activeProcesses, calendarEvents: calendarEvents, config: config)
            }
            guard isCallAudioActive, let current = matchingEvent else { return [] }
            if current.eventId != event.eventId, let action = scheduledAction(for: current, config: config) {
                return [action]
            }
            if config.scheduledMeetingStart == .autoStart {
                state = .recordingScheduled(event: event)
                return [.clearPrompt, .startScheduledRecording(event)]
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
                // The call hung up, so any earlier manual-stop suppression is over too.
                suppressedUntilCallEnds = false
                suppressedEventIds.removeAll()
                suppressionQuietSince = nil
                micInactiveSince = nil
                adHocMicStartedAt = nil
                state = .idle
                return [.stopRecording]
            }
            return []
        }
    }

    /// `nil` when the setting is `.off`, so the call falls through to the ad-hoc rules.
    private func scheduledAction(for event: CalendarEventContext, config: SedaConfig) -> MeetingDetectorAction? {
        switch config.scheduledMeetingStart {
        case .autoStart:
            adHocMicStartedAt = nil
            state = .recordingScheduled(event: event)
            return .startScheduledRecording(event)
        case .ask:
            adHocMicStartedAt = nil
            state = .promptingScheduled(event: event)
            return .promptScheduledRecording(event)
        case .off:
            return nil
        }
    }

    /// "Don't record": no prompt for this event, and no ad-hoc prompt, until the call ends.
    /// Takes the event id so a late click on an old banner still silences only that event.
    public func declineScheduledRecording(eventId: String) {
        suppressedEventIds.insert(eventId)
        suppressedUntilCallEnds = true
        suppressionQuietSince = nil
        if case .promptingScheduled(let event) = state, event.eventId == eventId {
            adHocMicStartedAt = nil
            state = .idle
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

    /// One empty audio poll is not a hang-up: wait out the same silence window that auto-stop uses.
    private func clearSuppressionIfCallEnded(now: Date, config: SedaConfig) {
        guard suppressedUntilCallEnds || !suppressedEventIds.isEmpty else { return }
        guard let quietSince = suppressionQuietSince else {
            suppressionQuietSince = now
            return
        }
        if now.timeIntervalSince(quietSince) >= config.hangupSilenceTimeoutSeconds {
            suppressedUntilCallEnds = false
            suppressedEventIds.removeAll()
            suppressionQuietSince = nil
        }
    }

    /// A user stop (or a failed start). Without suppression the next tick would start the same call again.
    public func manualStop() {
        if case .recordingScheduled(let event) = state {
            suppressedEventIds.insert(event.eventId)
        }
        suppressedUntilCallEnds = true
        suppressionQuietSince = nil
        adHocMicStartedAt = nil
        micInactiveSince = nil
        state = .idle
    }
}
