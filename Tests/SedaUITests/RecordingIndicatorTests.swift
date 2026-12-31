import AppKit
import Foundation
import SedaCore
import SwiftUI
import Testing

@testable import SedaUI

@MainActor
private final class SpyIndicator: RecordingIndicatorPresenting {
    var startedTitles: [String] = []
    var stopCount = 0
    var meetingOverTitles: [String] = []
    func recordingDidStart(appState: AppState, title: String) { startedTitles.append(title) }
    func meetingDidReachScheduledEnd(appState: AppState, title: String, endedAt: Date) {
        meetingOverTitles.append(title)
    }
    func recordingDidStop() { stopCount += 1 }
}

private actor ToggleAudioCapture: AudioCapturing {
    let failStart: Bool
    private var url: URL?
    var isRecording: Bool { url != nil }
    init(failStart: Bool) { self.failStart = failStart }

    func startRecording(to outputURL: URL) async throws {
        if failStart { throw AudioCaptureError.engineAlreadyRunning }
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("m4a".utf8).write(to: outputURL)
        url = outputURL
    }

    func setPaused(_ paused: Bool) {}
    func currentLevels() async -> AudioLevelSnapshot {
        AudioLevelSnapshot(micRMS: 0.15, systemRMS: 0.05, durationSeconds: 3)
    }

    func stopRecording() async throws -> URL {
        guard let url else { throw AudioCaptureError.notRecording }
        self.url = nil
        return url
    }
}

private struct FailingSTT: STTProvider {
    let engineName = "fail"
    func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult {
        throw AudioCaptureError.notRecording
    }
}

