@preconcurrency import AVFoundation
import CoreAudio
import Testing
import os

@testable import SedaCore

struct TapLifecycleTests {
    @Test("Stopping an unstarted tap is safe without device access")
    func idleStop() {
        let tap = CoreAudioTapCapture()
        tap.stop()
        tap.stop()
    }

    enum Stage: CaseIterable { case tap, device, format, callback, start, success }

    @Test("Tap startup releases only the resources acquired, in reverse order", arguments: Stage.allCases)
    func lifecycle(stage: Stage) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128))
        buffer.frameLength = 128
        let channel = try #require(buffer.floatChannelData)[0]
        for i in 0..<128 { channel[i] = 0.25 }
        let cleanup = OSAllocatedUnfairLock(initialState: [String]())
        let tapUID = OSAllocatedUnfairLock(initialState: String?.none)
        let callback = OSAllocatedUnfairLock(uncheckedState: AudioDeviceIOBlock?.none)
        let hardware = CoreAudioTapCapture.Hardware(
            getProperty: { object, address, _, _, _, data in
                if address.pointee.mSelector == kAudioHardwarePropertyTranslatePIDToProcessObject {
                    if stage == .tap { return -1 }
                    data.storeBytes(of: AudioObjectID(42), as: AudioObjectID.self)
                    return noErr
                }
                #expect(object == 101)
                #expect(address.pointee.mSelector == kAudioTapPropertyFormat)
                if stage == .format { return -1 }
                data.storeBytes(of: format.streamDescription.pointee, as: AudioStreamBasicDescription.self)
                return noErr
            },
            createTap: { description, id in
                #expect(description?.isPrivate == true)
                #expect(description?.isExclusive == true)
                #expect(description?.processes == (stage == .tap ? [] : [AudioObjectID(42)]))
                let uid = description?.uuid.uuidString
                tapUID.withLock { $0 = uid }
                #expect(description?.muteBehavior == .unmuted)
                if stage == .tap { return -1 }
                id?.pointee = 101
                return noErr
            },
            createDevice: { properties, id in
                let config = properties as? [String: Any]
                #expect(config?[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
                let taps = config?[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
                #expect(taps?.count == 1)
                let uid = taps?.first?[kAudioSubTapUIDKey] as? String
                #expect(uid != nil)
                #expect(uid == tapUID.withLock { $0 })
                if stage == .device { return -1 }
                id.pointee = 202
                return noErr
            },
            createProc: { id, device, _, block in
                #expect(device == 202)
                if stage == .callback { return -1 }
                id.pointee = { _, _, _, _, _, _, _ in noErr }
                callback.withLockUnchecked { $0 = block }
                return noErr
            },
            startDevice: { device, _ in
                #expect(device == 202)
                return stage == .start ? -1 : noErr
            },
            stopDevice: { _, _ in
                cleanup.withLock { $0.append("stop") }
                return noErr
            },
            destroyProc: { _, _ in
                cleanup.withLock { $0.append("callback") }
                return noErr
            },
            destroyDevice: { device in
                cleanup.withLock { $0.append("device \(device)") }
                return noErr
            },
            destroyTap: { tap in
                cleanup.withLock { $0.append("tap \(tap)") }
                return noErr
            })
        let tap = CoreAudioTapCapture(hardware: hardware)
        let received = OSAllocatedUnfairLock(initialState: [Float]())
        if stage == .success {
            try tap.start { samples in received.withLock { $0 += samples } }
            #expect(throws: AudioCaptureError.self) { try tap.start { _ in } }
            #expect(cleanup.withLock { $0.isEmpty })
            let deliver = try #require(callback.withLockUnchecked { $0 })
            var time = AudioTimeStamp()
            var output = AudioBufferList()
            withUnsafePointer(to: &time) { stamp in
                deliver(stamp, buffer.audioBufferList, stamp, &output, stamp)
                buffer.frameLength = 0
                deliver(stamp, buffer.audioBufferList, stamp, &output, stamp)
                tap.stop()
                buffer.frameLength = 128
                deliver(stamp, buffer.audioBufferList, stamp, &output, stamp)
            }
            #expect(received.withLock { $0 } == Array(repeating: Float(0.25), count: 128))
        } else {
            #expect(throws: AudioCaptureError.self) { try tap.start { _ in } }
        }
        let expected: [String] =
            switch stage {
            case .tap: []
            case .device: ["tap 101"]
            case .format, .callback: ["device 202", "tap 101"]
            case .start, .success: ["stop", "callback", "device 202", "tap 101"]
            }
        #expect(cleanup.withLock { $0 } == expected)
        tap.stop()
        #expect(cleanup.withLock { $0 } == expected)
    }
}
