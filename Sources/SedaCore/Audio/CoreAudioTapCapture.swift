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

    public init() {}

    public func start(onMonoSamples: @escaping @Sendable ([Float]) -> Void) throws {
        var excludedObjects: [AudioObjectID] = []
        if let selfObj = Self.translatePIDToProcessObject(pid: ProcessInfo.processInfo.processIdentifier),
            selfObj != kAudioObjectUnknown
        {
            excludedObjects.append(selfObj)
        }

        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedObjects)
        tapDescription.uuid = UUID()
        tapDescription.muteBehavior = .unmuted
        tapDescription.isPrivate = true

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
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
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &createdAggID)
        guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
            stop()
            throw AudioCaptureError.aggregateDeviceFailed(aggStatus)
        }
        self.aggregateDeviceID = createdAggID

        do {
            converter = try TapSampleConverter(source: Self.readTapFormat(tapID: createdTapID))
        } catch {
            stop()
            throw error
        }

        var createdIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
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

        let startStatus = AudioDeviceStart(createdAggID, createdIOProcID)
        guard startStatus == noErr else {
            stop()
            throw AudioCaptureError.ioProcFailed(startStatus)
        }
    }

    public func stop() {
        if aggregateDeviceID != kAudioObjectUnknown, let ioProcID {
            AudioDeviceStop(aggregateDeviceID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            self.ioProcID = nil
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
        converter = nil
    }

    deinit {
        stop()
    }

    private static func translatePIDToProcessObject(pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pidCopy = pid
        var processObj: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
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

    private static func readTapFormat(tapID: AudioObjectID) -> AVAudioFormat? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr else { return nil }
        return AVAudioFormat(streamDescription: &asbd)
    }
}