@Suite("Recording indicator: banner + floating panel")
struct RecordingIndicatorTests {
    // Rendering tests can hold the main actor past a fixed sleep. Give the
    // polling task a chance to publish its first sample before asserting.
    @MainActor
    private func waitForMicSample(_ state: AppState) async throws {
        for _ in 0..<100 {
            if state.levelSnapshot.micRMS > 0 { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    private func makeState(tmp: URL, failStart: Bool, spy: SpyIndicator) -> AppState {
        let secrets = InMemorySecretStore()
        let store = MeetingStore(baseDirectory: tmp.appendingPathComponent("store"))
        let oauth = GoogleOAuthClient(secrets: secrets)
        return AppState(
            isDemoMode: false,
            configManager: ConfigManager(configURL: tmp.appendingPathComponent("config.json")),
            secrets: secrets,
            store: store,
            audioEngine: ToggleAudioCapture(failStart: failStart),
            oauthClient: oauth,
            calendarService: GoogleCalendarService(oauth: oauth, secrets: secrets),
            callMonitor: CallAudioMonitor(),
            detector: MeetingDetector(),
            pipeline: MeetingPipeline(store: store, sttProvider: FailingSTT(), llmProviderFactory: { _ in nil }),
            stagingDirectory: tmp.appendingPathComponent("staging"),
            autoBootstrap: false,
            recordingIndicator: spy
        )
    }

    // Older SDKs do not mark UNNotificationRequest as Sendable. Read it where it was created.
    private static func bannerBody(
        identifier: String, title: String, recordingID: UUID? = nil,
        stillRelevant: @escaping @MainActor @Sendable () -> Bool
    ) async -> String? {
        let request = await SedaNotifications.makeRequest(
            identifier: identifier, title: title, body: "Standup",
            recordingId: recordingID?.uuidString, authorized: true, stillRelevant: stillRelevant)
        return request?.content.body
    }

    @MainActor
    @Test("Delayed notification permission cannot release a previous meeting's banner")
    func delayedBannerBelongsToOneRecording() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let state = makeState(tmp: tmp, failStart: false, spy: SpyIndicator())
        let idle = RecordingIndicatorController.recordingIsCurrent(state)
        await state.beginCapture(title: "Standup", event: nil)
        let firstID = try #require(state.activeMeetingRecord?.id)
        let first = RecordingIndicatorController.recordingIsCurrent(state)
        await state.togglePause()
        #expect(state.isPaused)
        #expect(first())
        await state.togglePause()
        #expect(!state.isPaused)
        await state.endCaptureAndProcess()
        #expect(!first())

        // Same title, different recording. Only its own pending banner is relevant.
        await state.beginCapture(title: "Standup", event: nil)
        let secondID = try #require(state.activeMeetingRecord?.id)
        #expect(firstID != secondID)
        #expect(!idle())
        #expect(!first())
        let stale = await Self.bannerBody(
            identifier: "seda-meeting-over", title: "Meeting is over", recordingID: firstID, stillRelevant: first)
        #expect(stale == nil)
        let second = RecordingIndicatorController.recordingIsCurrent(state)
        let current = await Self.bannerBody(
            identifier: "seda-recording-started", title: "Recording started", stillRelevant: second)
        #expect(current == "Standup")
        await state.endCaptureAndProcess()
        #expect(!second())
    }

    @MainActor
    @Test("Capture start shows the indicator, stop hides it, live levels poll while recording")
    func startAndStopDriveIndicator() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let spy = SpyIndicator()
        let state = makeState(tmp: tmp, failStart: false, spy: spy)

        await state.handleDetectorAction(.promptScheduledRecording(AppState.demoLiveEvent(endingIn: 1200)))
        await state.beginCapture(title: "1-1 Reza", event: nil)
        #expect(state.scheduledPromptEvent == nil)
        #expect(state.meetingReminder.panel == nil)
        #expect(spy.startedTitles == ["1-1 Reza"])
        #expect(state.captureStartedAt != nil)
        #expect(spy.stopCount == 0)

        try await waitForMicSample(state)
        #expect(state.levelSnapshot.micRMS == 0.15)

        // A stop pinned to another recording id is a no-op (stale stop must not end this one).
        await state.endCaptureAndProcess(expectedRecordingId: UUID())
        #expect(state.isRecording)
        #expect(spy.stopCount == 0)

        await state.endCaptureAndProcess()
        #expect(spy.stopCount == 1)
        #expect(!state.isRecording)
        #expect(!state.isPaused)
        #expect(state.captureStartedAt == nil)
        #expect(state.levelSnapshot == AudioLevelSnapshot())
    }

    @MainActor
    @Test("Meeting-over suggestion fires once when the event's end passes, never for ad-hoc")
    func meetingOverFiresOnce() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let spy = SpyIndicator()
        let state = makeState(tmp: tmp, failStart: false, spy: spy)

        // Explicit clock values: the main actor is shared with heavy render tests, so wall-clock windows flake.
        let event = AppState.demoLiveEvent(endingIn: 3600)
        await state.beginCapture(title: event.title, event: event)
        state.checkScheduledEnd(now: event.endDate.addingTimeInterval(-1))
        #expect(!state.scheduledEndPassed)
        state.checkScheduledEnd(now: event.endDate.addingTimeInterval(1))
        #expect(state.scheduledEndPassed)
        #expect(spy.meetingOverTitles == ["Design Review"])
        state.checkScheduledEnd(now: event.endDate.addingTimeInterval(60))
        #expect(spy.meetingOverTitles.count == 1)
        await state.endCaptureAndProcess()
        #expect(!state.scheduledEndPassed)

        await state.beginCapture(title: "Ad-hoc", event: nil)
        state.checkScheduledEnd(now: Date().addingTimeInterval(86_400))
        #expect(spy.meetingOverTitles.count == 1)
        await state.endCaptureAndProcess()

        // Auto-started inside the grace window after the scheduled end: never "over" from second one.
        await state.beginCapture(title: "Late", event: AppState.demoLiveEvent(endingIn: -60))
        state.checkScheduledEnd(now: Date().addingTimeInterval(5))
        #expect(!state.scheduledEndPassed)
        #expect(spy.meetingOverTitles.count == 1)
        await state.endCaptureAndProcess()
    }

