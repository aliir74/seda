import AppKit
import Foundation
import Observation
import SedaCore
import UserNotifications

@MainActor
@Observable
final class AppState {
    var config: SedaConfig = SedaConfig()
    var meetings: [MeetingRecord] = []
    var selectedMeetingId: UUID?
    var upcomingEvents: [CalendarEventContext] = []

    var isRecording: Bool = false
    var activeMeetingTitle: String?
    var activeMeetingRecord: MeetingRecord?
    var levelSnapshot: AudioLevelSnapshot = AudioLevelSnapshot()
    var adHocPromptBundleId: String?
    var statusBannerMessage: String?

    let isDemoMode: Bool

    private let configManager: ConfigManager
    private let secrets: SecretStore
    private let store: MeetingStore
    private let audioEngine: AudioCaptureEngine
    private let oauthClient: GoogleOAuthClient
    private let calendarService: GoogleCalendarService
    private let callMonitor: CallAudioMonitor
    private let detector: MeetingDetector
    private let pipeline: MeetingPipeline

    private var monitorTask: Task<Void, Never>?
    private var calendarTask: Task<Void, Never>?

    init(isDemoMode: Bool = false) {
        self.isDemoMode = isDemoMode
        self.configManager = ConfigManager()
        let secrets = KeychainStore()
        self.secrets = secrets
        let store = MeetingStore()
        self.store = store
        self.audioEngine = AudioCaptureEngine()
        let oauth = GoogleOAuthClient(secrets: secrets)
        self.oauthClient = oauth
        self.calendarService = GoogleCalendarService(oauth: oauth, secrets: secrets)
        self.callMonitor = CallAudioMonitor()
        self.detector = MeetingDetector()

        let stt = ElevenLabsScribeClient(secrets: secrets)
        self.pipeline = MeetingPipeline(
            store: store,
            sttProvider: stt,
            llmProviderFactory: { cfg in
                try LLMProviderFactory.make(settings: cfg.llm, secrets: secrets)
            }
        )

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
                    GoogleAccountConfig(email: "aliirani74@gmail.com", displayName: "Personal")
                ]
            )
        } else {
            Task { await bootstrap() }
        }
    }

    var selectedMeeting: MeetingRecord? {
        guard let id = selectedMeetingId else { return meetings.first }
        return meetings.first { $0.id == id }
    }

    var nextUpcomingEvent: CalendarEventContext? {
        let now = Date()
        return upcomingEvents.first { $0.endDate > now }
    }

    func bootstrap() async {
        do {
            config = try await configManager.load()

            // Recover any interrupted recordings from crash-safe .seda-pcm journals
            let stagingDir = Self.stagingDirectory
            let recovered = await RecordingRecovery.recoverInterruptedRecordings(
                stagingDirectory: stagingDir,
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
        requestNotificationPermissionIfBundled()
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
                if let idx = config.googleAccounts.firstIndex(where: { $0.email.caseInsensitiveCompare(account.email) == .orderedSame }) {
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

    func disconnectGoogleAccount(_ account: GoogleAccountConfig) {
        config.googleAccounts.removeAll { $0.id == account.id }
        saveSecret("", for: .googleRefreshToken(accountEmail: account.email))
        saveConfig()
    }

    func startManualRecording(event: CalendarEventContext? = nil) {
        guard !isRecording else { return }
        let title = event?.title ?? "Ad-hoc Meeting"
        Task {
            await detector.manualStart(title: title, event: event)
            await beginCapture(title: title, event: event)
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        Task {
            await detector.manualStop()
            await endCaptureAndProcess()
        }
    }

    func acceptAdHocPrompt() {
        adHocPromptBundleId = nil
        Task {
            await detector.acceptAdHocRecording(title: "Ad-hoc Meeting")
            await beginCapture(title: "Ad-hoc Meeting", event: nil)
        }
    }

    func dismissAdHocPrompt() {
        adHocPromptBundleId = nil
        Task {
            await detector.dismissAdHocPrompt(now: Date())
        }
    }

    func renameSpeaker(meetingId: UUID, speakerId: String, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isDemoMode {
            if let idx = meetings.firstIndex(where: { $0.id == meetingId }) {
                if let spkIdx = meetings[idx].speakerMappings.firstIndex(where: { $0.speakerId == speakerId }) {
                    meetings[idx].speakerMappings[spkIdx].displayName = trimmed
                    meetings[idx].speakerMappings[spkIdx].confidence = 1.0
                    meetings[idx].speakerMappings[spkIdx].source = .manual
                    meetings[idx].speakerMappings[spkIdx].reason = nil
                }
                if meetings[idx].status == .needsReview && meetings[idx].unconfirmedSpeakerCount == 0 {
                    meetings[idx].status = .synced
                }
            }
            return
        }

        let cfg = config
        Task {
            do {
                if let updated = try await pipeline.renameSpeaker(meetingId: meetingId, speakerId: speakerId, newName: trimmed, config: cfg) {
                    replaceMeetingInList(updated)
                }
            } catch {
                statusBannerMessage = "Rename failed: \(error.localizedDescription)"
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
            } catch {
                statusBannerMessage = "Re-transcribe failed: \(error.localizedDescription)"
            }
        }
    }

    func openInObsidian(_ meeting: MeetingRecord) {
        guard let mdPath = meeting.markdownPath else { return }
        // Strictly percent-encode `/`, spaces, and Persian characters for `obsidian://open?path=...`
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        if let encoded = mdPath.addingPercentEncoding(withAllowedCharacters: allowed),
           let url = URL(string: "obsidian://open?path=\(encoded)"),
           NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            NSWorkspace.shared.open(url)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: mdPath)])
    }

    func activateAppForWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func restoreAccessoryPolicyIfNoWindows() {
        let visibleTitled = NSApp.windows.filter { $0.isVisible && !$0.title.isEmpty && $0.level == .normal }
        if visibleTitled.isEmpty {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private static var stagingDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("Seda/staging", isDirectory: true)
    }

    private func beginCapture(title: String, event: CalendarEventContext?) async {
        let stagingDir = Self.stagingDirectory
        var record = MeetingRecord(title: title, startedAt: Date(), status: .recording, calendarEvent: event)
        let tempAudioURL = stagingDir.appendingPathComponent("\(record.id.uuidString).m4a")
        record.audioPath = tempAudioURL.path

        do {
            // Persist the .recording metadata to disk immediately so crash recovery knows its title & calendar
            try? await store.save(record)
            try await audioEngine.startRecording(to: tempAudioURL, voiceProcessingEnabled: config.voiceProcessingEnabled)
            isRecording = true
            activeMeetingTitle = title
            activeMeetingRecord = record
            meetings.insert(record, at: 0)
            selectedMeetingId = record.id
        } catch {
            statusBannerMessage = "Recording failed: \(error.localizedDescription)"
            await detector.manualStop()
        }
    }

    private func endCaptureAndProcess() async {
        guard var record = activeMeetingRecord else { return }
        isRecording = false
        activeMeetingTitle = nil
        activeMeetingRecord = nil

        do {
            let audioURL = try await audioEngine.stopRecording()
            record.endedAt = Date()
            record.durationSeconds = record.endedAt!.timeIntervalSince(record.startedAt)
            record.status = .transcribing
            replaceMeetingInList(record)

            let processed = try await pipeline.processCompletedRecording(
                meeting: record,
                recordedAudioURL: audioURL,
                config: config
            )
            replaceMeetingInList(processed)
        } catch {
            record.status = .failed
            record.lastError = error.localizedDescription
            replaceMeetingInList(record)
            statusBannerMessage = "Transcription failed: \(error.localizedDescription)"
        }
    }

    private func startBackgroundLoops() {
        calendarTask?.cancel()
        calendarTask = Task {
            while !Task.isCancelled {
                await refreshCalendarEvents()
                try? await Task.sleep(nanoseconds: 120_000_000_000) // 2 minutes
            }
        }

        monitorTask?.cancel()
        monitorTask = Task {
            while !Task.isCancelled {
                if isRecording {
                    levelSnapshot = await audioEngine.currentLevels()
                }
                let activeProcs = callMonitor.activeCallProcesses()
                let actions = await detector.tick(
                    now: Date(),
                    activeProcesses: activeProcs,
                    calendarEvents: upcomingEvents,
                    config: config
                )
                for action in actions {
                    switch action {
                    case .startScheduledRecording(let event):
                        await beginCapture(title: event.title, event: event)
                    case .promptAdHocCall(let bundleId):
                        adHocPromptBundleId = bundleId
                        postAdHocNotificationIfBundled(bundleId: bundleId)
                    case .stopRecording:
                        await endCaptureAndProcess()
                    }
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second
            }
        }
    }

    private func refreshCalendarEvents() async {
        guard !config.googleAccounts.isEmpty else { return }
        let now = Date()
        do {
            upcomingEvents = try await calendarService.fetchEvents(
                from: now.addingTimeInterval(-3600),
                to: now.addingTimeInterval(43_200),
                config: config
            )
        } catch let err as GoogleOAuthError {
            if case .invalidGrant(let email) = err,
               let idx = config.googleAccounts.firstIndex(where: { $0.email.caseInsensitiveCompare(email) == .orderedSame }) {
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

    private var isRunningInsideAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    private func requestNotificationPermissionIfBundled() {
        guard isRunningInsideAppBundle else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func postAdHocNotificationIfBundled(bundleId: String) {
        guard isRunningInsideAppBundle else { return }
        let content = UNMutableNotificationContent()
        content.title = "Call detected"
        content.body = "Start recording this ad-hoc call in Seda? (\(bundleId))"
        let request = UNNotificationRequest(identifier: "seda-adhoc-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
