import CoreAudio
import XCTest
@testable import AudioRouting

/// Tests for the IOProc copy (AudioBufferCopy), using hand-built AudioBufferLists.
final class RenderTests: XCTestCase {
    /// Owns Float32 storage for an AudioBufferList with the given channels per buffer.
    private final class Buffers {
        let list: UnsafeMutableAudioBufferListPointer
        private var storage: [UnsafeMutablePointer<Float32>] = []

        init(channelsPerBuffer: [Int], frames: Int, fill: (_ buffer: Int, _ frame: Int, _ channel: Int) -> Float32 = { _, _, _ in 0 }) {
            list = AudioBufferList.allocate(maximumBuffers: max(1, channelsPerBuffer.count))
            list.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(channelsPerBuffer.count)
            for (index, channels) in channelsPerBuffer.enumerated() {
                let samples = UnsafeMutablePointer<Float32>.allocate(capacity: frames * channels)
                for frame in 0..<frames {
                    for channel in 0..<channels {
                        samples[frame * channels + channel] = fill(index, frame, channel)
                    }
                }
                storage.append(samples)
                list[index] = AudioBuffer(
                    mNumberChannels: UInt32(channels),
                    mDataByteSize: UInt32(frames * channels * MemoryLayout<Float32>.size),
                    mData: samples
                )
            }
        }

        func sample(buffer: Int, frame: Int, channel: Int) -> Float32 {
            storage[buffer][frame * Int(list[buffer].mNumberChannels) + channel]
        }

        deinit {
            storage.forEach { $0.deallocate() }
            free(list.unsafeMutablePointer)
        }
    }

    /// The one-pass render must give exactly the samples of the separate copy and gain steps.
    func testRenderMatchesCopyAndGainBitForBit() {
        struct Layout { var input: [Int], output: [Int], inputFrames: Int, outputFrames: Int, skip: Int, stereo: StereoPair }
        let layouts = [
            Layout(input: [2], output: [2], inputFrames: 512, outputFrames: 512, skip: 0, stereo: .first),
            Layout(input: [2], output: [2], inputFrames: 511, outputFrames: 511, skip: 0, stereo: .first),
            Layout(input: [2], output: [2], inputFrames: 300, outputFrames: 512, skip: 0, stereo: .first),
            Layout(input: [2], output: [2], inputFrames: 512, outputFrames: 300, skip: 0, stereo: .first),
            Layout(input: [1, 2], output: [2], inputFrames: 512, outputFrames: 512, skip: 1, stereo: .first),
            Layout(input: [2], output: [2], inputFrames: 512, outputFrames: 512, skip: 0, stereo: StereoPair(left: 1, right: 0)),
            Layout(input: [1], output: [2], inputFrames: 512, outputFrames: 512, skip: 0, stereo: .first),
            Layout(input: [1, 1], output: [1, 1], inputFrames: 512, outputFrames: 512, skip: 0, stereo: .first),
            Layout(input: [2], output: [8], inputFrames: 512, outputFrames: 512, skip: 0, stereo: StereoPair(left: 2, right: 3)),
            Layout(input: [2], output: [2], inputFrames: 0, outputFrames: 512, skip: 0, stereo: .first),
        ]
        for (index, layout) in layouts.enumerated() {
            let input = Buffers(channelsPerBuffer: layout.input, frames: layout.inputFrames) { buffer, frame, channel in
                Float32(sin(Double(frame * 7 + channel * 3 + buffer) * 0.37)) * 0.9
            }
            for (from, to) in [(1, 1), (0.5, 0.5), (0, 0), (1, 0.3), (0, 1), (0.123, 0.77)] as [(Float32, Float32)] {
                let expected = Buffers(channelsPerBuffer: layout.output, frames: layout.outputFrames) { _, _, _ in 99 }
                let actual = Buffers(channelsPerBuffer: layout.output, frames: layout.outputFrames) { _, _, _ in 99 }
                AudioBufferCopy.copy(from: input.list.unsafePointer, to: expected.list.unsafeMutablePointer,
                                     skipInputBuffers: layout.skip, stereo: layout.stereo)
                AudioBufferCopy.applyGain(to: expected.list.unsafeMutablePointer, from: from, to: to)
                AudioBufferCopy.render(from: input.list.unsafePointer, to: actual.list.unsafeMutablePointer,
                                       skipInputBuffers: layout.skip, stereo: layout.stereo, gainFrom: from, gainTo: to)
                var differences = 0
                for (buffer, channels) in layout.output.enumerated() {
                    for frame in 0..<layout.outputFrames {
                        for channel in 0..<channels
                        where expected.sample(buffer: buffer, frame: frame, channel: channel)
                            != actual.sample(buffer: buffer, frame: frame, channel: channel) { differences += 1 }
                    }
                }
                XCTAssertEqual(differences, 0, "layout \(index), gain \(from) -> \(to)")
            }
        }
    }

