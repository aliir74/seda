import AppKit
import Foundation
import OSLog
import Observation
import SedaCore

@MainActor
protocol MeetingNoteWorkspace {
    func urlForApplication(toOpen url: URL) -> URL?
    func open(_ url: URL) -> Bool
    func activateFileViewerSelecting(_ urls: [URL])
}

extension NSWorkspace: MeetingNoteWorkspace {}

@MainActor
protocol WindowApplication {
    var windows: [NSWindow] { get }
    @discardableResult func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) -> Bool
    func activate(ignoringOtherApps flag: Bool)
}

extension NSApplication: WindowApplication {}

@MainActor
@Observable
public final class AppState {
    public var config: SedaConfig = SedaConfig() {
        didSet {
            if config.appearance != oldValue.appearance { SedaAppearance.apply(config.appearance) }
        }
    }
    public var meetings: [MeetingRecord] = []
    public var selectedMeetingId: UUID?
    public var upcomingEvents: [CalendarEventContext] = []

    public var isRecording: Bool = false
    /// Set once audio capture has actually started; drives the floating panel's timer.
    public private(set) var pausedAt: Date?
    public private(set) var pausedDuration: TimeInterval = 0
    public var isPaused: Bool { pausedAt != nil }

    public func togglePause() async {
        guard isRecording, let id = activeMeetingRecord?.id else { return }
        let pause = !isPaused
        if !isDemoMode { await audioEngine.setPaused(pause, recordingID: id) }
        guard isRecording, activeMeetingRecord?.id == id else { return }
        if pause {
            pausedAt = Date()
        } else if let pausedAt {
            pausedDuration += Date().timeIntervalSince(pausedAt)
            self.pausedAt = nil
        }
    }

    public var captureStartedAt: Date?
    /// True once the recorded calendar event's end time has passed; the pill shows "Meeting over".
    public var scheduledEndPassed: Bool = false
    public var activeMeetingTitle: String?
    public var activeMeetingRecord: MeetingRecord?
    public var levelSnapshot: AudioLevelSnapshot = AudioLevelSnapshot()
    // Two successive calls can use the same app. Each prompt needs its own identity.
    private struct AdHocPrompt {
        let bundleId: String
        let id: String

        init(bundleId: String) {
            self.bundleId = bundleId
            id = UUID().uuidString
        }
    }
    private var adHocPrompt: AdHocPrompt?
    var adHocPromptID: String? { adHocPrompt?.id }
    public var adHocPromptBundleId: String? {
        get { adHocPrompt?.bundleId }
        set { adHocPrompt = newValue.map(AdHocPrompt.init) }
    }
    let meetingReminder = MeetingReminder()
    public var scheduledPromptEvent: CalendarEventContext? {
        didSet {
            if oldValue != nil, scheduledPromptEvent == nil { meetingReminder.dismiss() }
        }
    }
    public var statusBannerMessage: String?

    public let isDemoMode: Bool

    private let configManager: ConfigManager
    private let secrets: SecretStore
    private let store: MeetingStore
    private let audioEngine: any AudioCapturing
    private let oauthClient: GoogleOAuthClient
    private let calendarService: any CalendarEventsProviding
    private let callMonitor: any CallAudioMonitoring
    private let detector: MeetingDetector
    private let pipeline: MeetingPipeline
    private let recordingIndicator: any RecordingIndicatorPresenting
    private let automationLauncher: any MeetingAutomationLaunching

    private let stagingDirURL: URL
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var calendarTask: Task<Void, Never>?
    @ObservationIgnored private var levelTask: Task<Void, Never>?
    private var changingCapture = false
    private static let log = Logger(subsystem: "com.aliirani.seda", category: "Recording")

    static func providerFactory(secrets: any SecretStore) -> @Sendable (SedaConfig) throws -> LLMProvider? {
        { config in try LLMProviderFactory.make(settings: config.llm, secrets: secrets) }
    }