    @MainActor
    @Test("Stop action on the meeting-over banner stops recording exactly once")
    func stopActionRoutesToHandler() throws {
        try #require(!SedaNotifications.isRunningInsideAppBundle)
        let previous = SedaNotifications.onStopRecordingRequested
        defer { SedaNotifications.onStopRecordingRequested = previous }
        var received: [String] = []
        SedaNotifications.onStopRecordingRequested = { received.append($0) }
        SedaNotifications.handleResponse(
            actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier", recordingId: "r1")
        SedaNotifications.handleResponse(actionIdentifier: SedaNotifications.stopRecordingAction, recordingId: nil)
        #expect(received.isEmpty)
        SedaNotifications.handleResponse(actionIdentifier: SedaNotifications.stopRecordingAction, recordingId: "r1")
        #expect(received == ["r1"])
        SedaNotifications.onStopRecordingRequested = nil

        // A stale banner for recording A must not stop recording B.
        let demo = AppState(isDemoMode: true)
        demo.startManualRecording(event: nil)
        defer { if demo.isRecording { demo.stopRecording() } }
        // Outside an app bundle the real handler is installed, but posting is disabled.
        let controller = RecordingIndicatorController(postsNotifications: true)
        controller.meetingDidReachScheduledEnd(appState: demo, title: "Demo", endedAt: Date())
        SedaNotifications.handleResponse(
            actionIdentifier: SedaNotifications.stopRecordingAction, recordingId: UUID().uuidString)
        #expect(demo.isRecording)
        let current = try #require(demo.activeMeetingRecord?.id.uuidString)
        SedaNotifications.handleResponse(actionIdentifier: SedaNotifications.stopRecordingAction, recordingId: current)
        #expect(!demo.isRecording)
        #expect(
            RecordingIndicatorController.meetingOverBody(title: "1-1 Reza", endedAt: Date()).hasPrefix(
                "1-1 Reza was scheduled to end at "))
    }

    @MainActor
    @Test("Auto-stop returns to call detection before the previous transcription finishes")
    func backToBackCalls() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let state = makeState(tmp: tmp, failStart: false, spy: SpyIndicator())
        let now = Date()
        let event = AppState.demoLiveEvent(endingIn: 1200, now: now)
        state.upcomingEvents = [event]
        state.config.scheduledMeetingStart = .autoStart
        let active = [ActiveCallProcess(pid: 42, bundleId: "com.ardia.browser.helper")]
        await state.pollCalls(now: now, activeProcesses: active)
        #expect(state.isRecording)
        await state.pollCalls(now: now.addingTimeInterval(1), activeProcesses: [])
        await state.pollCalls(now: now.addingTimeInterval(21), activeProcesses: [])
        #expect(!state.isRecording)
        #expect(state.meetings.first?.status == .transcribing)
        state.config.scheduledMeetingStart = .ask
        await state.pollCalls(now: now.addingTimeInterval(22), activeProcesses: active)
        #expect(state.scheduledPromptEvent == event)
        #expect(state.meetingReminder.panel != nil)
        for _ in 0..<100 {
            if state.meetings.first?.status == .failed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(state.meetings.first?.status == .failed)  // FailingSTT finished independently.
        #expect(state.scheduledPromptEvent == event)
    }

