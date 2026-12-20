import Accelerate
import CoreAudio

/// The output channels (0-based, counted across all output buffers) that carry stereo audio.
struct StereoPair: Equatable, Sendable {
    let left: Int
    let right: Int

    static let first = StereoPair(left: 0, right: 1)

    /// From `kAudioDevicePropertyPreferredChannelsForStereo` (1-based channel numbers). Falls back
    /// to the first two channels when the device reports nothing usable.
    static func preferred(_ channels: [UInt32], outputChannelCount: Int) -> StereoPair {
        guard channels.count >= 2 else { return .first }
        let left = Int(channels[0]) - 1
        let right = Int(channels[1]) - 1
        let valid = 0..<max(outputChannelCount, 0)
        guard valid.contains(left), valid.contains(right) else { return .first }
        return StereoPair(left: left, right: right)
    }
}

/// The IOProc's audio copy, kept as a pure function over buffer lists so it can be unit-tested.
///
/// Both sides are Float32 (the aggregate device's canonical format), each buffer interleaved with
/// `mNumberChannels` channels. Channels are numbered across all buffers in order. The tap's
/// stereo mixdown (input channels 0 and 1) goes to the device's preferred stereo pair; a mono
/// input goes to both channels of the pair. Every other output channel is zeroed.
/// Real-time safe: no allocation, no locks.
enum AudioBufferCopy {
    /// Copy and gain in one go. The usual case (stereo tap to a stereo device) takes one pass over
    /// the buffer instead of three; the samples are the same as with `copy` and `applyGain`.
    static func render(
        from input: UnsafePointer<AudioBufferList>, to output: UnsafeMutablePointer<AudioBufferList>,
        skipInputBuffers: Int, stereo: StereoPair, gainFrom: Float32, gainTo: Float32
    ) {
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard stereo == .first, outputs.count == 1, outputs[0].mNumberChannels == 2,
              inputs.count == skipInputBuffers + 1, inputs[skipInputBuffers].mNumberChannels == 2,
              let source = inputs[skipInputBuffers].mData?.assumingMemoryBound(to: Float32.self),
              let destination = outputs[0].mData?.assumingMemoryBound(to: Float32.self)
        else {
            copy(from: input, to: output, skipInputBuffers: skipInputBuffers, stereo: stereo)
            applyGain(to: output, from: gainFrom, to: gainTo)
            return
        }
        let frameSize = 2 * MemoryLayout<Float32>.size
        let frames = Int(outputs[0].mDataByteSize) / frameSize
        let copied = min(frames, Int(inputs[skipInputBuffers].mDataByteSize) / frameSize)
        if gainFrom != gainTo {
            let step = (gainTo - gainFrom) / Float32(max(frames, 1))
            for frame in 0..<copied {
                let gain = gainFrom + step * Float32(frame + 1)
                destination[2 * frame] = source[2 * frame] * gain
                destination[2 * frame + 1] = source[2 * frame + 1] * gain
            }
        } else if gainTo == 1 {
            memcpy(destination, source, copied * frameSize)
        } else {
            var gain = gainTo
            vDSP_vsmul(source, 1, &gain, destination, 1, vDSP_Length(2 * copied))
        }
        let written = copied * frameSize
        if written < Int(outputs[0].mDataByteSize) {
            memset(UnsafeMutableRawPointer(destination) + written, 0, Int(outputs[0].mDataByteSize) - written)
        }
    }