    public convenience init(isDemoMode: Bool = false) {
        let secrets = FileSecretStore()
        let store = MeetingStore()
        let oauth = GoogleOAuthClient(secrets: secrets)
        let calendar = GoogleCalendarService(oauth: oauth, secrets: secrets)
        let stt = ElevenLabsScribeClient(secrets: secrets)
        let pipeline = MeetingPipeline(
            store: store,
            sttProvider: stt,
            llmProviderFactory: Self.providerFactory(secrets: secrets)
        )
        self.init(
            isDemoMode: isDemoMode,
            configManager: ConfigManager(),
            secrets: secrets,
            store: store,
            audioEngine: AudioCaptureEngine(),
            oauthClient: oauth,
            calendarService: calendar,
            callMonitor: CallAudioMonitor(),
            detector: MeetingDetector(),
            pipeline: pipeline,
            stagingDirectory: Self.defaultStagingDirectory,
            autoBootstrap: !isDemoMode,
            recordingIndicator: RecordingIndicatorController(),
            automationLauncher: MeetingAutomationLauncher()
        )
    }

    init(
        isDemoMode: Bool,
        configManager: ConfigManager,
        secrets: SecretStore,
        store: MeetingStore,
        audioEngine: any AudioCapturing,
        oauthClient: GoogleOAuthClient,
        calendarService: any CalendarEventsProviding,
        callMonitor: any CallAudioMonitoring,
        detector: MeetingDetector,
        pipeline: MeetingPipeline,
        stagingDirectory: URL,
        autoBootstrap: Bool,
        recordingIndicator: any RecordingIndicatorPresenting = NoopRecordingIndicator(),
        automationLauncher: any MeetingAutomationLaunching = MeetingAutomationLauncher()
    ) {
        self.isDemoMode = isDemoMode
        self.configManager = configManager
        self.secrets = secrets
        self.store = store
        self.audioEngine = audioEngine
        self.oauthClient = oauthClient
        self.calendarService = calendarService
        self.callMonitor = callMonitor
        self.detector = detector
        self.pipeline = pipeline
        self.stagingDirURL = stagingDirectory
        self.recordingIndicator = recordingIndicator
        self.automationLauncher = automationLauncher
        // At launch, not after bootstrap: the foreground-banner delegate must exist before the first recording.
        configureNotificationsIfBundled()

        if isDemoMode {
            let demo = DemoFixtures.makeSampleMeetings()
            self.meetings = demo
            self.selectedMeetingId = demo.first?.id
            self.config = SedaConfig(
                userDisplayName: "Ali",
                defaultOutputFolder: "~/Downloads/Obsidian/Vault26/Projects/Meetings",
                routingRules: [
                    RoutingRule(
                        name: "OVOU",
                        accountEmail: "ali@ovou.com",
                        outputFolder: "~/Downloads/Obsidian/Vault26/Projects/OVOU/OVOU Meetings",
                        generateSummary: true
                    )
                ],
                audioRetentionMode: .nextToTranscript,
                googleAccounts: [
                    GoogleAccountConfig(email: "ali@ovou.com", displayName: "OVOU"),
                    GoogleAccountConfig(email: "aliirani74@gmail.com", displayName: "Personal"),
                ]
            )
        } else if autoBootstrap {
            Task { await bootstrap() }
        }
    }

    var selectedMeeting: MeetingRecord? {
        guard let id = selectedMeetingId else { return meetings.first }
        return meetings.first { $0.id == id }
    }

    var nextUpcomingEvent: CalendarEventContext? { nextUpcomingEvent(at: Date()) }

    func nextUpcomingEvent(at now: Date) -> CalendarEventContext? {
        upcomingEvents.first { $0.endDate > now }
    }

