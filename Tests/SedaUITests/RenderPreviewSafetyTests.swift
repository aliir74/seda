import AppKit
import Foundation
import SedaCore
import SwiftUI
import Testing

@testable import SedaUI

@MainActor func isolatedMeetingState(
    in tmp: URL, store: MeetingStore, demo: Bool, secrets: InMemorySecretStore = InMemorySecretStore()
) -> AppState {
    let oauth = GoogleOAuthClient(secrets: secrets)
    return AppState(
        isDemoMode: demo,
        configManager: ConfigManager(configURL: tmp.appendingPathComponent("config.json")),
        secrets: secrets,
        store: store,
        audioEngine: RenderSafetyNoAudio(),
        oauthClient: oauth,
        calendarService: GoogleCalendarService(oauth: oauth, secrets: secrets),
        callMonitor: CallAudioMonitor(),
        detector: MeetingDetector(),
        pipeline: MeetingPipeline(store: store, sttProvider: RenderSafetyNoSTT(), llmProviderFactory: { _ in nil }),
        stagingDirectory: tmp.appendingPathComponent("staging"),
        autoBootstrap: false, recordingIndicator: NoopRecordingIndicator()
    )
}

/// `--render-preview` must never touch the real config or meetings (2026-12-10 incident).
@Suite("Render preview runs only on demo data")
struct RenderPreviewSafetyTests {

    @Test("--render-preview and --demo launch in demo mode; a plain launch does not")
    func launchFlags() {
        #expect(SedaLaunchMode.isDemo(arguments: ["SedaApp", "--render-preview", "/tmp/out"]))
        #expect(SedaLaunchMode.isDemo(arguments: ["SedaApp", "--demo-skip", "--render-preview", "/tmp/out"]))
        #expect(SedaLaunchMode.isDemo(arguments: ["SedaApp", "--demo"]))
        #expect(!SedaLaunchMode.isDemo(arguments: ["SedaApp"]))
        #expect(!SedaLaunchMode.isDemo(arguments: ["SedaApp", "--demo-skip"]))
    }

    @MainActor
    @Test("renderAll refuses a real AppState and leaves its meetings and folder untouched")
    func renderAllRefusesRealState() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("seda-render-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = MeetingStore(baseDirectory: tmp.appendingPathComponent("meetings"))
        let meeting = MeetingRecord(
            title: "Eng Daily",
            startedAt: Date(),
            status: .needsReview,
            speakerMappings: [
                SpeakerMapping(
                    speakerId: "ch1_speaker_2", displayName: "Speaker 3", confidence: 0, source: .deterministic)
            ]
        )
        try await store.save(meeting)
        let state = isolatedMeetingState(in: tmp, store: store, demo: false)
        let window = SedaLaunchMode.launchDemo(arguments: ["--demo", "--demo-record"], appState: state) { _, _ in
            Issue.record("Presented a real account as a demo")
        }
        #expect(window == nil)
        state.meetings = [meeting]
        let out = tmp.appendingPathComponent("out")

        #expect(!SedaSnapshotRenderer.renderAll(appState: state, to: out))
        #expect(!FileManager.default.fileExists(atPath: out.path))
        #expect(state.meetings.first?.speakerMappings.first?.displayName == "Speaker 3")
        #expect(state.isRecording == false)
    }
}

private struct RenderSafetyNoAudio: AudioCapturing {
    let isRecording = false
    func startRecording(to outputURL: URL) async throws {
        Issue.record("Demo attempted to start audio capture")
        throw AudioCaptureError.notRecording
    }
    func setPaused(_ paused: Bool) async { Issue.record("Demo attempted to pause audio capture") }
    func currentLevels() async -> AudioLevelSnapshot { AudioLevelSnapshot() }
    func stopRecording() async throws -> URL { throw AudioCaptureError.notRecording }
}

private struct RenderSafetyNoSTT: STTProvider {
    let engineName = "none"
    func transcribe(audioURL: URL, hints: TranscriptionHints) async throws -> TranscriptResult {
        TranscriptResult(engineName: engineName, utterances: [], durationSeconds: 0)
    }
}