    func testCopiesInterleavedStereoToStereo() {
        let input = Buffers(channelsPerBuffer: [2], frames: 4) { _, frame, channel in Float32(frame * 10 + channel) }
        let output = Buffers(channelsPerBuffer: [2], frames: 4) { _, _, _ in 99 }

        AudioBufferCopy.copy(from: input.list.unsafePointer, to: output.list.unsafeMutablePointer)

        for frame in 0..<4 {
            XCTAssertEqual(output.sample(buffer: 0, frame: frame, channel: 0), Float32(frame * 10))
            XCTAssertEqual(output.sample(buffer: 0, frame: frame, channel: 1), Float32(frame * 10 + 1))
        }
    }

    func testCopiesInterleavedInputToNonInterleavedOutput() {
        let input = Buffers(channelsPerBuffer: [2], frames: 3) { _, frame, channel in Float32(frame + channel * 100) }
        let output = Buffers(channelsPerBuffer: [1, 1], frames: 3)

        AudioBufferCopy.copy(from: input.list.unsafePointer, to: output.list.unsafeMutablePointer)

        XCTAssertEqual((0..<3).map { output.sample(buffer: 0, frame: $0, channel: 0) }, [0, 1, 2])
        XCTAssertEqual((0..<3).map { output.sample(buffer: 1, frame: $0, channel: 0) }, [100, 101, 102])
    }

    func testZeroesOutputChannelsWithoutInput() {
        let input = Buffers(channelsPerBuffer: [2], frames: 2) { _, _, _ in 1 }
        let output = Buffers(channelsPerBuffer: [4], frames: 2) { _, _, _ in 99 }

        AudioBufferCopy.copy(from: input.list.unsafePointer, to: output.list.unsafeMutablePointer)

        for frame in 0..<2 {
            XCTAssertEqual(output.sample(buffer: 0, frame: frame, channel: 0), 1)
            XCTAssertEqual(output.sample(buffer: 0, frame: frame, channel: 1), 1)
            XCTAssertEqual(output.sample(buffer: 0, frame: frame, channel: 2), 0)
            XCTAssertEqual(output.sample(buffer: 0, frame: frame, channel: 3), 0)
        }
    }

    func testMonoInputGoesToBothStereoChannels() {
        let input = Buffers(channelsPerBuffer: [1], frames: 2) { _, frame, _ in Float32(frame + 1) }
        let output = Buffers(channelsPerBuffer: [2], frames: 2)

        AudioBufferCopy.copy(from: input.list.unsafePointer, to: output.list.unsafeMutablePointer)

        XCTAssertEqual(output.sample(buffer: 0, frame: 1, channel: 0), 2)
        XCTAssertEqual(output.sample(buffer: 0, frame: 1, channel: 1), 2)
    }

    func testSkipsOutputDeviceInputStreams() {
        // Buffer 0 is the headset mic (must be ignored), buffer 1 is the tap.
        let input = Buffers(channelsPerBuffer: [1, 2], frames: 2) { buffer, _, channel in
            buffer == 0 ? -1 : Float32(channel + 5)
        }
        let output = Buffers(channelsPerBuffer: [2], frames: 2)

        AudioBufferCopy.copy(from: input.list.unsafePointer, to: output.list.unsafeMutablePointer, skipInputBuffers: 1)

        XCTAssertEqual(output.sample(buffer: 0, frame: 0, channel: 0), 5)
        XCTAssertEqual(output.sample(buffer: 0, frame: 0, channel: 1), 6)
    }

