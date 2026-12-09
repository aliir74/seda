@preconcurrency import AVFoundation
import Foundation

/// Converts mic tap buffers of any channel count and sample rate to mono Float32 at `targetSampleRate`.
///
/// With voice processing on, the macOS input node delivers a 3-channel deinterleaved buffer whose
/// channels all carry the same processed mic signal. `AVAudioConverter` silently outputs zeros when
/// asked to downmix 3 channels to 1 without a channel layout, so this type copies channel 0 into a
/// mono buffer first and only uses the converter for the sample-rate change.
final class MicDownmixer: @unchecked Sendable {
    private let sourceMonoFormat: AVAudioFormat
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter?
    private let isUsable: Bool

    init(sourceFormat: AVAudioFormat, targetSampleRate: Double) {
        // AVAudioFormat rejects 0 Hz, so an unusable source gets a placeholder rate (never converted).
        self.sourceMonoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sourceFormat.sampleRate > 0 ? sourceFormat.sampleRate : targetSampleRate,
            channels: 1,
            interleaved: false
        )!
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        )!
        // A 0 Hz format shows up briefly while a device disconnects; skip conversion then.
        self.isUsable = sourceFormat.sampleRate > 0
        self.converter = !isUsable || sourceFormat.sampleRate == targetSampleRate
            ? nil
            : AVAudioConverter(from: sourceMonoFormat, to: targetFormat)
    }

    /// Returns channel 0 of `buffer` as mono samples at the target sample rate.
    func downmix(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        guard isUsable, frames > 0, let source = buffer.floatChannelData?[0] else { return [] }

        // Interleaved buffers hold every channel in one array, so channel 0 is every Nth sample.
        let stride = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
        let channel0 = (0..<frames).map { source[$0 * stride] }

        guard let converter else { return channel0 }

        guard let mono = AVAudioPCMBuffer(pcmFormat: sourceMonoFormat, frameCapacity: buffer.frameLength),
              let monoData = mono.floatChannelData?[0] else { return [] }
        mono.frameLength = buffer.frameLength
        channel0.withUnsafeBufferPointer { monoData.update(from: $0.baseAddress!, count: frames) }

        let ratio = targetFormat.sampleRate / sourceMonoFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(frames) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return [] }

        var error: NSError?
        var consumed = false
        converter.convert(to: out, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return mono
        }
        guard error == nil, out.frameLength > 0, let outData = out.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: outData, count: Int(out.frameLength)))
    }
}