extension RenderPreviewSafetyTests {
    @MainActor @Test("Invalid preview dimensions leave the last good image intact")
    func invalidPreviewSize() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try #require(SedaSnapshotRenderer.renderView(Color.blue, size: NSSize(width: 12, height: 8), to: url))
        let original = try Data(contentsOf: url)
        for dimension in [CGFloat.zero, -1, .nan, .infinity, -.infinity] {
            for size in [NSSize(width: dimension, height: 8), NSSize(width: 12, height: dimension)] {
                #expect(!SedaSnapshotRenderer.renderView(Color.red, size: size, to: url))
                #expect(try Data(contentsOf: url) == original)
            }
        }
    }

    @MainActor @Test("A preview cannot report success when an image path is a directory")
    func blockedPreviewOutput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let collision = root.appendingPathComponent("settings-light.png")
        try FileManager.default.createDirectory(at: collision, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(isDemoMode: true)
        let first = try #require(state.meetings.first)
        state.renameSpeaker(meetingId: first.id, speakerId: "ch1_speaker_2", newName: "Original speaker")
        let meetings = state.meetings
        let prompt = AppState.demoLiveEvent(endingIn: 60)
        let levels = AudioLevelSnapshot(micRMS: 0.3, systemRMS: 0.2, durationSeconds: 42)
        state.isRecording = true
        state.scheduledEndPassed = true
        state.scheduledPromptEvent = prompt
        state.activeMeetingTitle = "Original"
        state.levelSnapshot = levels
        #expect(!SedaSnapshotRenderer.renderAll(appState: state, to: root))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("review-light.png").path))
        #expect(state.meetings == meetings)
        #expect(state.isRecording)
        #expect(state.scheduledEndPassed)
        #expect(state.scheduledPromptEvent == prompt)
        #expect(state.activeMeetingTitle == "Original")
        #expect(state.levelSnapshot == levels)
        let swatch = Color.clear
        let size = NSSize(width: 8, height: 8)
        #expect(!SedaSnapshotRenderer.renderView(swatch, size: size, to: collision))
        #expect(SedaSnapshotRenderer.renderView(swatch, size: size, to: root.appendingPathComponent("single.png")))
        #expect(try collision.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
    }
}

extension RenderPreviewSafetyTests {
    @Test func previewRequiresAnOutputDirectory() {
        for args in [[], ["--render-preview"], ["--render-preview", ""], ["--render-preview", "--demo"]] {
            #expect(SedaLaunchMode.previewDirectory(arguments: args) == nil)
        }
        let url = SedaLaunchMode.previewDirectory(arguments: ["--demo", "--render-preview", "/tmp/Preview Images"])
        #expect(url?.path == "/tmp/Preview Images")
        #expect(url?.hasDirectoryPath == true)
    }

    @MainActor @Test func demoWindowStartsOffscreen() throws {
        _ = NSApplication.shared
        let state = AppState(isDemoMode: true)
        let window = SedaLaunchMode.demoWindow(appState: state)
        defer { window.contentViewController = nil }
        #expect(!window.isVisible)
        #expect(!window.isKeyWindow)
        #expect(window.title == "Seda")
        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(window.titleVisibility == .hidden)
        #expect(window.titlebarAppearsTransparent)
        #expect(window.isMovableByWindowBackground)
        #expect(!window.isReleasedWhenClosed)
        let view = try #require(window.contentViewController?.view)
        #expect(view.frame.size == NSSize(width: 960, height: 640))
    }
}

extension RenderPreviewSafetyTests {
    @MainActor @Test("Only interactive demo launches present a window")
    func noInteractiveDemo() {
        let demo = AppState(isDemoMode: true)
        for args in [[], ["--demo-record"], ["--demo-prompt"], ["--render-preview", "out", "--demo"]] {
            let window = SedaLaunchMode.launchDemo(arguments: args, appState: demo) { _, _ in
                Issue.record("Unexpected presentation")
            }
            #expect(window == nil)
        }
        let missing = SedaLaunchMode.launchDemo(arguments: ["--demo"], appState: nil) { _, _ in
            Issue.record("Presented without app state")
        }
        #expect(missing == nil)
    }