    func testCopiesOnlyFramesBothSidesHave() {
        let input = Buffers(channelsPerBuffer: [2], frames: 2) { _, _, _ in 1 }
        let output = Buffers(channelsPerBuffer: [2], frames: 4) { _, _, _ in 99 }

        AudioBufferCopy.copy(from: input.list.unsafePointer, to: output.list.unsafeMutablePointer)

        XCTAssertEqual(output.sample(buffer: 0, frame: 1, channel: 1), 1)
        XCTAssertEqual(output.sample(buffer: 0, frame: 2, channel: 0), 0)
        XCTAssertEqual(output.sample(buffer: 0, frame: 3, channel: 1), 0)
    }

    func testEmptyInputProducesSilence() {
        let input = Buffers(channelsPerBuffer: [], frames: 0)
        let output = Buffers(channelsPerBuffer: [2], frames: 2) { _, _, _ in 99 }

        AudioBufferCopy.copy(from: input.list.unsafePointer, to: output.list.unsafeMutablePointer)

        XCTAssertEqual(output.sample(buffer: 0, frame: 0, channel: 0), 0)
        XCTAssertEqual(output.sample(buffer: 0, frame: 1, channel: 1), 0)
    }

    func testStereoGoesToPreferredChannelPair() {
        let input = Buffers(channelsPerBuffer: [2], frames: 2) { _, _, channel in Float32(channel + 1) }
        let output = Buffers(channelsPerBuffer: [4], frames: 2) { _, _, _ in 99 }

        AudioBufferCopy.copy(from: input.list.unsafePointer, to: output.list.unsafeMutablePointer,
                             stereo: StereoPair(left: 2, right: 3))

        for frame in 0..<2 {
            XCTAssertEqual((0..<4).map { output.sample(buffer: 0, frame: frame, channel: $0) }, [0, 0, 1, 2])
        }
    }

    func testStereoPairAcrossNonInterleavedBuffersAndMono() {
        let input = Buffers(channelsPerBuffer: [1], frames: 1) { _, _, _ in 7 }
        let output = Buffers(channelsPerBuffer: [1, 1, 1], frames: 1)

        AudioBufferCopy.copy(from: input.list.unsafePointer, to: output.list.unsafeMutablePointer,
                             stereo: StereoPair(left: 1, right: 2))

        XCTAssertEqual((0..<3).map { output.sample(buffer: $0, frame: 0, channel: 0) }, [0, 7, 7])
    }

    func testPreferredStereoPairIsValidatedAgainstChannelCount() {
        XCTAssertEqual(StereoPair.preferred([3, 4], outputChannelCount: 8), StereoPair(left: 2, right: 3))
        XCTAssertEqual(StereoPair.preferred([1, 2], outputChannelCount: 2), .first)
        XCTAssertEqual(StereoPair.preferred([3, 4], outputChannelCount: 2), .first, "out of range")
        XCTAssertEqual(StereoPair.preferred([0, 1], outputChannelCount: 2), .first, "channel numbers are 1-based")
        XCTAssertEqual(StereoPair.preferred([], outputChannelCount: 2), .first)
    }

    func testDeviceInputStreamsAreSwitchedOffForTheIOProc() {
        XCTAssertEqual(ProcessRouter.inputStreamUsage(totalStreams: 3, deviceStreams: 2), [false, false, true])
        XCTAssertEqual(ProcessRouter.inputStreamUsage(totalStreams: 1, deviceStreams: 0), [true])
        XCTAssertEqual(ProcessRouter.inputStreamUsage(totalStreams: 1, deviceStreams: 5), [false])
    }

