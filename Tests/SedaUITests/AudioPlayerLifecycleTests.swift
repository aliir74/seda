import AVFoundation
import Foundation
import Testing

@testable import SedaUI

@MainActor
struct AudioPlayerLifecycleTests {
    private func writeSilence(to file: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2000))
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
}