    @MainActor
    @Test(
        "Demo launch presents the same window twice before starting the requested simulation",
        arguments: ["", "--demo-record", "--demo-prompt"])
    func interactiveDemo(option: String) async throws {
        _ = NSApplication.shared
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let state = isolatedMeetingState(
            in: tmp, store: MeetingStore(baseDirectory: tmp.appendingPathComponent("store")), demo: true)
        let before = state.meetings
        var presentations: [NSWindow] = []
        var delayed: (@MainActor @Sendable () async -> Void)?
        let args = option.isEmpty ? ["--demo"] : ["--demo", option]
        let launched = SedaLaunchMode.launchDemo(
            arguments: args, appState: state, schedule: { delayed = $0 },
            present: { current, window in
                #expect(current === state)
                #expect(!current.isRecording)
                #expect(current.scheduledPromptEvent == nil)
                #expect(!window.isVisible)
                presentations.append(window)
            })
        let window = try #require(launched)
        defer {
            state.stopRecording()
            state.scheduledPromptEvent = nil
            window.contentViewController = nil
        }
        #expect(presentations.count == 1)
        let finish = try #require(delayed)
        await finish()
        #expect(presentations.count == 2)
        #expect(presentations.allSatisfy { $0 === window })
        #expect(!window.isVisible)
        #expect(state.isRecording == (option == "--demo-record"))
        #expect((state.scheduledPromptEvent != nil) == (option == "--demo-prompt"))
        if option == "--demo-record" {
            let recording = try #require(state.activeMeetingRecord)
            #expect(recording.calendarEvent?.eventId == "demo-live")
            #expect(state.meetings.first?.id == recording.id)
            #expect(Array(state.meetings.dropFirst()) == before)
        } else {
            #expect(state.meetings == before)
        }
        #expect(!FileManager.default.fileExists(atPath: tmp.path))
    }
}

extension RenderPreviewSafetyTests {
    @MainActor @Test(.timeLimit(.minutes(1)))
    func defaultSchedulerPresentsSameDemoWindowAgain() async throws {
        _ = NSApplication.shared
        let state = AppState(isDemoMode: true)
        let (stream, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        var presentations: [NSWindow] = []
        let launched = SedaLaunchMode.launchDemo(arguments: ["--demo"], appState: state) { _, window in
            presentations.append(window)
            if presentations.count == 2 { signal.yield() }
        }
        let window = try #require(launched)
        defer { window.contentViewController = nil }
        #expect(presentations.count == 1)
        for await _ in stream { break }
        #expect(presentations.count == 2)
        #expect(presentations.allSatisfy { $0 === window && !$0.isVisible })
        #expect(!state.isRecording)
    }
}

extension RenderPreviewSafetyTests {
    @Test func demoHostNameUsesFallbackOnlyWithoutALocalizedName() {
        #expect(SedaLaunchMode.demoHostName("Office Mac") == "Office Mac")
        #expect(SedaLaunchMode.demoHostName(nil) == ProcessInfo.processInfo.hostName)
    }

    @MainActor @Test func failedBitmapAllocationSkipsDrawing() {
        final class UnavailableBitmapView: NSView {
            override func bitmapImageRepForCachingDisplay(in rect: NSRect) -> NSBitmapImageRep? {
                nil
            }

            override func cacheDisplay(in rect: NSRect, to bitmapImageRep: NSBitmapImageRep) {
                Issue.record("Drawing requires a valid backing bitmap")
            }
        }
        let view = UnavailableBitmapView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
        #expect(SedaSnapshotRenderer.captureBitmap(of: view) == nil)
    }
}

extension RenderPreviewSafetyTests {
    @MainActor @Test("Demo edits cannot overwrite or delete saved secrets or blank a speaker name")
    func demoEditsStayIsolated() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let secrets = InMemorySecretStore(initial: [.googleClientSecret: "fixture"])
        let state = isolatedMeetingState(
            in: root, store: MeetingStore(baseDirectory: root), demo: true, secrets: secrets)
        for value in ["replacement", ""] {
            state.saveSecret(value, for: .googleClientSecret)
            #expect(try secrets.get(.googleClientSecret) == "fixture")
            #expect(state.loadSecret(.googleClientSecret).isEmpty)
        }
        let meeting = try #require(state.meetings.first { !$0.speakerMappings.isEmpty })
        let speaker = try #require(meeting.speakerMappings.first)
        state.renameSpeaker(meetingId: meeting.id, speakerId: speaker.speakerId, newName: "  \n\t")
        #expect(state.meetings.first { $0.id == meeting.id }?.speakerMappings == meeting.speakerMappings)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}

@MainActor private final class ApplicationSpy: WindowApplication {
    var windows: [NSWindow] = []
    var policies: [NSApplication.ActivationPolicy] = []
    var activations: [Bool] = []