    func testStreamUsageStructLayout() {
        let proc = UnsafeMutableRawPointer(bitPattern: 0x1234)!
        ProcessRouter.withStreamUsage(ioProc: proc, streamIsOn: [false, true, true]) { data, size in
            let usage = data.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self).pointee
            XCTAssertEqual(usage.mIOProc, proc)
            XCTAssertEqual(usage.mNumberStreams, 3)
            let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
            let flags = (data + offset).assumingMemoryBound(to: UInt32.self)
            XCTAssertEqual([flags[0], flags[1], flags[2]], [0, 1, 1])
            XCTAssertEqual(Int(size), offset + 12)
        }
    }

    func testIOBlockSkipsDeviceInputBuffersCountingFromTheEnd() {
        // Device mic buffer first (with or without data), then the tap.
        let withMic = Buffers(channelsPerBuffer: [1, 2], frames: 1) { buffer, _, channel in buffer == 0 ? -9 : Float32(channel + 1) }
        let tapOnly = Buffers(channelsPerBuffer: [2], frames: 1) { _, _, channel in Float32(channel + 1) }
        let block = ProcessRouter.makeIOBlock(tapStreamCount: 1, stereo: .first, meter: nil)
        var time = AudioTimeStamp()
        for input in [withMic, tapOnly] {
            let output = Buffers(channelsPerBuffer: [2], frames: 1)
            block(&time, input.list.unsafePointer, &time, output.list.unsafeMutablePointer, &time)
            XCTAssertEqual([output.sample(buffer: 0, frame: 0, channel: 0), output.sample(buffer: 0, frame: 0, channel: 1)], [1, 2])
        }
    }

    func testPeakIsHighestAbsoluteSampleAcrossBuffers() {
        let output = Buffers(channelsPerBuffer: [1, 2], frames: 3) { buffer, frame, channel in
            buffer == 1 && frame == 2 && channel == 1 ? -0.75 : 0.25
        }
        XCTAssertEqual(AudioBufferCopy.peak(of: output.list.unsafeMutablePointer), 0.75)
    }

    func testPeakOfSilenceIsZero() {
        let output = Buffers(channelsPerBuffer: [2], frames: 4)
        XCTAssertEqual(AudioBufferCopy.peak(of: output.list.unsafeMutablePointer), 0)
    }
}

/// Core Audio and TCC call these blocks on their own threads. Swift 6 traps if a block is
/// main-actor isolated, which crashed the app on its first route; these tests would crash too.
final class OffMainThreadCallbackTests: XCTestCase {
    func testIOBlockRunsOnAnIOThread() {
        let meter = PeakMeter()
        nonisolated(unsafe) let block = ProcessRouter.makeIOBlock(tapStreamCount: 1, stereo: .first, meter: meter)
        let done = expectation(description: "io block ran")

        DispatchQueue(label: "test.io").async {
            let input = AudioBufferList.allocate(maximumBuffers: 1)
            let output = AudioBufferList.allocate(maximumBuffers: 1)
            let inSamples = UnsafeMutablePointer<Float32>.allocate(capacity: 4)
            let outSamples = UnsafeMutablePointer<Float32>.allocate(capacity: 4)
            inSamples.update(from: [0.1, -0.5, 0.2, 0.3], count: 4)
            input[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: inSamples)
            output[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: outSamples)
            var time = AudioTimeStamp()
            block(&time, input.unsafePointer, &time, output.unsafeMutablePointer, &time)
            inSamples.deallocate(); outSamples.deallocate()
            free(input.unsafeMutablePointer); free(output.unsafeMutablePointer)
            done.fulfill()
        }

        wait(for: [done], timeout: 5)
        XCTAssertEqual(meter.peak, 0.5)
    }

    func testPeakMeterRecordsFromManyThreads() {
        let meter = PeakMeter()
        DispatchQueue.concurrentPerform(iterations: 1000) { index in
            meter.record(Float32(index) / 1000)
        }
        XCTAssertGreaterThan(meter.peak, 0.9, "try-lock may skip a few updates, but not most")
        meter.reset()
        XCTAssertEqual(meter.peak, 0)
    }

    func testPermissionCallbackHopsToMain() {
        let done = expectation(description: "completion on main")
        nonisolated(unsafe) let callback = TCCAudioCapturePermission.makeRequestCallback { granted in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertTrue(granted)
            done.fulfill()
        }

        DispatchQueue.global().async { callback(true) }

        wait(for: [done], timeout: 5)
    }
}
