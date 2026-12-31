import AVFoundation
import Foundation
import SedaCore
import SwiftUI
import Testing

@testable import SedaUI

@MainActor
struct AudioPlayerLifecycleTests {
    private final class Playback: ReviewAudioPlaying {
        var duration: TimeInterval = 0
        var currentTime: TimeInterval = 0
        var isPlaying = false
        var canPlay = false
        func prepareToPlay() -> Bool { true }
        func play() -> Bool {
            isPlaying = canPlay
            return isPlaying
        }
        func pause() { isPlaying = false }
        func stop() { isPlaying = false }
    }

    @Test func scrubClampsToTheRecordingAndIgnoresInvalidGeometry() throws {
        let audio = Playback()
        audio.duration = 80
        let player = AudioPlayerController { _ in audio }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSilence(to: url)
        player.load(audioPath: url.path, fallbackDuration: 10)
        for (x, expected) in [(-2.0, 0.0), (240, 80), (50, 20)] {
            player.scrub(x: x, width: 200)
            #expect(player.currentTime == expected)
            #expect(audio.currentTime == expected)
        }
        for width in [CGFloat.zero, -1, .infinity, .nan] {
            player.scrub(x: 100, width: width)
        }
        player.scrub(x: .nan, width: 200)
        player.scrub(x: .infinity, width: 200)
        #expect(player.currentTime == 20)
        #expect(audio.currentTime == 20)
        player.stop()
        player.scrub(x: 150, width: 200)
        #expect(player.currentTime == 20)
    }

    @Test func failedStartAndPlaybackCompletion() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSilence(to: url)
        let audio = Playback()
        let player = AudioPlayerController { _ in audio }
        defer { player.stop() }
        player.load(audioPath: url.path, fallbackDuration: 0)
        player.load(audioPath: url.path, fallbackDuration: 10)
        #expect(player.duration == 10)
        player.togglePlayPause()
        #expect(!player.isPlaying)
        audio.canPlay = true
        player.togglePlayPause()
        #expect(player.isPlaying)
        #expect(audio.isPlaying)
        let snapshot = url.deletingPathExtension().appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: snapshot) }
        SedaSnapshotRenderer.renderView(
            AudioScrubberView(player: player, seed: UUID()),
            size: NSSize(width: 520, height: 54), to: snapshot)
        #expect(FileManager.default.fileExists(atPath: snapshot.path))
        player.togglePlayPause()
        #expect(!player.isPlaying)
        #expect(!audio.isPlaying)
        player.togglePlayPause()
        #expect(player.isPlaying)
        #expect(audio.isPlaying)
        audio.currentTime = 4
        for _ in 0..<100 {
            if player.currentTime == 4 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(player.currentTime == 4)
        #expect(player.isPlaying)
        audio.currentTime = 10
        audio.isPlaying = false
        for _ in 0..<100 {
            if !player.isPlaying { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!player.isPlaying)
        #expect(player.currentTime == 10)
    }

    private func writeSilence(to file: URL, frames: AVAudioFrameCount = 2000) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData)
        samples[0].update(repeating: 0, count: Int(buffer.frameLength))
        let writer = try AVAudioFile(forWriting: file, settings: format.settings)
        try writer.write(from: buffer)
    }

    @Test func retriesUnavailableAudioAtTheSamePath() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("audio.caf")
        let player = AudioPlayerController()
        defer { player.stop() }
        player.load(audioPath: url.path, fallbackDuration: 10)
        #expect(!player.hasAudioFile)
        player.togglePlayPause()
        #expect(!player.isPlaying)
        try Data("bad audio".utf8).write(to: url)
        player.load(audioPath: url.path, fallbackDuration: 12)
        #expect(!player.hasAudioFile)
        #expect(player.duration == 12)
        try writeSilence(to: url)
        player.load(audioPath: url.path, fallbackDuration: 12)
        #expect(player.hasAudioFile)
        #expect(abs(player.duration - 0.25) < 0.001)
    }

    @Test func loadedAudioKeepsPositionUntilStopped() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSilence(to: url)
        let player = AudioPlayerController()
        defer { player.stop() }
        player.load(audioPath: url.path, fallbackDuration: 12)
        try #require(player.hasAudioFile)
        player.seek(to: 0.1)
        player.load(audioPath: url.path, fallbackDuration: 12)
        #expect(player.currentTime == 0.1)
        player.seek(to: 5)
        #expect(player.currentTime == player.duration)
        player.stop()
        #expect(!player.hasAudioFile)
        player.load(audioPath: url.path, fallbackDuration: 12)
        #expect(player.hasAudioFile)
        #expect(player.currentTime == 0)
        #expect(abs(player.duration - 0.25) < 0.001)
        player.load(audioPath: nil, fallbackDuration: 0)
        #expect(!player.hasAudioFile)
        #expect(player.duration == 0)
    }

    @Test func reviewReloadsFinalizedAndMovedAudio() throws {
        _ = NSApplication.shared
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let player = AudioPlayerController()
        defer { player.stop() }
        var meeting = MeetingRecord(title: "Demo", startedAt: Date(), durationSeconds: 7, audioPath: url.path)
        let host = NSHostingView(rootView: ReviewWindowView.scrubber(for: meeting, player: player))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 70),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func render() {
            host.rootView = ReviewWindowView.scrubber(for: meeting, player: player)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        render()
        try #require(player.duration == 7)
        #expect(!player.hasAudioFile)
        try writeSilence(to: url)
        meeting.status = .transcribing
        render()
        #expect(player.hasAudioFile)
        player.seek(to: 0.1)
        meeting.status = .failed
        render()
        #expect(player.currentTime == 0.1)
        let exported = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: exported) }
        try writeSilence(to: exported, frames: 4000)
        meeting.audioPath = exported.path
        render()
        #expect(player.hasAudioFile)
        #expect(abs(player.duration - 0.5) < 0.001)
        #expect(player.currentTime == 0)
        meeting.audioPath = nil
        render()
        #expect(!player.hasAudioFile)
        #expect(player.currentTime == 0)
        #expect(player.duration == 7)
        meeting = MeetingRecord(title: "Another meeting", startedAt: Date(), durationSeconds: 25, status: .failed)
        render()
        #expect(player.duration == 25)
        meeting.audioPath = url.path
        render()
        #expect(player.hasAudioFile)
        #expect(!window.isVisible)
    }
}

