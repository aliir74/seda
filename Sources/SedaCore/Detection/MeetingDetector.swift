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
/// - Once a call mic is seen, continuous inactivity for hangupSilenceTimeoutSeconds -> auto-stop
/// - Manual stop or "Don't record" -> no start or prompt for that calendar event and no ad-hoc prompt
///   until the call ends (call audio quiet for hangupSilenceTimeoutSeconds); other events in the same
///   call still start or prompt
public actor MeetingDetector {
    public private(set) var state: MeetingDetectorState = .idle
    private var adHocMicStartedAt: Date?
    private var micInactiveSince: Date?
    // A manual recording may be in person, in an unknown app, or started before joining.
    // No call observed yet is different from a call hanging up.
    private var observedCall = false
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
        config: SedaConfig,
        disconnectedAccounts: Set<String> = []
    ) -> [MeetingDetectorAction] {
        if case .promptingScheduled(let event) = state, disconnectedAccounts.contains(event.accountEmail.lowercased()) {
            state = .idle
        }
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
            guard let activeCall = activeProcesses.first else {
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
                    let bundle = activeCall.bundleId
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
                return [.expireScheduledPrompt]
                    + tick(now: now, activeProcesses: activeProcesses, calendarEvents: calendarEvents, config: config)
            }
            guard isCallAudioActive, let current = matchingEvent else { return [] }
            if current.eventId != event.eventId, let action = scheduledAction(for: current, config: config) {
                return [action]
            }
            if config.scheduledMeetingStart == .autoStart {
                beginRecording(.recordingScheduled(event: event), observedCall: true)
                return [.clearPrompt, .startScheduledRecording(event)]
            }
            return []

        case .recordingScheduled, .recordingAdHoc:
            if isCallAudioActive {
                observedCall = true
                micInactiveSince = nil
                return []
            }
            guard observedCall else { return [] }
            if micInactiveSince == nil {
                micInactiveSince = now
                return []
            }
            if let inactiveAt = micInactiveSince,
                now.timeIntervalSince(inactiveAt) >= config.hangupSilenceTimeoutSeconds
            {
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
            beginRecording(.recordingScheduled(event: event), observedCall: true)
            return .startScheduledRecording(event)
        case .ask:
            adHocMicStartedAt = nil
            state = .promptingScheduled(event: event)
            return .promptScheduledRecording(event)
        case .off:
            return nil
        }
    }

    // The account disconnected after tick chose auto-start but before capture began.
    public func cancelPendingStart(for event: CalendarEventContext) {
        if state == .recordingScheduled(event: event) { state = .idle }
    }

    /// "Don't record": no prompt for this event, and no ad-hoc prompt, until the call ends.
    /// Ignore stale answers, including ones queued before the current call.
    public func declineScheduledRecording(eventId: String) {
        guard case .promptingScheduled(let event) = state, event.eventId == eventId else { return }
        suppressedEventIds.insert(eventId)
        suppressedUntilCallEnds = true
        suppressionQuietSince = nil
        adHocMicStartedAt = nil
        state = .idle
    }

    public func acceptAdHocRecording(title: String = "Ad-hoc Meeting") {
        beginRecording(.recordingAdHoc(title: title), observedCall: true)
    }

    public func dismissAdHocPrompt(now: Date, snoozeSeconds: TimeInterval = 300) {
        adHocMicStartedAt = nil
        dismissedAdHocUntil = now.addingTimeInterval(snoozeSeconds)
        state = .idle
    }

    public func manualStart(title: String = "Manual Recording", event: CalendarEventContext? = nil) {
        // Accepting a prompt counts as detection even if the call ends before the next poll.
        if let event {
            let prompted = state == .promptingScheduled(event: event)
            beginRecording(.recordingScheduled(event: event), observedCall: prompted)
        } else {
            beginRecording(.recordingAdHoc(title: title), observedCall: false)
        }
    }

    private func beginRecording(_ recording: MeetingDetectorState, observedCall: Bool) {
        adHocMicStartedAt = nil
        micInactiveSince = nil
        self.observedCall = observedCall
        state = recording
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
