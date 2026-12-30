import AppKit
import Testing

@testable import SedaUI

// Requires Screen Recording access and ffmpeg. Window frames stay correct even
// when SwiftUI slides the controls offscreen, so check rendered pixels too.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SEDA_TEST_PANEL_VIDEO"] == "1"))
@MainActor
func recordingControlsStayVisibleAcrossPulses() async throws {
    _ = NSApplication.shared
    let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
    let controller = RecordingIndicatorController(postsNotifications: false, defaults: defaults)
    let state = AppState(isDemoMode: true)
    state.activeMeetingTitle = "Design sync"
    controller.recordingDidStart(appState: state, title: "Design sync")
    defer { controller.recordingDidStop() }
    let window = try #require(controller.mover.panel)
    let expanded = window.frame.size

    for compact in [true, false] {
        try await Task.sleep(for: .milliseconds(300))
        // Calling mover.onClick directly bypasses SwiftUI's gesture transaction.
        let point = NSPoint(x: 20, y: window.frame.height - 21)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect((window.frame.width < expanded.width) == compact)

        let movie = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: movie) }
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l\(window.windowNumber)", "-V3", movie.path]
        try capture.run()
        while capture.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        try #require(capture.terminationStatus == 0)

        // Sample the controls away from the pulsing dot. Allow compression noise.
        let diff = Process()
        let pipe = Pipe()
        diff.standardOutput = pipe
        diff.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        diff.arguments = [
            "ffmpeg", "-loglevel", "error", "-i", movie.path, "-vf",
            "fps=10,crop=iw/4:ih/3:iw*0.6:ih*0.55,tblend=all_mode=difference,signalstats,metadata=print:key=lavfi.signalstats.YAVG:file=-",
            "-f", "null", "-",
        ]
        try diff.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        diff.waitUntilExit()
        try #require(diff.terminationStatus == 0)
        let changes = String(decoding: data, as: UTF8.self).split(separator: "\n")
            .filter { $0.hasPrefix("lavfi.signalstats.YAVG=") }
            .compactMap { Double($0.dropFirst("lavfi.signalstats.YAVG=".count)) }
        try #require(changes.count >= 20)
        let peak = try #require(changes.max())
        #expect(peak < 10)
    }
}