    func bootstrap() async {
        do {
            config = try await configManager.load()

            // Recover any interrupted recordings from crash-safe .seda-pcm journals
            let recovered = await RecordingRecovery.recoverInterruptedRecordings(
                stagingDirectory: stagingDirURL,
                store: store
            )
            if !recovered.isEmpty {
                statusBannerMessage = "Recovered \(recovered.count) interrupted recording(s) from crash journal."
            }

            meetings = try await store.listAll()
            selectedMeetingId = meetings.first?.id
        } catch {
            statusBannerMessage = error.localizedDescription
        }
        startBackgroundLoops()
    }

    func saveConfig() {
        guard !isDemoMode else { return }
        let snapshot = config
        Task {
            do {
                try await configManager.save(snapshot)
            } catch {
                statusBannerMessage = "Failed to save config: \(error.localizedDescription)"
            }
        }
    }

    func loadSecret(_ key: SecretKey) -> String {
        guard !isDemoMode else { return "" }
        return (try? secrets.get(key)) ?? ""
    }

    func saveSecret(_ value: String, for key: SecretKey) {
        guard !isDemoMode else { return }
        do {
            if value.isEmpty {
                try secrets.delete(key)
            } else {
                try secrets.set(value, for: key)
            }
        } catch {
            statusBannerMessage = "Keychain error: \(error.localizedDescription)"
        }
    }

    func connectGoogleAccount() {
        guard !isDemoMode else {
            statusBannerMessage = "Google OAuth disabled in --demo mode."
            return
        }
        let clientId = config.googleClientId
        let clientSecret = loadSecret(.googleClientSecret)
        Task {
            do {
                let account = try await oauthClient.signInInteractively(clientId: clientId, clientSecret: clientSecret)
                if let idx = config.googleAccounts.firstIndex(where: {
                    $0.email.caseInsensitiveCompare(account.email) == .orderedSame
                }) {
                    config.googleAccounts[idx].needsReauth = false
                } else {
                    config.googleAccounts.append(account)
                }
                saveConfig()
                await refreshCalendarEvents()
            } catch {
                statusBannerMessage = error.localizedDescription
            }
        }
    }

    private var calendarRefresh = UUID()
    private var disconnectedCalendars: Set<String> = []

    func disconnectGoogleAccount(_ account: GoogleAccountConfig) {
        // A queued Disconnect can outlive the row that requested it.
        guard config.googleAccounts.contains(account) else { return }
        calendarRefresh = UUID()
        disconnectedCalendars.insert(account.id)
        upcomingEvents.removeAll { $0.accountEmail.lowercased() == account.id }
        if scheduledPromptEvent?.accountEmail.lowercased() == account.id { scheduledPromptEvent = nil }
        meetingReminder.dismiss(forAccount: account.id)
        config.googleAccounts.removeAll { $0.id == account.id }
        saveSecret("", for: .googleRefreshToken(accountEmail: account.email))
        saveConfig()

        // The invalidated fetch also covered the remaining calendars. Replace it
        // unless another refresh or disconnect has already superseded this one.
        guard !config.googleAccounts.isEmpty else { return }
        Task { [calendarRefresh] in
            guard self.calendarRefresh == calendarRefresh else { return }
            await refreshCalendarEvents()
        }
    }

    public func startManualRecording(event: CalendarEventContext? = nil) {
        guard !isRecording, !changingCapture else { return }
        clearRecordingPrompts()
        let title = event?.title ?? "Ad-hoc Meeting"
        if isDemoMode {
            beginDemoRecording(title: title, event: event)
            return
        }
        Task { await beginCapture(title: title, event: event) }
    }

    /// Stops only if `recordingId` is the recording in progress, so a stale banner never stops a newer one.
    public func stopRecording(ifRecordingId recordingId: String) {
        guard activeMeetingRecord?.id.uuidString == recordingId else { return }
        stopRecording()
    }

    public func stopRecording() {
        guard isRecording else { return }
        if isDemoMode {
            endDemoRecording()
            return
        }
        // Pin the recording now: the stop is async, and a new recording may start before it runs.
        guard let id = activeMeetingRecord?.id else { return }
        Task { await stopCapture(recordingId: id) }
    }