    /// - Parameter skipInputBuffers: leading input buffers to ignore (the output device's own
    ///   input streams, which the aggregate lists before the tap's).
    /// - Parameter stereo: the output channels for left and right.
    static func copy(
        from input: UnsafePointer<AudioBufferList>,
        to output: UnsafeMutablePointer<AudioBufferList>,
        skipInputBuffers: Int = 0,
        stereo: StereoPair = .first
    ) {
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outputs = UnsafeMutableAudioBufferListPointer(output)

        for buffer in outputs {
            if let data = buffer.mData {
                data.initializeMemory(as: UInt8.self, repeating: 0, count: Int(buffer.mDataByteSize))
            }
        }

        let inputChannelCount = channelCount(inputs, skipping: skipInputBuffers)
        guard inputChannelCount > 0 else { return }

        var outputChannel = 0
        for buffer in outputs {
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0, let data = buffer.mData?.assumingMemoryBound(to: Float32.self) else {
                outputChannel += channels
                continue
            }
            let frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float32>.size * channels)
            for c in 0..<channels {
                let channel = outputChannel + c
                let sourceChannel = channel == stereo.left ? 0
                    : channel == stereo.right ? (inputChannelCount > 1 ? 1 : 0)
                    : -1
                if sourceChannel >= 0, sourceChannel < inputChannelCount {
                    copyChannel(inputs, skipping: skipInputBuffers, channel: sourceChannel,
                                to: data, channel: c, of: channels, frames: frames)
                }
            }
            outputChannel += channels
        }
    }

    /// Multiplies every sample by a gain that moves linearly from `from` to `to` over the buffer
    /// (no click when the volume changes). Does nothing at a steady gain of 1. Real-time safe.
    static func applyGain(to list: UnsafeMutablePointer<AudioBufferList>, from: Float32, to: Float32) {
        if from == 1, to == 1 { return }
        for buffer in UnsafeMutableAudioBufferListPointer(list) {
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0, let data = buffer.mData?.assumingMemoryBound(to: Float32.self) else { continue }
            let frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float32>.size * channels)
            guard frames > 0 else { continue }
            let step = (to - from) / Float32(frames)
            for frame in 0..<frames {
                let gain = from + step * Float32(frame + 1)
                for c in 0..<channels {
                    data[frame * channels + c] *= gain
                }
            }
        }
    }

    /// Whether the tap's buffers hold anything but digital silence. Real-time safe.
    static func hasSound(_ list: UnsafePointer<AudioBufferList>, skipInputBuffers: Int) -> Bool {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        for index in skipInputBuffers..<max(skipInputBuffers, buffers.count) {
            guard let data = buffers[index].mData?.assumingMemoryBound(to: Float32.self) else { continue }
            var peak: Float32 = 0
            vDSP_maxmgv(data, 1, &peak, vDSP_Length(Int(buffers[index].mDataByteSize) / MemoryLayout<Float32>.size))
            if peak > 0 { return true }
        }
        return false
    }

    /// Highest absolute Float32 sample across all buffers. Real-time safe.
    static func peak(of list: UnsafeMutablePointer<AudioBufferList>) -> Float32 {
        var peak: Float32 = 0
        for buffer in UnsafeMutableAudioBufferListPointer(list) {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float32.self) else { continue }
            for index in 0..<Int(buffer.mDataByteSize) / MemoryLayout<Float32>.size {
                peak = max(peak, abs(data[index]))
            }
        }
        return peak
    }

    private static func channelCount(_ buffers: UnsafeMutableAudioBufferListPointer, skipping: Int) -> Int {
        var count = 0
        for index in skipping..<max(skipping, buffers.count) {
            count += Int(buffers[index].mNumberChannels)
        }
        return count
    }

    private static func copyChannel(
        _ inputs: UnsafeMutableAudioBufferListPointer, skipping: Int, channel: Int,
        to destination: UnsafeMutablePointer<Float32>, channel destinationChannel: Int, of destinationChannels: Int,
        frames: Int
    ) {
        var first = 0
        for index in skipping..<max(skipping, inputs.count) {
            let buffer = inputs[index]
            let channels = Int(buffer.mNumberChannels)
            if channel < first + channels {
                guard let source = buffer.mData?.assumingMemoryBound(to: Float32.self) else { return }
                let sourceFrames = Int(buffer.mDataByteSize) / (MemoryLayout<Float32>.size * channels)
                let offset = channel - first
                for frame in 0..<min(frames, sourceFrames) {
                    destination[frame * destinationChannels + destinationChannel] = source[frame * channels + offset]
                }
                return
            }
            first += channels
        }
    }
}
