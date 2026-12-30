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
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat

    public init() {
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: DualChannelWriter.sampleRate,
            channels: 1,
            interleaved: false
        )!
    }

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

        // Query tap stream format for resampling
        let sourceFormat =
            Self.readTapFormat(tapID: createdTapID) ?? AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: DualChannelWriter.sampleRate,
                channels: 2,
                interleaved: false
            )!
        prepareConverter(from: sourceFormat)

        var createdIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
            &createdIOProcID,
            createdAggID,
            callbackQueue
        ) { [weak self] _, inInputData, _, _, _ in
            guard let self else { return }
            let samples = self.extractMono48kSamples(from: inInputData, sourceFormat: sourceFormat)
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

    func prepareConverter(from sourceFormat: AVAudioFormat) {
        converter = AVAudioConverter(from: sourceFormat, to: targetFormat)
    }

    func extractMono48kSamples(
        from bufferListPtr: UnsafePointer<AudioBufferList>,
        sourceFormat: AVAudioFormat
    ) -> [Float] {
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferListPtr))
        guard let firstBuf = bufferList.first, firstBuf.mDataByteSize > 0, firstBuf.mData != nil else {
            return []
        }

        let bytesPerFrame = Int(sourceFormat.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0, sourceFormat.sampleRate > 0,
            Int(firstBuf.mDataByteSize).isMultiple(of: bytesPerFrame)
        else { return [] }
        let frameCount = AVAudioFrameCount(Int(firstBuf.mDataByteSize) / bytesPerFrame)
        guard frameCount > 0 else { return [] }

        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount) else {
            return []
        }
        inputBuffer.frameLength = frameCount

        let dstList = UnsafeMutableAudioBufferListPointer(inputBuffer.mutableAudioBufferList)
        guard bufferList.count == dstList.count else { return [] }
        for i in dstList.indices {
            let src = bufferList[i]
            let dst = dstList[i]
            guard src.mNumberChannels == dst.mNumberChannels, src.mDataByteSize == dst.mDataByteSize,
                let srcData = src.mData, let dstData = dst.mData
            else { return [] }
            memcpy(dstData, srcData, Int(dst.mDataByteSize))
        }

        if let converter {
            let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
            let outCapacity = AVAudioFrameCount(Double(frameCount) * ratio) + 64
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
                return []
            }
            var error: NSError?
            var consumed = false
            converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return inputBuffer
            }
            if error == nil, let ch = outBuffer.floatChannelData?[0], outBuffer.frameLength > 0 {
                return Array(UnsafeBufferPointer(start: ch, count: Int(outBuffer.frameLength)))
            }
        }

        // Fallback direct mono downmix if already 48kHz Float32
        guard sourceFormat.sampleRate == targetFormat.sampleRate, let channels = inputBuffer.floatChannelData
        else { return [] }
        let count = Int(sourceFormat.channelCount)
        let stride = inputBuffer.stride
        return (0..<Int(frameCount)).map { frame in
            var sum: Float = 0
            for channel in 0..<count { sum += channels[channel][frame * stride] }
            return sum / Float(count)
        }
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