    @MainActor
    @Test("Two starts in one UI turn create only one recording and one journal record")
    func doubleStart() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let spy = SpyIndicator()
        let state = makeState(tmp: tmp, failStart: false, spy: spy)
        async let first: Void = state.beginCapture(title: "Sync", event: nil)
        async let second: Void = state.beginCapture(title: "Sync", event: nil)
        _ = await (first, second)
        #expect(spy.startedTitles == ["Sync"])
        let store = MeetingStore(baseDirectory: tmp.appendingPathComponent("store"))
        #expect(try await store.listAll().count == 1)
        await state.endCaptureAndProcess()
    }

    @MainActor
    @Test("Failed capture start never shows the indicator")
    func failedStartShowsNothing() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let spy = SpyIndicator()
        let state = makeState(tmp: tmp, failStart: true, spy: spy)

        await state.beginCapture(title: "Broken", event: nil)
        #expect(spy.startedTitles.isEmpty)
        #expect(!state.isRecording)
        #expect(state.statusBannerMessage?.contains("Recording failed") == true)
        let store = MeetingStore(baseDirectory: tmp.appendingPathComponent("store"))
        #expect(try await store.listAll().first?.status == .failed)
    }

    @MainActor
    @Test("Demo recording simulates levels and finishes as synced")
    func demoRecordingLifecycle() async throws {
        let state = AppState(isDemoMode: true)
        let before = state.meetings.count
        state.startManualRecording(event: nil)
        #expect(state.isRecording)
        #expect(state.captureStartedAt != nil)
        #expect(state.activeMeetingTitle == "Ad-hoc Meeting")
        try await waitForMicSample(state)
        #expect(state.levelSnapshot.micRMS > 0)
        await state.togglePause()
        #expect(state.isPaused)
        await state.togglePause()
        #expect(!state.isPaused)
        await state.togglePause()

        state.stopRecording()
        #expect(!state.isRecording)
        #expect(state.captureStartedAt == nil)
        #expect(state.meetings.count == before + 1)
        #expect(state.meetings.first?.status == .synced)
        state.endDemoRecording()  // no-op when idle

        // Wiring: the polling loop flips it by itself once the end passes.
        state.startManualRecording(event: AppState.demoLiveEvent(endingIn: 0.2))
        let deadline = Date().addingTimeInterval(8)
        while !state.scheduledEndPassed, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(state.scheduledEndPassed)
        state.stopRecording()
        #expect(!state.scheduledEndPassed)
    }

    @MainActor
    @Test("Command-line runs never request system notification permission")
    func unbundledAuthorization() async throws {
        try #require(!SedaNotifications.isRunningInsideAppBundle)
        let authorized = await SedaNotifications.requestAuthorization()
        #expect(!authorized)
    }

    @MainActor
    @Test("Floating panel is a non-activating, all-spaces, always-on-top pill")
    func panelControllerShowsAndHides() throws {
        try #require(!SedaNotifications.isRunningInsideAppBundle)
        let panel = RecordingIndicatorController.makePanel()
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(!panel.hidesOnDeactivate)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.level == .statusBar)
        #expect(!panel.canHide)
        #expect(panel.worksWhenModal)

        let suite = "seda-panel-lifecycle-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = RecordingIndicatorController(postsNotifications: true, defaults: defaults)
        let previous = SedaNotifications.onStopRecordingRequested
        defer {
            controller.recordingDidStop()
            SedaNotifications.onStopRecordingRequested = previous
        }
        controller.mover.drag(to: .zero)
        controller.mover.endDrag()
        #expect(controller.savedAnchor == nil)
        #expect(!controller.isPanelVisible)
        #expect(!controller.installedContentAcceptsFirstMouse)
        #expect(controller.panelFrame == .zero)
        let state = AppState(isDemoMode: true)
        state.activeMeetingTitle = "Panel"
        controller.recordingDidStart(appState: state, title: "Panel")
        #expect(controller.isPanelVisible)
        #expect(controller.installedContentAcceptsFirstMouse)
        let before = controller.panelFrame
        let oldMover = controller.mover
        let oldClick = try #require(controller.mover.onClick)
        let oldDrop = try #require(controller.mover.onDragEnded)
        controller.mover.onClick?()
        #expect(controller.panelFrame.width < before.width)
        #expect(controller.panelFrame.height > controller.panelFrame.width)
        if let screen = controller.mover.panel?.screen {
            let visible = screen.visibleFrame
            let edge = controller.mover.dockLeft ? controller.panelFrame.minX : controller.panelFrame.maxX
            #expect(abs(edge - (controller.mover.dockLeft ? visible.minX : visible.maxX)) < 1)
        }
        controller.mover.onClick?()
        #expect(controller.panelFrame == before)
        state.scheduledEndPassed = true
        controller.meetingDidReachScheduledEnd(appState: state, title: "Panel", endedAt: Date())
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        let after = controller.panelFrame
        #expect(after.width > before.width)
        #expect(abs(after.maxX - before.maxX) < 0.5)  // grows leftward, right edge stays put
        #expect(abs(after.maxY - before.maxY) < 0.5)

        let screen = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let clamped = RecordingIndicatorController.refitFrame(
            old: NSRect(x: 1300, y: 900, width: 250, height: 46), newSize: NSSize(width: 300, height: 46),
            visible: screen)
        #expect(clamped.maxX <= screen.maxX)
        #expect(clamped.maxY <= screen.maxY)
        #expect(
            RecordingIndicatorController.refitFrame(
                old: NSRect(x: 10, y: 10, width: 100, height: 40), newSize: NSSize(width: 120, height: 40), visible: nil
            ).maxX == 110)
        controller.recordingDidStop()
        #expect(!controller.isPanelVisible)
        #expect(!controller.hasPanelContent)

        oldClick()
        oldDrop(.zero)
        #expect(!controller.hasPanelContent)
        #expect(controller.savedAnchor == nil)

        // A recording stopped while docked must reopen expanded on the next start.
        controller.recordingDidStart(appState: state, title: "Panel")
        let restarted = controller.panelFrame
        #expect(oldMover.panel == nil)
        oldMover.drag(to: .zero)
        oldMover.drag(to: NSPoint(x: 30, y: 40))
        oldMover.endDrag()
        oldClick()
        oldDrop(.zero)
        #expect(controller.panelFrame == restarted)
        #expect(controller.savedAnchor == nil)
        controller.mover.onClick?()
        #expect(controller.panelFrame.width < before.width)
        controller.recordingDidStop()
        state.scheduledEndPassed = false
        controller.recordingDidStart(appState: state, title: "Panel")
        #expect(controller.panelFrame.size == before.size)
        #expect(controller.installedContentAcceptsFirstMouse)
        controller.mover.onClick?()
        #expect(controller.panelFrame.width < before.width)
        controller.recordingDidStop()

        let noop = NoopRecordingIndicator()
        noop.recordingDidStart(appState: state, title: "x")
        noop.meetingDidReachScheduledEnd(appState: state, title: "x", endedAt: Date())
        noop.recordingDidStop()
        SedaNotifications.post(identifier: "t", title: "t", body: "t")  // no-op outside .app
        SedaNotifications.configure()
    }

    @MainActor
    @Test("Dragging the pill moves the panel, and the next recording opens where it was dropped")
    func dragMovesAndRemembersPanel() throws {
        let suite = "seda-panel-drag-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(isDemoMode: true)

        let controller = RecordingIndicatorController(postsNotifications: false, defaults: defaults)
        controller.recordingDidStart(appState: state, title: "Drag")
        let start = controller.panelFrame
        controller.mover.drag(to: NSPoint(x: 500, y: 500))  // first event only records the grab point
        #expect(controller.panelFrame.origin == start.origin)
        controller.mover.drag(to: NSPoint(x: 380, y: 440))
        #expect(controller.panelFrame.origin == NSPoint(x: start.minX - 120, y: start.minY - 60))
        controller.mover.endDrag()
        let dropped = controller.panelFrame
        #expect(controller.savedAnchor == NSPoint(x: dropped.maxX, y: dropped.maxY))
        controller.mover.endDrag()  // a stray end with no drag changes nothing
        controller.recordingDidStop()

        let next = RecordingIndicatorController(postsNotifications: false, defaults: defaults)
        next.recordingDidStart(appState: state, title: "Again")
        #expect(abs(next.panelFrame.maxX - dropped.maxX) < 0.5)
        #expect(abs(next.panelFrame.maxY - dropped.maxY) < 0.5)
        next.mover.onClick?()
        let visible = try #require(next.mover.panel?.screen?.visibleFrame)
        #expect(next.panelFrame.maxX == visible.maxX)
        next.mover.drag(to: .zero)
        next.mover.drag(to: NSPoint(x: visible.minX + 50 - next.panelFrame.minX, y: 0))
        next.mover.endDrag()
        #expect(next.mover.dockLeft)
        #expect(next.panelFrame.minX == visible.minX)
        next.mover.onClick?()
        next.mover.onClick?()
        #expect(next.panelFrame.minX == visible.minX)
        next.recordingDidStop()

        let size = NSSize(width: 300, height: 46)
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 944)
        #expect(RecordingIndicatorController.restoredOrigin(for: size, savedTopRight: nil, screens: [screen]) == nil)
        // Display unplugged: no screen holds the corner, fall back to the default.
        #expect(
            RecordingIndicatorController.restoredOrigin(
                for: size, savedTopRight: NSPoint(x: 3000, y: 500), screens: [screen]) == nil)
        #expect(
            RecordingIndicatorController.restoredOrigin(
                for: size, savedTopRight: NSPoint(x: 800, y: 600), screens: [screen]) == NSPoint(x: 500, y: 554))
        // Dropped flush on the top-right edge, or hanging off the left: stays fully on screen.
        #expect(
            RecordingIndicatorController.restoredOrigin(
                for: size, savedTopRight: NSPoint(x: 1512, y: 944), screens: [screen]) == NSPoint(x: 1212, y: 898))
        #expect(
            RecordingIndicatorController.restoredOrigin(
                for: size, savedTopRight: NSPoint(x: 100, y: 600), screens: [screen])?.x == 0)
    }

    @MainActor
    @Test("Panel origin, timer format, and level meter math")
    func helpers() {
        let origin = RecordingIndicatorController.defaultOrigin(for: NSSize(width: 300, height: 40), on: nil)
        #expect(origin == NSPoint(x: 1440 - 300 - 16, y: 900 - 40 - 16))
        #expect(RecordingPanelView.formatElapsed(-3) == "00:00")
        #expect(RecordingPanelView.formatElapsed(862) == "14:22")
        #expect(RecordingPanelView.formatElapsed(3725) == "1:02:05")
        #expect(LevelMeter.litBars(for: 0) == 0)
        #expect(LevelMeter.litBars(for: 0.04) == 1)
        #expect(LevelMeter.litBars(for: 0.5) == 5)

        let state = AppState(isDemoMode: true)
        state.isRecording = true
        state.levelSnapshot = AudioLevelSnapshot(micRMS: 0.2, systemRMS: 0.1, durationSeconds: 40)
        state.captureStartedAt = Date().addingTimeInterval(-75)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("panel-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmp) }
        SedaSnapshotRenderer.renderView(
            RecordingPanelView(appState: state), size: NSSize(width: 320, height: 60), to: tmp)
        #expect(FileManager.default.fileExists(atPath: tmp.path))
    }
}