    func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) -> Bool {
        policies.append(policy)
        return true
    }

    func activate(ignoringOtherApps flag: Bool) {
        activations.append(flag)
    }
}

@MainActor private final class DemoWindowSpy: NSWindow {
    var presented = false
    var calls: [String] = []
    override var isVisible: Bool { presented }
    override func makeKeyAndOrderFront(_ sender: Any?) { calls.append("key") }
    override func orderFrontRegardless() { calls.append("front") }
}

extension RenderPreviewSafetyTests {
    @MainActor @Test("Preview takes precedence over demo and a plain launch opens no extra window")
    func launchRouting() {
        let state = AppState(isDemoMode: true)
        let app = ApplicationSpy()
        state.windowApplication = app
        var outputs: [URL?] = []
        for args in [[], ["--demo", "--render-preview", "/tmp/fixture"], ["--render-preview"]] {
            let window = SedaLaunchMode.launch(arguments: args, appState: state) { current, output in
                #expect(current === state)
                outputs.append(output)
            }
            #expect(window == nil)
        }
        #expect(outputs.map { $0?.path } == ["/tmp/fixture", nil])
        #expect(app.activations.isEmpty)
    }

    @MainActor @Test("Demo presentation activates once and only visible titled normal windows keep Dock presence")
    func windowPolicy() {
        _ = NSApplication.shared
        let state = AppState(isDemoMode: true)
        let app = ApplicationSpy()
        state.windowApplication = app
        let window = DemoWindowSpy(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 80),
            styleMask: [.titled], backing: .buffered, defer: false)
        app.windows = [window]
        SedaLaunchMode.presentDemo(state, window)
        #expect(app.policies == [.regular])
        #expect(app.activations == [true])
        #expect(window.calls == ["key", "front"])
        #expect(!window.isKeyWindow)
        window.title = "Inspector"
        window.presented = true
        state.restoreAccessoryPolicyIfNoWindows()
        #expect(app.policies == [.regular])
        window.level = .floating
        state.restoreAccessoryPolicyIfNoWindows()
        window.level = .normal
        window.title = ""
        state.restoreAccessoryPolicyIfNoWindows()
        window.title = "Hidden"
        window.presented = false
        state.restoreAccessoryPolicyIfNoWindows()
        #expect(app.policies == [.regular, .accessory, .accessory, .accessory])
    }

    @MainActor @Test("A demo level tick cannot update a recording that disappeared before the task ran")
    func interruptedDemoLevels() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let state = isolatedMeetingState(in: root, store: MeetingStore(baseDirectory: root), demo: true)
        state.beginDemoRecording(title: "Fixture", event: nil)
        state.activeMeetingRecord = nil
        let before = state.levelSnapshot
        try await Task.sleep(for: .milliseconds(200))
        #expect(state.levelSnapshot == before)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}

extension RenderPreviewSafetyTests {
    @MainActor @Test("Preview reminder buttons cannot answer an active demo prompt")
    func previewReminderDoesNotRecord() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let state = isolatedMeetingState(in: root, store: MeetingStore(baseDirectory: root), demo: true)
        await state.showDemoMeetingPrompt()
        defer { state.scheduledPromptEvent = nil }
        let event = try #require(state.scheduledPromptEvent)
        let preview = SedaSnapshotRenderer.reminderPreview
        #expect(preview.title == event.title)
        preview.record()
        preview.dismiss()
        #expect(!state.isRecording)
        #expect(state.scheduledPromptEvent == event)
        #expect(state.meetingReminder.panel != nil)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