extension AudioPlayerLifecycleTests {
    @Test("Playback controls cannot act on a different meeting sharing the same audio path")
    func retiredPlaybackControls() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let playback = Playback()
        playback.canPlay = true
        playback.duration = 20
        let player = AudioPlayerController { _ in playback }
        defer { player.stop() }
        let first = AudioPlayerController.Controls(player: player, meetingID: UUID())
        let next = AudioPlayerController.Controls(player: player, meetingID: UUID())
        player.load(audioPath: url.path, fallbackDuration: 20, meetingID: first.meetingID)
        first.seek(5)
        first.toggle()
        #expect(player.isPlaying)
        #expect(player.currentTime == 5)
        player.load(audioPath: url.path, fallbackDuration: 20, meetingID: next.meetingID)
        first.toggle()
        first.seek(12)
        #expect(!player.isPlaying)
        #expect(player.currentTime == 0)
        first.scrub(x: 50, width: 100)
        #expect(player.currentTime == 0)
        next.scrub(x: 75, width: 100)
        #expect(playback.currentTime == 15)
        player.stop()
        next.seek(1)
        #expect(player.currentTime == 15)
    }
}

extension AudioPlayerLifecycleTests {
    @Test("Invalid media times neither move playback nor overflow clock labels")
    func invalidMediaTime() {
        let player = AudioPlayerController()
        player.duration = 120
        player.seek(to: 12)
        for value in [Double.nan, .infinity, -.infinity] {
            player.seek(to: value)
            #expect(player.currentTime == 12)
            #expect(MeetingTime.minutes.label(value) == "00:00")
            #expect(MeetingTime.roundedMinutes(value) == 0)
        }
        #expect(MeetingTime.timestamp.label(.greatestFiniteMagnitude) == "00:00")
        #expect(MeetingTime.roundedMinutes(.greatestFiniteMagnitude) == 0)
        #expect(MeetingTime.minutes.label(3725.99) == "62:05")
        #expect(MeetingTime.elapsed.label(3725.99) == "1:02:05")
        #expect(MeetingTime.timestamp.label(3725.99) == "01:02:05")
        #expect(MeetingTime.minutes.label(60 * 3_000_000_000.0) == "3000000000:00")
        #expect(MeetingTime.roundedMinutes(89.9) == 1)
        #expect(MeetingTime.roundedMinutes(90) == 2)
    }
}

extension AudioPlayerLifecycleTests {
    @Test("Dragging the waveform seeks within the selected meeting")
    func waveformGesture() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let playback = Playback()
        playback.duration = 100
        let player = AudioPlayerController { _ in playback }
        defer { player.stop() }
        let id = UUID()
        player.load(audioPath: url.path, fallbackDuration: 0, meetingID: id)
        let window = gestureWindow(
            AudioScrubberView(player: player, seed: id), size: NSSize(width: 520, height: 54))
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        try await Task.sleep(for: .milliseconds(100))
        // The 520 pt control has 104 pt before the waveform and 64 pt after it.
        for fraction in [0.25, 0.75] {
            let target = NSPoint(x: 104 + 352 * fraction, y: 27)
            try await sendTestGesture(in: window, from: NSPoint(x: 280, y: 27), to: target)
            #expect(abs(playback.currentTime - 100 * fraction) < 1)
            #expect(player.currentTime == playback.currentTime)
        }
        #expect(window.alphaValue == 0)
    }
}

extension AudioPlayerLifecycleTests {
    @Test("The playback timer stops on its next tick after its owner is released")
    func orphanedPlaybackTimer() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let playback = Playback()
        playback.canPlay = true
        var owner: AudioPlayerController? = AudioPlayerController { _ in playback }
        let released = { [weak owner] in owner == nil }
        owner?.load(audioPath: url.path, fallbackDuration: 20)
        owner?.togglePlayPause()
        let timer = try #require(owner?.timer)
        defer { timer.invalidate() }
        try #require(timer.isValid)
        owner = nil
        #expect(released())
        timer.fire()
        #expect(!timer.isValid)
    }
}