    func stopCapture(recordingId: UUID) async {
        guard activeMeetingRecord?.id == recordingId, !changingCapture else { return }
        // A tick between manualStop and clearing the UI could silently consume the next prompt.
        changingCapture = true
        Self.log.notice("Stop requested by user")
        await detector.manualStop()
        changingCapture = false
        await endCaptureAndProcess(expectedRecordingId: recordingId)
    }

    /// "Start recording" on the meeting-starting prompt. `eventId` comes from a notification banner:
    /// a click on an old banner (another meeting, or one already answered) does nothing.
    func acceptScheduledPrompt(eventId: String? = nil) {
        guard let event = scheduledPromptEvent, eventId == nil || eventId == event.eventId else { return }
        startManualRecording(event: event)
    }

    /// "Don't record": no more prompts for this meeting or this call until the call ends.
    func declineScheduledPrompt(eventId: String? = nil) {
        guard let id = scheduledPromptEvent?.eventId, eventId == nil || eventId == id else { return }
        scheduledPromptEvent = nil
        Task {
            await detector.declineScheduledRecording(eventId: id)
        }
    }

    func handlePromptAnswer(_ answer: RecordingPromptAnswer) {
        switch answer {
        case .startScheduled(let eventId): acceptScheduledPrompt(eventId: eventId)
        case .skipScheduled(let eventId): declineScheduledPrompt(eventId: eventId)
        case .startAdHoc: if adHocPromptBundleId != nil { acceptAdHocPrompt() }
        case .skipAdHoc: if adHocPromptBundleId != nil { dismissAdHocPrompt() }
        }
    }

    func acceptAdHocPrompt() {
        guard !isRecording, !changingCapture else { return }
        adHocPromptBundleId = nil
        if isDemoMode { return startManualRecording() }
        Task { await beginCapture(title: "Ad-hoc Meeting", event: nil, source: .adHocPrompt) }
    }

    func dismissAdHocPrompt() {
        adHocPromptBundleId = nil
        Task {
            await detector.dismissAdHocPrompt(now: Date())
        }
    }

    private(set) var speakerEditMessages: [UUID: String] = [:]

    func reportSpeakerEdit(_ id: UUID, message: String = "Speakers changed. Review the updated list and try again.") {
        speakerEditMessages[id] = message
        statusBannerMessage = message
    }

    private func clearSpeakerEdit(_ id: UUID) {
        if let message = speakerEditMessages.removeValue(forKey: id), statusBannerMessage == message {
            statusBannerMessage = nil
        }
    }

    public func renameSpeaker(
        meetingId: UUID, speakerId: String, newName: String, onlyThisId: Bool = false,
        expectedGroup: MeetingRecord.SpeakerEditTarget? = nil
    ) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isDemoMode {
            if let idx = meetings.firstIndex(where: { $0.id == meetingId }) {
                clearSpeakerEdit(meetingId)
                meetings[idx].renameSpeakerGroup(containing: speakerId, to: trimmed, onlyThisId: onlyThisId)
            }
            return
        }

