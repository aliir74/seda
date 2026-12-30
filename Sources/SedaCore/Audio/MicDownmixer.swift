@preconcurrency import AVFoundation
import Foundation

/// Converts mic tap buffers of any channel count and sample rate to mono Float32 at `targetSampleRate`.
///
/// Some inputs deliver more than two channels. `AVAudioConverter` silently outputs zeros when
/// asked to downmix 3 channels to 1 without a channel layout, so this type copies channel 0 into a
/// mono buffer first and only uses the converter for the sample-rate change.
final class MicDownmixer: @unchecked Sendable {
    private let sourceMonoFormat: AVAudioFormat
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter?
    private let isUsable: Bool

    init(
        sourceFormat: AVAudioFormat, targetSampleRate: Double,
        makeConverter: (AVAudioFormat, AVAudioFormat) -> AVAudioConverter? = { AVAudioConverter(from: $0, to: $1) }
    ) {
        let validRate = sourceFormat.sampleRate.isFinite && sourceFormat.sampleRate > 0
        // AVAudioFormat rejects 0 Hz, so an unusable source gets a placeholder rate (never converted).
        self.sourceMonoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: validRate ? sourceFormat.sampleRate : targetSampleRate,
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
        self.isUsable = validRate
        self.converter =
            !isUsable || sourceFormat.sampleRate == targetSampleRate
            ? nil
            : makeConverter(sourceMonoFormat, targetFormat)
    }

    /// Returns channel 0 of `buffer` as mono samples at the target sample rate.
    func downmix(
        _ buffer: AVAudioPCMBuffer,
        makeBuffer: PCMConversion.Allocate = AVAudioPCMBuffer.init(pcmFormat:frameCapacity:)
    ) -> [Float] {
        let frames = Int(buffer.frameLength)
        guard isUsable, buffer.format.sampleRate == sourceMonoFormat.sampleRate, frames > 0,
            let source = buffer.floatChannelData?[0]
        else { return [] }

        // Interleaved buffers hold every channel in one array, so channel 0 is every Nth sample.
        let stride = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
        let channel0 = (0..<frames).map { source[$0 * stride] }

        if sourceMonoFormat.sampleRate == targetFormat.sampleRate { return channel0 }
        guard let converter else { return [] }

        guard let mono = makeBuffer(sourceMonoFormat, buffer.frameLength),
            let monoData = mono.floatChannelData?[0]
        else { return [] }
        mono.frameLength = buffer.frameLength
        channel0.withUnsafeBufferPointer { monoData.update(from: $0.baseAddress!, count: frames) }

        return PCMConversion.samples(mono, using: converter, makeBuffer: makeBuffer)
    }
}