@MainActor @Test("Queued recording controls cannot pause or stop the next session", .timeLimit(.minutes(1)))
func recordingControlsFollowDisplayedSession() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let state = isolatedMeetingState(in: root, store: MeetingStore(baseDirectory: root), demo: true)
    defer { state.stopRecording() }
    let idle = RecordingControls(state)
    state.startManualRecording()
    let first = RecordingControls(state)
    let pending = first.requestPauseChange()
    // No suspension until after the replacement recording starts.
    state.stopRecording()
    state.startManualRecording()
    let replacement = try #require(state.activeMeetingRecord?.id)
    await pending.value
    #expect(!state.isPaused)
    first.stop()
    idle.stop()
    await idle.requestPauseChange().value
    #expect(state.activeMeetingRecord?.id == replacement)
    #expect(!state.isPaused)

    let playing = RecordingControls(state)
    let (changes, signal) = AsyncStream<Void>.makeStream()
    defer { signal.finish() }
    withObservationTracking {
        _ = state.isPaused
    } onChange: {
        signal.yield()
    }
    playing.pauseOrResume()
    for await _ in changes { break }
    #expect(state.isPaused)
    await playing.requestPauseChange().value
    #expect(state.isPaused)
    let paused = RecordingControls(state)
    await paused.requestPauseChange().value
    #expect(!state.isPaused)
    playing.stop()
    #expect(!state.isRecording)
    #expect(state.activeMeetingRecord == nil)
}