        let cfg = config
        Task {
            do {
                if let updated = try await pipeline.renameSpeaker(
                    meetingId: meetingId, speakerId: speakerId, newName: trimmed, onlyThisId: onlyThisId,
                    expectedGroup: expectedGroup, config: cfg
                ) {
                    replaceMeetingInList(updated)
                    clearSpeakerEdit(meetingId)
                }
            } catch let stale as MeetingStore.StaleSpeakerEdit {
                replaceMeetingInList(stale.current)
                reportSpeakerEdit(meetingId)
            } catch let failure as MeetingPipeline.SpeakerNoteExportError {
                Self.log.error(
                    "Speaker note export failed: \(failure.underlying.localizedDescription, privacy: .private)")
                replaceMeetingInList(failure.saved)
                reportSpeakerEdit(
                    meetingId, message: "Name saved, but the note could not be updated. Save the name again to retry.")
            } catch {
                reportSpeakerEdit(meetingId, message: "Rename failed: \(error.localizedDescription)")
            }
        }
    }

    func retranscribe(meetingId: UUID) {
        guard !isDemoMode else {
            statusBannerMessage = "Re-transcribe is disabled in --demo mode."
            return
        }
        let cfg = config
        Task {
            do {
                let updated = try await pipeline.retranscribe(meetingId: meetingId, config: cfg)
                replaceMeetingInList(updated)
                clearSpeakerEdit(meetingId)
            } catch {
                statusBannerMessage = "Re-transcribe failed: \(error.localizedDescription)"
            }
        }
    }

    func openInObsidian(_ meeting: MeetingRecord, workspace: any MeetingNoteWorkspace = NSWorkspace.shared) {
        guard let path = meeting.markdownPath else { return }
        if let url = Self.obsidianOpenURL(for: path), workspace.urlForApplication(toOpen: url) != nil {
            _ = workspace.open(url)
            return
        }
        workspace.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @ObservationIgnored lazy var windowApplication: any WindowApplication = NSApplication.shared

    public func activateAppForWindow() {
        windowApplication.setActivationPolicy(.regular)
        windowApplication.activate(ignoringOtherApps: true)
    }

    func restoreAccessoryPolicyIfNoWindows() {
        let hasWindow = windowApplication.windows.contains { $0.isVisible && !$0.title.isEmpty && $0.level == .normal }
        if !hasWindow {
            windowApplication.setActivationPolicy(.accessory)
        }
    }

    private static var defaultStagingDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("Seda/staging", isDirectory: true)
    }

    static func obsidianOpenURL(for markdownPath: String) -> URL? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return markdownPath.addingPercentEncoding(withAllowedCharacters: allowed).flatMap {
            URL(string: "obsidian://open?path=\($0)")
        }
    }

    enum CaptureSource { case manual, adHocPrompt, autoStart }

    func beginCapture(title: String, event: CalendarEventContext?, source: CaptureSource = .manual) async {
        // Hold the slot before the first suspension, including the detector and journal writes.
        guard !isRecording, !changingCapture else { return }
        changingCapture = true
        defer { changingCapture = false }
        // A pending poll can finish after the button tap but before this task starts.
        clearRecordingPrompts()
        switch source {
        case .manual: await detector.manualStart(title: title, event: event)
        case .adHocPrompt: await detector.acceptAdHocRecording(title: title)
        case .autoStart: break  // tick already moved the detector to recording
        }
        let stagingDir = stagingDirURL
        var record = MeetingRecord(title: title, startedAt: Date(), status: .recording, calendarEvent: event)
        let tempAudioURL = stagingDir.appendingPathComponent("\(record.id.uuidString).m4a")
        record.audioPath = tempAudioURL.path

        do {
            // Persist the .recording metadata to disk immediately so crash recovery knows its title & calendar
            try await store.save(record)
            try await audioEngine.startRecording(to: tempAudioURL, recordingID: record.id)
            Self.log.notice("Audio capture started")
            isRecording = true
            activeMeetingTitle = title
            activeMeetingRecord = record
            meetings.insert(record, at: 0)
            selectedMeetingId = record.id
            captureStartedAt = Date()
            scheduledEndPassed = false
            startLevelPolling()
            recordingIndicator.recordingDidStart(appState: self, title: title)
        } catch {
            Self.log.error("Audio capture failed to start: \(error.localizedDescription, privacy: .private)")
            statusBannerMessage = "Recording failed: \(error.localizedDescription)"
            await detector.manualStop()
            record.status = .failed
            record.lastError = error.localizedDescription
            if !FileManager.default.fileExists(atPath: tempAudioURL.path) { record.audioPath = nil }
            try? await store.save(record)
        }
    }

    func endCaptureAndProcess(expectedRecordingId: UUID? = nil, processInBackground: Bool = false) async {
        guard var record = activeMeetingRecord else { return }
        if let expectedRecordingId, record.id != expectedRecordingId { return }
        isRecording = false
        activeMeetingTitle = nil
        activeMeetingRecord = nil
        pausedAt = nil
        pausedDuration = 0
        captureStartedAt = nil
        scheduledEndPassed = false
        stopLevelPolling()
        recordingIndicator.recordingDidStop()

        do {
            let audioURL = try await audioEngine.stopRecording()
            record.endedAt = Date()
            record.durationSeconds = record.endedAt!.timeIntervalSince(record.startedAt)
            record.status = .transcribing
            replaceMeetingInList(record)

            // A slow transcription must not block the next call's mic polls.
            let task = Task { [config, record] in
                await process(record, audioURL: audioURL, config: config)
            }
            if !processInBackground { await task.value }
        } catch {
            record.status = .failed
            record.lastError = error.localizedDescription
            replaceMeetingInList(record)
            try? await store.save(record)
            statusBannerMessage = "Recording failed: \(error.localizedDescription)"
        }
    }

    private func process(_ meeting: MeetingRecord, audioURL: URL, config: SedaConfig) async {
        do {
            let processed = try await pipeline.processCompletedRecording(
                meeting: meeting, recordedAudioURL: audioURL, config: config)
            replaceMeetingInList(processed)
            clearSpeakerEdit(processed.id)
            await runMeetingAutomation(for: processed)
        } catch {
            var record = meeting
            record.status = .failed
            record.lastError = error.localizedDescription
            replaceMeetingInList(record)
            statusBannerMessage = "Transcription failed: \(error.localizedDescription)"
        }
    }

    /// Hands a freshly recorded meeting to the configured agent (T3 thread, Claude Code or Codex).
    /// Runs only after a live recording, never on re-transcribe, so one meeting starts one session.
    func runMeetingAutomation(for meeting: MeetingRecord) async {
        let settings = config.automation
        guard settings.enabled, !isDemoMode else { return }
        do {
            let result = try await automationLauncher.launch(meeting: meeting, settings: settings)
            let banner = AutomationBanner(meetingTitle: meeting.title, result: result)
            SedaNotifications.post(
                identifier: "seda-automation-\(meeting.id.uuidString)",
                title: banner.title,
                body: banner.body,
                threadURL: banner.threadURL
            )
        } catch {
            statusBannerMessage = "\(settings.target.displayName) launch failed: \(error.localizedDescription)"
        }
    }

    /// Polls mic/system levels ~7x per second so the floating panel's meters feel live.
    private func startLevelPolling() {
        levelTask?.cancel()
        let engine = audioEngine
        levelTask = Task { [weak self] in
            while !Task.isCancelled {
                let snapshot = await engine.currentLevels()
                guard !Task.isCancelled, let self, self.isRecording else { return }
                self.levelSnapshot = snapshot
                self.checkScheduledEnd(now: Date())
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
    }

    /// Fires the "meeting is over" suggestion once per recording, when the event's end time passes.
    func checkScheduledEnd(now: Date) {
        guard isRecording, !scheduledEndPassed,
            let event = activeMeetingRecord?.calendarEvent, now >= event.endDate
        else { return }
        // Started inside the grace window after the end: "over" from the first second would only nag.
        if let started = captureStartedAt, started >= event.endDate { return }
        scheduledEndPassed = true
        recordingIndicator.meetingDidReachScheduledEnd(appState: self, title: event.title, endedAt: event.endDate)
    }

    /// A short fake calendar event for `--demo-record`, so the meeting-over flow can be shown.
    public static func demoLiveEvent(endingIn seconds: TimeInterval, now: Date = Date()) -> CalendarEventContext {
        CalendarEventContext(
            eventId: "demo-live",
            accountEmail: "demo@example.com",
            calendarId: "primary",
            calendarName: "Work",
            title: "Design Review",
            startDate: now.addingTimeInterval(-60),
            endDate: now.addingTimeInterval(seconds)
        )
    }

    private func stopLevelPolling() {
        levelTask?.cancel()
        levelTask = nil
        levelSnapshot = AudioLevelSnapshot()
    }

    /// `--demo` recording: no audio hardware, synthetic levels, same banner + floating panel.
    func beginDemoRecording(title: String, event: CalendarEventContext?) {
        let record = MeetingRecord(title: title, startedAt: Date(), status: .recording, calendarEvent: event)
        isRecording = true
        activeMeetingTitle = title
        activeMeetingRecord = record
        meetings.insert(record, at: 0)
        selectedMeetingId = record.id
        captureStartedAt = Date()
        scheduledEndPassed = false
        recordingIndicator.recordingDidStart(appState: self, title: title)

        levelTask?.cancel()
        levelTask = Task { [weak self] in
            var tick = 0.0
            while !Task.isCancelled {
                guard let self, self.isRecording, let started = self.activeMeetingRecord?.startedAt else { return }
                tick += 1
                self.levelSnapshot = AudioLevelSnapshot(
                    micRMS: Float(0.11 + 0.09 * sin(tick * 0.9)),
                    systemRMS: Float(0.09 + 0.08 * sin(tick * 0.55 + 1.3)),
                    durationSeconds: (self.pausedAt ?? Date()).timeIntervalSince(started) - self.pausedDuration
                )
                self.checkScheduledEnd(now: Date())
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
    }

    func endDemoRecording() {
        guard var record = activeMeetingRecord else { return }
        isRecording = false
        activeMeetingTitle = nil
        activeMeetingRecord = nil
        pausedAt = nil
        pausedDuration = 0
        captureStartedAt = nil
        scheduledEndPassed = false
        stopLevelPolling()
        recordingIndicator.recordingDidStop()
        record.endedAt = Date()
        record.durationSeconds = record.endedAt!.timeIntervalSince(record.startedAt)
        record.status = .synced
        replaceMeetingInList(record)
    }

    deinit {
        calendarTask?.cancel()
        monitorTask?.cancel()
        levelTask?.cancel()
    }

    // Hold the state only during a refresh, never across the polling interval.
    private func startBackgroundLoops() {
        calendarTask?.cancel()
        calendarTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshCalendarEvents()
                try? await Task.sleep(nanoseconds: 120_000_000_000)  // 2 minutes
            }
        }

        monitorTask?.cancel()
        monitorTask = Task { [weak self, callMonitor] in
            while !Task.isCancelled {
                await self?.pollCalls(now: Date(), activeProcesses: callMonitor.activeCallProcesses())
                try? await Task.sleep(nanoseconds: 1_000_000_000)  // 1 second
            }
        }
    }

    private var pollingCalls = false

    func pollCalls(now: Date, activeProcesses: [ActiveCallProcess]) async {
        await pollCalls { disconnected in
            await detector.tick(
                now: now, activeProcesses: activeProcesses, calendarEvents: upcomingEvents, config: config,
                disconnectedAccounts: disconnected)
        }
    }

    func pollCalls(tick: (Set<String>) async -> [MeetingDetectorAction]) async {
        guard !changingCapture, !pollingCalls else { return }
        pollingCalls = true
        defer { pollingCalls = false }
        let recordingId = activeMeetingRecord?.id
        let disconnected = disconnectedCalendars
        disconnectedCalendars.removeAll()
        let actions = await tick(disconnected)
        guard !changingCapture, recordingId == activeMeetingRecord?.id else { return }
        for action in actions {
            await handleDetectorAction(action)
        }
    }

    func handleDetectorAction(_ action: MeetingDetectorAction) async {
        switch action {
        case .startScheduledRecording(let event):
            // A disconnect can run while the detector is computing this tick.
            guard !disconnectedCalendars.contains(event.accountEmail.lowercased()) else {
                await detector.cancelPendingStart(for: event)
                return
            }
            clearRecordingPrompts()
            await beginCapture(title: event.title, event: event, source: .autoStart)
        case .promptScheduledRecording(let event):
            guard !disconnectedCalendars.contains(event.accountEmail.lowercased()) else { return }
            Self.log.notice("Showing scheduled recording prompt")
            adHocPromptBundleId = nil
            scheduledPromptEvent = event
            meetingReminder.show(event, in: self)
        case .promptAdHocCall(let bundleId):
            Self.log.notice("Posting ad-hoc recording prompt")
            scheduledPromptEvent = nil
            SedaNotifications.post(beginAdHocPrompt(bundleId: bundleId))
        case .expireScheduledPrompt:
            guard let event = scheduledPromptEvent else { return }
            scheduledPromptEvent = nil
            meetingReminder.show(event, in: self, expired: true)
        case .clearPrompt:
            clearRecordingPrompts()
        case .stopRecording:
            Self.log.notice(
                "Auto-stop after \(self.config.hangupSilenceTimeoutSeconds) seconds without a detected call mic")
            await endCaptureAndProcess(processInBackground: true)
        }
    }

    /// `--demo-prompt`: shows the "Meeting starting" prompt (panel + popover) on demo data.
    public func showDemoMeetingPrompt(now: Date = Date()) async {
        guard isDemoMode else { return }
        await handleDetectorAction(.promptScheduledRecording(Self.demoLiveEvent(endingIn: 1800, now: now)))
    }

    private func clearRecordingPrompts() {
        adHocPromptBundleId = nil
        scheduledPromptEvent = nil
    }

    func refreshCalendarEvents() async {
        guard !config.googleAccounts.isEmpty else { return }
        let revision = UUID()
        calendarRefresh = revision
        let now = Date()
        do {
            let events = try await calendarService.fetchEvents(
                from: now.addingTimeInterval(-3600),
                to: now.addingTimeInterval(43_200),
                config: config
            )
            guard calendarRefresh == revision else { return }
            upcomingEvents = events
        } catch let err as GoogleOAuthError {
            guard calendarRefresh == revision else { return }
            if case .invalidGrant(let email) = err,
                let idx = config.googleAccounts.firstIndex(where: {
                    $0.email.caseInsensitiveCompare(email) == .orderedSame
                })
            {
                config.googleAccounts[idx].needsReauth = true
                saveConfig()
            }
            statusBannerMessage = err.localizedDescription
        } catch {
            // Keep prior cached events on transient offline errors
        }
    }

    private func replaceMeetingInList(_ updated: MeetingRecord) {
        if let idx = meetings.firstIndex(where: { $0.id == updated.id }) {
            meetings[idx] = updated
        } else {
            meetings.insert(updated, at: 0)
        }
    }

    private func configureNotificationsIfBundled() {
        SedaNotifications.currentAdHocPromptID = { [weak self] in self?.adHocPromptID }
        SedaNotifications.onRecordingPromptAnswered = { [weak self] answer in self?.handlePromptAnswer(answer) }
        SedaNotifications.configure()
    }

    func beginAdHocPrompt(bundleId: String) -> SedaNotifications.RequestBuilder {
        let prompt = AdHocPrompt(bundleId: bundleId)
        adHocPrompt = prompt
        return SedaNotifications.requestBuilder(
            identifier: "seda-adhoc",
            title: "Call detected",
            body: "Start recording this ad-hoc call in Seda? (\(bundleId))",
            categoryIdentifier: SedaNotifications.adHocCallCategory,
            eventId: prompt.id,
            stillRelevant: { [weak self] in self?.adHocPromptID == prompt.id }
        )
    }
}
