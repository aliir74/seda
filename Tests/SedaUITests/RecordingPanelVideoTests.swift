import AppKit
import SwiftUI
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
        try await sendTestGesture(in: window, from: point)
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

@MainActor
func sendTestGesture(in window: NSWindow, from start: NSPoint, to end: NSPoint? = nil) async throws {
    // AppKit pairs the down and up by event number. Give each gesture its own sequence.
    let number = Int(ProcessInfo.processInfo.systemUptime * 1_000_000)
    func send(_ type: NSEvent.EventType, at point: NSPoint) throws {
        let event = try #require(
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: 1, pressure: 1
            ))
        window.sendEvent(event)
    }
    try send(.leftMouseDown, at: start)
    if let end {
        // A single jump immediately followed by mouse-up registered as a tap on macOS 15.
        // Deliver motion across several run-loop turns, including movement past the drag threshold.
        for step in 1...6 {
            try await Task.sleep(for: .milliseconds(16))
            let t = CGFloat(step) / 6
            try send(
                .leftMouseDragged,
                at: NSPoint(
                    x: start.x + (end.x - start.x) * t,
                    y: start.y + (end.y - start.y) * t))
        }
        try await Task.sleep(for: .milliseconds(16))
    }
    try send(.leftMouseUp, at: end ?? start)
}

@MainActor
func gestureWindow<V: View>(_ view: V, size: NSSize) -> NSWindow {
    _ = NSApplication.shared
    let window = RecordingIndicatorController.makePanel()
    let host = FirstClickHostingView(rootView: view)
    host.sizingOptions = []
    window.setContentSize(size)
    window.contentView = host
    // SwiftUI accepts gestures only in an ordered window. Keep it invisible and click-through.
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.orderBack(nil)
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    return window
}

@MainActor @Test("A tap toggles the pill, but a drag only commits the panel position")
func panelGestures() async throws {
    let state = AppState(isDemoMode: true)
    let mover = PanelDragMover()
    let view = RecordingPanelView(appState: state, animatesPulse: false, mover: mover, compact: true)
    let window = gestureWindow(view, size: NSSize(width: 40, height: 72))
    defer {
        window.orderOut(nil)
        window.contentView = nil
    }
    mover.panel = window
    var clicks = 0
    var drops: [NSRect] = []
    mover.onClick = { clicks += 1 }
    mover.onDragEnded = { drops.append($0) }
    try await Task.sleep(for: .milliseconds(100))
    let point = NSPoint(x: 20, y: 51)
    try await sendTestGesture(in: window, from: point)
    #expect(clicks == 1)
    #expect(drops.isEmpty)
    try await Task.sleep(for: .milliseconds(16))
    try await sendTestGesture(in: window, from: point, to: NSPoint(x: 100, y: 51))
    try await Task.sleep(for: .milliseconds(16))
    #expect(drops == [window.frame])
    #expect(clicks == 1)
    #expect(window.alphaValue == 0)
}
