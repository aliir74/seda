@preconcurrency import AVFoundation

/// Used only on the tap's serial callback queue.
struct TapSampleConverter {
    private let sourceFormat: AVAudioFormat
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter?

    init(
        source: AVAudioFormat?,
        makeConverter: (AVAudioFormat, AVAudioFormat) -> AVAudioConverter? = { AVAudioConverter(from: $0, to: $1) }
    ) throws {
        guard let source, source.sampleRate.isFinite, source.sampleRate > 0, source.channelCount > 0,
            let target = AVAudioFormat(standardFormatWithSampleRate: DualChannelWriter.sampleRate, channels: 1)
        else { throw AudioCaptureError.systemFormatUnavailable }
        let converter = makeConverter(source, target)
        guard converter != nil || (source.sampleRate == target.sampleRate && source.commonFormat == .pcmFormatFloat32)
        else { throw AudioCaptureError.systemFormatUnavailable }
        self.sourceFormat = source
        self.targetFormat = target
        self.converter = converter
    }

    func extractMono48kSamples(
        from bufferListPtr: UnsafePointer<AudioBufferList>,
        makeBuffer: PCMConversion.Allocate = AVAudioPCMBuffer.init(pcmFormat:frameCapacity:)
    ) -> [Float] {
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferListPtr))
        guard let firstBuf = bufferList.first, firstBuf.mDataByteSize > 0, firstBuf.mData != nil else {
            return []
        }

        let bytesPerFrame = Int(sourceFormat.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0,
            Int(firstBuf.mDataByteSize).isMultiple(of: bytesPerFrame)
        else { return [] }
        let frameCount = AVAudioFrameCount(Int(firstBuf.mDataByteSize) / bytesPerFrame)

        guard let inputBuffer = makeBuffer(sourceFormat, frameCount) else {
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
            let samples = PCMConversion.samples(inputBuffer, using: converter, makeBuffer: makeBuffer)
            if !samples.isEmpty { return samples }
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
}

/// Each capture stream owns its converter. Feed each input buffer exactly once.
enum PCMConversion {
    typealias Allocate = (AVAudioFormat, AVAudioFrameCount) -> AVAudioPCMBuffer?

    static func samples(_ input: AVAudioPCMBuffer, using converter: AVAudioConverter, makeBuffer: Allocate) -> [Float] {
        let target = converter.outputFormat
        let frames = Double(input.frameLength) * (target.sampleRate / input.format.sampleRate)
        // The buffer's byte length, including resampler headroom, must fit UInt32.
        guard frames.isFinite, frames >= 0, frames <= Double(UInt32.max / 4 - 64),
            let output = makeBuffer(target, AVAudioFrameCount(frames) + 64)
        else { return [] }
        var error: NSError?
        var consumed = false
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        guard error == nil, output.frameLength > 0, let samples = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
    }
}
