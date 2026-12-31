@preconcurrency import AVFoundation
import CoreAudio
import Foundation

/// Captures system audio using macOS 14.2+ Core Audio Process Taps without Screen Recording permission.
/// Excludes Seda's own AudioObjectID when available, downmixes to mono, and resamples to 48kHz Float32.
public final class CoreAudioTapCapture: @unchecked Sendable {
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private let callbackQueue = DispatchQueue(label: "com.aliirani.seda.coreaudio-tap", qos: .userInteractive)
    private var converter: TapSampleConverter?

    // Keep all HAL calls together so lifecycle tests never need a real device.
    struct Hardware {
        var getProperty = AudioObjectGetPropertyData
        var createTap = AudioHardwareCreateProcessTap
        var createDevice = AudioHardwareCreateAggregateDevice
        var createProc = AudioDeviceCreateIOProcIDWithBlock
        var startDevice = AudioDeviceStart
        var stopDevice = AudioDeviceStop
        var destroyProc = AudioDeviceDestroyIOProcID
        var destroyDevice = AudioHardwareDestroyAggregateDevice
        var destroyTap = AudioHardwareDestroyProcessTap
    }

    private let hardware: Hardware

    public convenience init() { self.init(hardware: Hardware()) }

    init(hardware: Hardware) { self.hardware = hardware }

    public func start(onMonoSamples: @escaping @Sendable ([Float]) -> Void) throws {
        guard tapID == kAudioObjectUnknown else { throw AudioCaptureError.engineAlreadyRunning }
        var excludedObjects: [AudioObjectID] = []
        if let selfObj = translatePIDToProcessObject(pid: ProcessInfo.processInfo.processIdentifier),
            selfObj != kAudioObjectUnknown
        {
            excludedObjects.append(selfObj)
        }

        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedObjects)
        tapDescription.uuid = UUID()
        tapDescription.muteBehavior = .unmuted
        tapDescription.isPrivate = true

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = hardware.createTap(tapDescription, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            throw AudioCaptureError.tapCreationFailed(tapStatus)
        }
        self.tapID = createdTapID

        let aggregateUID = "com.aliirani.seda.tap.aggregate.\(UUID().uuidString)"
        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Seda System Tap",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapDescription.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]

        var createdAggID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = hardware.createDevice(aggregateDesc as CFDictionary, &createdAggID)
        guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
            stop()
            throw AudioCaptureError.aggregateDeviceFailed(aggStatus)
        }
        self.aggregateDeviceID = createdAggID

        do {
            converter = try TapSampleConverter(source: readTapFormat(tapID: createdTapID))
        } catch {
            stop()
            throw error
        }

        var createdIOProcID: AudioDeviceIOProcID?
        let ioStatus = hardware.createProc(
            &createdIOProcID,
            createdAggID,
            callbackQueue
        ) { [weak self] _, inInputData, _, _, _ in
            guard let converter = self?.converter else { return }
            let samples = converter.extractMono48kSamples(from: inInputData)
            if !samples.isEmpty {
                onMonoSamples(samples)
            }
        }
        guard ioStatus == noErr, let createdIOProcID else {
            stop()
            throw AudioCaptureError.ioProcFailed(ioStatus)
        }
        self.ioProcID = createdIOProcID

        let startStatus = hardware.startDevice(createdAggID, createdIOProcID)
        guard startStatus == noErr else {
            stop()
            throw AudioCaptureError.ioProcFailed(startStatus)
        }
    }

    public func stop() {
        if aggregateDeviceID != kAudioObjectUnknown, let ioProcID {
            _ = hardware.stopDevice(aggregateDeviceID, ioProcID)
            _ = hardware.destroyProc(aggregateDeviceID, ioProcID)
            self.ioProcID = nil
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            _ = hardware.destroyDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            _ = hardware.destroyTap(tapID)
            tapID = kAudioObjectUnknown
        }
        converter = nil
    }

    deinit {
        stop()
    }

    private func translatePIDToProcessObject(pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pidCopy = pid
        var processObj: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = hardware.getProperty(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &pidCopy,
            &size,
            &processObj
        )
        guard status == noErr, processObj != kAudioObjectUnknown else { return nil }
        return processObj
    }

    private func readTapFormat(tapID: AudioObjectID) -> AVAudioFormat? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = hardware.getProperty(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr else { return nil }
        return AVAudioFormat(streamDescription: &asbd)
    }
}
