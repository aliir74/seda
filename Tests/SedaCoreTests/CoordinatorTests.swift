@preconcurrency import AVFoundation
import Foundation
import Testing
import os

@testable import SedaCore

struct CoordinatorTests {
    private final class Mic: NSObject, MicrophoneInput, @unchecked Sendable {
        var micFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        var receive: (@Sendable (AVAudioPCMBuffer) -> Void)?
        var starts = 0
        var stops = 0
        var fail = false

        func installMicTap(format: AVAudioFormat, receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
            #expect(self.receive == nil)
            self.receive = receive
        }
        func removeMicTap() {
            #expect(receive != nil)
            receive = nil
        }
        func start() throws {
            starts += 1
            if fail { throw AudioCaptureError.micFormatUnavailable }
        }
        func stop() { stops += 1 }
        func reconnect() {
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: self)
        }

        func reconnectAndWait(_ session: AudioCaptureCoordinator) {
            reconnect()
            // The synchronous snapshot runs behind the queued configuration change.
            _ = session.levelSnapshot()
        }
    }

    private struct SystemTap: SystemAudioTap {
        let fail: Bool
        var onStop: @Sendable () -> Void = {}
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let stops = OSAllocatedUnfairLock(initialState: 0)
        func start(onMonoSamples: @escaping @Sendable ([Float]) -> Void) throws {
            starts.withLock { $0 += 1 }
            if fail { throw AudioCaptureError.tapCreationFailed(-1) }
            onMonoSamples(Array(repeating: 0.125, count: 48000))
        }
        func stop() {
            onStop()
            stops.withLock { $0 += 1 }
        }
    }

    @Test("Startup errors detach the mic and leave the session idle", arguments: [true, false])
    func startupFailure(micFails: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mic = Mic()
        mic.fail = micFails
        let session = AudioCaptureCoordinator(audioEngine: mic, systemTap: SystemTap(fail: !micFails))
        #expect(throws: AudioCaptureError.self) { try session.start(outputURL: dir.appendingPathComponent("test.m4a")) }
        mic.reconnectAndWait(session)
        #expect(mic.starts == 1)
        #expect(mic.stops == 1)
        #expect(mic.receive == nil)
        await #expect(throws: AudioCaptureError.self) { try await session.stop() }
    }

    @Test("A configuration change during shutdown cannot restart the mic or leak into the next recording")
    func shutdownReconnect() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mic = Mic()
        let tap = SystemTap(fail: false, onStop: { mic.reconnect() })
        let session = AudioCaptureCoordinator(audioEngine: mic, systemTap: tap)
        let first = dir.appendingPathComponent("first.m4a")
        let second = dir.appendingPathComponent("second.m4a")
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: mic.micFormat, frameCapacity: 4800))
        buffer.frameLength = 4800
        let samples = try #require(buffer.floatChannelData)
        samples[0].update(repeating: 0.25, count: 4800)
        try session.start(outputURL: first)
        let old = try #require(mic.receive)
        #expect(try await session.stop() == first)
        #expect(session.levelSnapshot() == AudioLevelSnapshot())
        #expect(mic.starts == 1)
        #expect(mic.receive == nil)
        try session.start(outputURL: second)
        old(buffer)
        #expect(session.levelSnapshot().micRMS == 0)
        mic.receive?(buffer)
        #expect(session.levelSnapshot().micRMS > 0)
        #expect(try await session.stop() == second)
        #expect(session.levelSnapshot() == AudioLevelSnapshot())
        #expect(mic.starts == 2)
        #expect(mic.stops == 2)
        #expect(mic.receive == nil)
        #expect(await DualChannelWriter.verifyPlayableAudio(at: second))
    }

    @Test("A disconnected mic retries at the same rate without accepting old tap buffers")
    func disconnectedMic() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mic = Mic()
        let tap = SystemTap(fail: false)
        let session = AudioCaptureCoordinator(audioEngine: mic, systemTap: tap)
        let good = mic.micFormat
        var description = good.streamDescription.pointee
        description.mSampleRate = 0
        let disconnected = try #require(AVAudioFormat(streamDescription: &description))
        mic.micFormat = disconnected
        do {
            try session.start(outputURL: dir.appendingPathComponent("invalid.m4a"))
            Issue.record("Started with a disconnected mic")
            _ = try await session.stop()
            return
        } catch AudioCaptureError.micFormatUnavailable {}
        #expect(mic.receive == nil)
        #expect(mic.starts == 0)
        #expect(tap.starts.withLock { $0 } == 0)

        let output = dir.appendingPathComponent("recovered.m4a")
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: good, frameCapacity: 4800))
        buffer.frameLength = 4800
        let samples = try #require(buffer.floatChannelData)
        samples[0].update(repeating: 0.25, count: 4800)
        mic.micFormat = good
        try session.start(outputURL: output)
        let old = try #require(mic.receive)
        mic.micFormat = disconnected
        mic.reconnectAndWait(session)
        #expect(mic.receive == nil)
        #expect(mic.starts == 1)
        mic.micFormat = good
        mic.reconnectAndWait(session)
        old(buffer)
        #expect(session.levelSnapshot().micRMS == 0)
        mic.receive?(buffer)
        #expect(session.levelSnapshot().micRMS > 0)
        #expect(mic.starts == 2)
        #expect(tap.starts.withLock { $0 } == 1)
        #expect(try await session.stop() == output)
        #expect(await DualChannelWriter.verifyPlayableAudio(at: output))
    }

    @Test("A failed mic reconnect can recover without replacing the system tap")
    func recording() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("test.m4a")
        let mic = Mic()
        let tap = SystemTap(fail: false)
        let session = AudioCaptureCoordinator(audioEngine: mic, systemTap: tap)
        try session.start(outputURL: output)
        #expect(throws: AudioCaptureError.self) { try session.start(outputURL: output) }
        #expect(session.levelSnapshot().systemRMS > 0)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: mic.micFormat, frameCapacity: 4800))
        buffer.frameLength = 4800
        let samples = try #require(buffer.floatChannelData)
        samples[0].update(repeating: 0.25, count: 4800)
        for _ in 0..<10 { mic.receive?(buffer) }
        #expect(session.levelSnapshot().micRMS > 0)
        session.setPaused(true)
        mic.receive?(buffer)
        #expect(session.levelSnapshot().micRMS == 0)
        session.setPaused(false)
        mic.fail = true
        mic.reconnectAndWait(session)
        #expect(mic.receive == nil)
        mic.fail = false
        mic.reconnectAndWait(session)
        let deliver = try #require(mic.receive)
        deliver(buffer)
        #expect(session.levelSnapshot().micRMS == 0)
        deliver(buffer)
        #expect(session.levelSnapshot().micRMS > 0)
        #expect(try await session.stop() == output)
        #expect(await DualChannelWriter.verifyPlayableAudio(at: output))
        mic.reconnectAndWait(session)
        deliver(buffer)
        #expect(session.levelSnapshot() == AudioLevelSnapshot())
        #expect(mic.starts == 3)
        #expect(mic.stops == 3)
        #expect(tap.stops.withLock { $0 } == 1)
    }
}
