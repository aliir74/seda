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
        from bufferListPtr: UnsafePointer<AudioBufferList>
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
}
