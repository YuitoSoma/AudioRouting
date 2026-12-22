import AudioToolbox
import CoreAudio
import Foundation
import os

/// What a route's process tap covers.
enum TapTarget: Equatable, Sendable {
    /// These processes (one app and its helpers).
    case processes([AudioObjectID])
    /// Every process except these and AudioRouting itself (the Mac-wide software volume).
    case allExcept([AudioObjectID])
}

/// Sends one app's audio to one output device:
/// process tap (original output muted) -> private aggregate device (output device + tap) -> IOProc
/// copying the tap's input to the device's output.
///
/// `stop()` destroys (in the background) the IOProc, the aggregate device and the tap, in that order. Leaked taps pile
/// up in the HAL, so every failure path in `start` also cleans up what it created. Both the tap and
/// the aggregate are private, so the HAL also removes them if this process dies.
@MainActor
final class ProcessRouter: ActiveAudioRoute {
    let bundleID: String
    let deviceUID: String
    private(set) var target: TapTarget
    /// Volume applied in the IOProc (1 = unchanged).
    let gain: GainRamp

    private(set) var tapID = AudioObjectID(kAudioObjectUnknown)
    private(set) var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private let tapUUID = UUID()
    /// The HAL accepted the tap, so it must be destroyed even if its ID is not known yet.
    private var tapCreated = false
    /// Peak level of the audio written to the device. Only measured when created with `metering`
    /// (self-test and integration tests): it costs a pass over every output buffer.
    let meter: PeakMeter?
    /// The output channels the stereo mixdown is written to.
    private(set) var stereo = StereoPair.first
    /// Leading input buffers that belong to the output device's own inputs (not the tap).
    private(set) var deviceInputStreamCount = 0
    /// Whether the output device's input streams were switched off for the IOProc.
    private(set) var deviceInputsDisabled = false

    private let onInterrupted: (@MainActor () -> Void)?
    private var healthObservations: [AudioObservation] = []
    private var pendingHealthCheck: DispatchWorkItem?
    nonisolated private static let logger = Logger(subsystem: "local.audiorouting", category: "ProcessRouter")
    private var logger: Logger { Self.logger }

    convenience init(
        bundleID: String,
        processObjectIDs: [AudioObjectID],
        device: AudioOutputDevice,
        metering: Bool = false,
        onInterrupted: (@MainActor () -> Void)? = nil
    ) throws {
        try self.init(bundleID: bundleID, target: .processes(processObjectIDs), device: device,
                      metering: metering, onInterrupted: onInterrupted)
    }

    init(
        bundleID: String,
        target: TapTarget,
        device: AudioOutputDevice,
        gain: Float32 = 1,
        settleTime: TimeInterval = 0,
        metering: Bool = false,
        onInterrupted: (@MainActor () -> Void)? = nil
    ) throws {
        self.bundleID = bundleID
        self.target = target
        deviceUID = device.uid
        let rate = (try? CoreAudioProperty.value(device.objectID, kAudioDevicePropertyNominalSampleRate, initial: Float64(0))) ?? 0
        self.gain = GainRamp(gain, start: StartFade(settleTime: settleTime, sampleRate: rate > 0 ? rate : 48000))
        meter = metering ? PeakMeter() : nil
        self.onInterrupted = onInterrupted
        do {
            try start(device: device)
        } catch {
            stop()
            throw error
        }
    }

    private func makeTapDescription(_ target: TapTarget) throws -> CATapDescription {
        let tap: CATapDescription
        switch target {
        case .processes(let ids):
            tap = CATapDescription(stereoMixdownOfProcesses: ids)
        case .allExcept(let ids):
            // AudioRouting's own output (this route and the per-app routes) must never be tapped:
            // the global tap would mute it and play it again, over and over.
            guard let own = Self.ownProcessObject() else {
                throw CoreAudioError(status: kAudioHardwareBadObjectError, operation: "find own audio process")
            }
            tap = CATapDescription(stereoGlobalTapButExcludeProcesses: Array(Set(ids + [own])).sorted())
        }
        tap.uuid = tapUUID
        tap.name = "AudioRouting \(bundleID)"
        tap.muteBehavior = .mutedWhenTapped
        tap.isPrivate = true
        return tap
    }

    /// This process's Core Audio process object (it exists once the process has talked to the HAL).
    static func ownProcessObject() -> AudioObjectID? {
        var pid = ProcessInfo.processInfo.processIdentifier
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = CoreAudioProperty.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object
        )
        guard status == noErr, object != kAudioObjectUnknown else { return nil }
        return object
    }

    private func start(device: AudioOutputDevice) throws {
        let tap = try makeTapDescription(target)
        try call("AudioHardwareCreateProcessTap") { AudioHardwareCreateProcessTap(tap, &tapID) }
        tapCreated = true
        // When the HAL is busy it can report success without an ID (after waiting about 1 s). The
        // tap exists; without its ID it could neither be updated nor destroyed.
        if tapID == kAudioObjectUnknown {
            guard let found = Self.findTap(uid: tapUUID.uuidString, timeout: 0.5) else {
                throw CoreAudioError(status: kAudioHardwareNotReadyError, operation: "find created tap")
            }
            logger.notice("\(self.bundleID, privacy: .public): tap created without an ID; found it by UID")
            tapID = found
        }

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AudioRouting \(bundleID)",
            kAudioAggregateDeviceUIDKey: AudioRoutingConstants.aggregateUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: device.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: device.uid],
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                ],
            ],
        ]
        try call("AudioHardwareCreateAggregateDevice") {
            AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        }
        guard aggregateID != kAudioObjectUnknown else {
            throw CoreAudioError(status: kAudioHardwareNotReadyError, operation: "find created aggregate")
        }

        deviceInputStreamCount = Self.streamCount(of: device.objectID, scope: kAudioObjectPropertyScopeInput)
        let aggregateInputStreams = Self.streamCount(of: aggregateID, scope: kAudioObjectPropertyScopeInput)
        // The tap's streams come after the device's own input streams.
        let tapStreamCount = max(1, aggregateInputStreams - deviceInputStreamCount)
        stereo = Self.preferredStereo(of: device.objectID)

        let ioBlock = Self.makeIOBlock(tapStreamCount: tapStreamCount, stereo: stereo, gain: gain, meter: meter)
        // No dispatch queue: the HAL calls the block directly on its real-time IO thread.
        try call("AudioDeviceCreateIOProcIDWithBlock") {
            AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil, ioBlock)
        }

        if deviceInputStreamCount > 0, aggregateInputStreams > deviceInputStreamCount, let ioProcID {
            deviceInputsDisabled = disableDeviceInputs(
                ioProcID: ioProcID, totalStreams: aggregateInputStreams, deviceStreams: deviceInputStreamCount
            )
        }

        try call("AudioDeviceStart") { AudioDeviceStart(aggregateID, ioProcID) }
        observeHealth()
        logger.info("routing \(self.bundleID, privacy: .public) -> \(self.deviceUID, privacy: .public) (stereo ch \(self.stereo.left + 1, privacy: .public)/\(self.stereo.right + 1, privacy: .public), device inputs \(self.deviceInputStreamCount, privacy: .public)\(self.deviceInputsDisabled ? " off" : "", privacy: .public))")
    }

    /// Changes which processes are tapped without destroying the tap or the aggregate device, so a
    /// new helper process joins the route with no gap and no audio leaking to the default output.
    /// For an `allExcept` route the IDs are the processes to leave out.
    func updateProcesses(_ processObjectIDs: [AudioObjectID]) throws {
        guard tapID != kAudioObjectUnknown else {
            throw CoreAudioError(status: kAudioHardwareBadObjectError, operation: "update tap")
        }
        let newTarget: TapTarget
        switch target {
        case .processes: newTarget = .processes(processObjectIDs)
        case .allExcept: newTarget = .allExcept(processObjectIDs)
        }
        let tap = try makeTapDescription(newTarget)
        var address = CoreAudioProperty.address(kAudioTapPropertyDescription)
        var reference = Unmanaged.passUnretained(tap)
        try call("set kAudioTapPropertyDescription") {
            AudioObjectSetPropertyData(
                tapID, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size), &reference
            )
        }
        target = newTarget
        logger.info("\(self.bundleID, privacy: .public): tap now covers \(processObjectIDs.count, privacy: .public) processes")
    }

    /// The processes the tap currently covers, as the HAL reports them (diagnostics and tests).
    func tappedProcesses() -> [AudioObjectID]? {
        guard tapID != kAudioObjectUnknown else { return nil }
        var address = CoreAudioProperty.address(kAudioTapPropertyDescription)
        var size = UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size)
        var reference: Unmanaged<CATapDescription>?
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &reference)
        guard status == noErr, let tap = reference?.takeRetainedValue() else { return nil }
        return tap.processes
    }

    func setGain(_ value: Float32) {
        gain.set(value)
    }

    var hasRunIO: Bool { gain.hasRun }

    /// True while the aggregate device exists and its IO is running.
    var isHealthy: Bool {
        guard aggregateID != kAudioObjectUnknown else { return false }
        do {
            let alive = try CoreAudioProperty.value(aggregateID, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0))
            let running = try CoreAudioProperty.value(aggregateID, kAudioDevicePropertyDeviceIsRunningSomewhere, initial: UInt32(0))
            return alive != 0 && running != 0
        } catch {
            logger.error("\(self.bundleID, privacy: .public): health check: \(error, privacy: .public)")
            return false
        }
    }

    /// Reports the route as interrupted when the aggregate dies or its IO stops (e.g. the HAL
    /// stopped it after sleep or a device reset). A stop is checked again after a short delay, so a
    /// brief restart of the IO (format change) does not tear the route down.
    private func observeHealth() {
        guard onInterrupted != nil else { return }
        healthObservations = [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyDeviceIsRunningSomewhere]
            .compactMap { selector in
                CoreAudioProperty.listen(aggregateID, selector) { [weak self] in
                    self?.scheduleHealthCheck()
                }
            }
    }

    private func scheduleHealthCheck() {
        guard pendingHealthCheck == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingHealthCheck = nil
                guard self.aggregateID != kAudioObjectUnknown, !self.isHealthy else { return }
                self.logger.error("\(self.bundleID, privacy: .public): aggregate IO stopped; reporting interruption")
                self.onInterrupted?()
            }
        }
        pendingHealthCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    /// Core Audio calls that failed while this route was torn down, for diagnostics. Complete once
    /// `waitForTeardowns` returned true.
    var teardownErrors: [CoreAudioError] { teardownLog.withLock { $0 } }
    private let teardownLog = OSAllocatedUnfairLock<[CoreAudioError]>(initialState: [])

    /// The Core Audio objects of a stopped route, handed to the teardown queue.
    private struct Teardown: @unchecked Sendable {
        let name: String
        let aggregateID: AudioObjectID
        let tapID: AudioObjectID
        let tapUID: String
        let ioProcID: AudioDeviceIOProcID?
        let gain: GainRamp
        let log: OSAllocatedUnfairLock<[CoreAudioError]>
    }

    /// AudioDeviceStop can block for up to 10 s when the output device hangs, so teardown runs off
    /// the main thread. Concurrent, so one hanging device does not keep other routes alive.
    nonisolated private static let teardownQueue = DispatchQueue(
        label: "local.audiorouting.teardown", qos: .userInitiated, attributes: .concurrent
    )
    nonisolated private static let teardownGroup = DispatchGroup()

    /// Waits for the routes stopped so far (on quit, and in tests). False if it timed out; the HAL
    /// then removes the private tap and aggregate when the process exits.
    @discardableResult
    nonisolated static func waitForTeardowns(timeout: TimeInterval) -> Bool {
        teardownGroup.wait(timeout: .now() + timeout) == .success
    }

    /// The fade-out takes one or two IO cycles (about 10 ms each); never wait longer than this.
    nonisolated private static let fadeOutTimeout: TimeInterval = 0.06

    /// Safe to call more than once. Returns at once; the sound fades out, so it does not break off
    /// with a click, and the Core Audio objects go away shortly after.
    func stop() {
        pendingHealthCheck?.cancel()
        pendingHealthCheck = nil
        healthObservations.forEach { $0.invalidate() }
        healthObservations = []
        guard aggregateID != kAudioObjectUnknown || tapCreated else { return }
        gain.set(0)
        let work = Teardown(name: bundleID, aggregateID: aggregateID, tapID: tapID,
                            tapUID: tapUUID.uuidString, ioProcID: ioProcID, gain: gain, log: teardownLog)
        ioProcID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        tapCreated = false
        Self.teardownQueue.async(group: Self.teardownGroup) { Self.tearDown(work) }
    }

    nonisolated private static func tearDown(_ work: Teardown) {
        func record(_ operation: String, _ body: () -> OSStatus) {
            let status = timed(work.name, operation, body)
            guard status != noErr else { return }
            let error = CoreAudioError(status: status, operation: operation)
            work.log.withLock { $0.append(error) }
            logger.error("\(work.name, privacy: .public): \(error, privacy: .public)")
        }
        if let ioProcID = work.ioProcID {
            let deadline = ContinuousClock.now + .seconds(fadeOutTimeout)
            while work.gain.hasRun, !work.gain.isSilent, ContinuousClock.now < deadline { usleep(2_000) }
            record("AudioDeviceStop") { AudioDeviceStop(work.aggregateID, ioProcID) }
            record("AudioDeviceDestroyIOProcID") { AudioDeviceDestroyIOProcID(work.aggregateID, ioProcID) }
        }
        if work.aggregateID != kAudioObjectUnknown {
            record("AudioHardwareDestroyAggregateDevice") { AudioHardwareDestroyAggregateDevice(work.aggregateID) }
        }
        let tapID = work.tapID != kAudioObjectUnknown ? work.tapID : findTap(uid: work.tapUID, timeout: 5)
        if let tapID {
            record("AudioHardwareDestroyProcessTap") { AudioHardwareDestroyProcessTap(tapID) }
        }
    }

    /// The display driver's buffer holds 0.256 s, and a stopped output may still play what is in it.
    nonisolated static let drainTime: TimeInterval = 0.28

    /// Stops the routes and waits until their devices are stopped (normally about 0.05 s).
    static func finish(_ routers: [ProcessRouter], draining: Bool) {
        guard !routers.isEmpty else { return }
        if draining {
            routers.forEach { $0.setGain(0) }
            Thread.sleep(forTimeInterval: drainTime)
        }
        routers.forEach { $0.stop() }
        if !waitForTeardowns(timeout: 0.3) { logger.notice("routes still stopping; going on without waiting") }
    }

    nonisolated private static func findTap(uid: String, timeout: TimeInterval) -> AudioObjectID? {
        let deadline = ContinuousClock.now + .seconds(timeout)
        repeat {
            if let tap = CoreAudioProperty.object(uid: uid, kAudioHardwarePropertyTranslateUIDToTap) { return tap }
            Thread.sleep(forTimeInterval: 0.02)
        } while ContinuousClock.now < deadline
        return nil
    }

    /// Logs HAL calls that stall, so hangs can be traced.
    nonisolated private static func timed(_ name: String, _ operation: String, _ body: () -> OSStatus) -> OSStatus {
        let start = ContinuousClock.now
        let status = body()
        let elapsed = ContinuousClock.now - start
        if elapsed > .milliseconds(200) {
            logger.warning("\(name, privacy: .public): \(operation, privacy: .public) took \(elapsed, privacy: .public) (status \(status, privacy: .public))")
        }
        return status
    }

    /// Built outside the main actor on purpose: a closure written inside this @MainActor class
    /// would be main-actor isolated, and Swift 6 traps when the HAL calls it on its IO thread.
    ///
    /// The tap's streams are the last `tapStreamCount` input buffers. Counting from the end works
    /// whether the HAL passes the disabled device-input buffers (with no data) or leaves them out.
    nonisolated static func makeIOBlock(tapStreamCount: Int, stereo: StereoPair, gain: GainRamp = GainRamp(), meter: PeakMeter?) -> AudioDeviceIOBlock {
        { _, input, _, output, _ in
            let skip = max(0, Int(input.pointee.mNumberBuffers) - tapStreamCount)
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            let frames = buffers.first.map { Int($0.mDataByteSize) / (MemoryLayout<Float32>.size * max(Int($0.mNumberChannels), 1)) } ?? 0
            let (from, to) = gain.next(frames: frames, hasSound: AudioBufferCopy.hasSound(input, skipInputBuffers: skip))
            AudioBufferCopy.render(from: input, to: output, skipInputBuffers: skip, stereo: stereo, gainFrom: from, gainTo: to)
            if let meter {
                meter.record(AudioBufferCopy.peak(of: output))
            }
        }
    }

    private func call(_ operation: String, _ body: () -> OSStatus) throws {
        let status = Self.timed(bundleID, operation, body)
        guard status == noErr else { throw CoreAudioError(status: status, operation: operation) }
    }

    /// Tells the HAL this IOProc does not use the output device's own input streams (e.g. a
    /// headset's microphone), so the aggregate does not open the microphone. Non-fatal on failure.
    private func disableDeviceInputs(ioProcID: AudioDeviceIOProcID, totalStreams: Int, deviceStreams: Int) -> Bool {
        let usage = Self.inputStreamUsage(totalStreams: totalStreams, deviceStreams: deviceStreams)
        let status = Self.withStreamUsage(ioProc: unsafeBitCast(ioProcID, to: UnsafeMutableRawPointer.self), streamIsOn: usage) { data, size in
            var address = CoreAudioProperty.address(kAudioDevicePropertyIOProcStreamUsage, scope: kAudioObjectPropertyScopeInput)
            return AudioObjectSetPropertyData(aggregateID, &address, 0, nil, size, data)
        }
        if status != noErr {
            logger.warning("\(self.bundleID, privacy: .public): could not turn off device inputs: \(CoreAudioError.statusCode(status), privacy: .public)")
        }
        return status == noErr
    }

    /// On/off per aggregate input stream: the device's own inputs first (off), then the tap's (on).
    nonisolated static func inputStreamUsage(totalStreams: Int, deviceStreams: Int) -> [Bool] {
        let off = min(max(deviceStreams, 0), max(totalStreams, 0))
        return Array(repeating: false, count: off) + Array(repeating: true, count: max(totalStreams, 0) - off)
    }

    /// Lays out an `AudioHardwareIOProcStreamUsage` (a variable-length C struct) and passes it to `body`.
    nonisolated static func withStreamUsage<R>(
        ioProc: UnsafeMutableRawPointer, streamIsOn: [Bool],
        _ body: (UnsafeMutableRawPointer, UInt32) -> R
    ) -> R {
        let flagsOffset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        let size = max(MemoryLayout<AudioHardwareIOProcStreamUsage>.size, flagsOffset + MemoryLayout<UInt32>.stride * streamIsOn.count)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let usage = raw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usage.pointee.mIOProc = ioProc
        usage.pointee.mNumberStreams = UInt32(streamIsOn.count)
        let flags = (raw + flagsOffset).assumingMemoryBound(to: UInt32.self)
        for (index, on) in streamIsOn.enumerated() {
            flags[index] = on ? 1 : 0
        }
        return body(raw, UInt32(flagsOffset + MemoryLayout<UInt32>.stride * streamIsOn.count))
    }

    private static func streamCount(of device: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        let streams: [AudioStreamID] = (try? CoreAudioProperty.array(device, kAudioDevicePropertyStreams, scope: scope)) ?? []
        return streams.count
    }

    /// The device's preferred stereo pair, checked against its output channel count.
    private static func preferredStereo(of device: AudioObjectID) -> StereoPair {
        let preferred: [UInt32] = (try? CoreAudioProperty.array(
            device, kAudioDevicePropertyPreferredChannelsForStereo, scope: kAudioObjectPropertyScopeOutput
        )) ?? []
        return StereoPair.preferred(preferred, outputChannelCount: outputChannelCount(of: device))
    }

    private static func outputChannelCount(of device: AudioObjectID) -> Int {
        let bytes: [UInt8] = (try? CoreAudioProperty.array(
            device, kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput
        )) ?? []
        guard bytes.count >= MemoryLayout<AudioBufferList>.size else { return 0 }
        return bytes.withUnsafeBytes { raw -> Int in
            // Copy into aligned storage before reading it as an AudioBufferList.
            let aligned = UnsafeMutableRawPointer.allocate(byteCount: raw.count, alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { aligned.deallocate() }
            aligned.copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            let list = UnsafeMutableAudioBufferListPointer(aligned.assumingMemoryBound(to: AudioBufferList.self))
            let maxBuffers = (raw.count - MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!) / MemoryLayout<AudioBuffer>.stride
            return list.prefix(maxBuffers).reduce(0) { $0 + Int($1.mNumberChannels) }
        }
    }
}

/// How a new route comes in: silent while the output settles, then a short fade starting with the
/// first sound. Without it the sound starts in the middle of a wave, and a display whose audio
/// link was just set up may not have locked on to the signal yet.
struct StartFade: Equatable, Sendable {
    static let fadeTime: TimeInterval = 0.03
    /// Sound that starts later than this after the route did is the app's own start; it is not touched.
    static let waitTime: TimeInterval = 2

    static let none = StartFade(settleFrames: 0, waitFrames: 0, fadeFrames: 0)

    var settleFrames: Int
    var waitFrames: Int
    let fadeFrames: Int
    private(set) var fadedFrames = 0

    init(settleFrames: Int, waitFrames: Int, fadeFrames: Int) {
        self.settleFrames = settleFrames
        self.waitFrames = waitFrames
        self.fadeFrames = fadeFrames
    }

    init(settleTime: TimeInterval, sampleRate: Double) {
        self.init(settleFrames: Int(settleTime * sampleRate), waitFrames: Int(Self.waitTime * sampleRate), fadeFrames: Int(Self.fadeTime * sampleRate))
    }

    var isDone: Bool { fadedFrames >= fadeFrames }

    /// The share of the volume reached at the end of this IO cycle (0...1).
    mutating func next(frames: Int, hasSound: () -> Bool) -> Float32 {
        if settleFrames > 0 {
            settleFrames -= frames
            return 0
        }
        if fadedFrames == 0, waitFrames > 0, !hasSound() {
            waitFrames -= frames
            // Nothing played: no fade any more.
            if waitFrames <= 0 { fadedFrames = fadeFrames }
            return waitFrames <= 0 ? 1 : 0
        }
        fadedFrames = min(fadeFrames, fadedFrames + max(frames, 1))
        return isDone ? 1 : Float32(fadedFrames) / Float32(fadeFrames)
    }
}

/// A volume set from the main thread and applied on the real-time IO thread. Each IO cycle ramps
/// from the last applied value to the current one, so a change does not click.
final class GainRamp: Sendable {
    private struct State: Sendable {
        var target: Float32
        var applied: Float32
        var start: StartFade
        var hasRun = false
        var isSilent = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(_ value: Float32 = 1, start: StartFade = .none) {
        let clamped = GainRamp.clamp(value)
        state = OSAllocatedUnfairLock(initialState: State(target: clamped, applied: start.isDone ? clamped : 0, start: start))
    }

    var target: Float32 { state.withLock { $0.target } }

    /// Whether any IO cycle has run.
    var hasRun: Bool { state.withLock { $0.hasRun } }

    /// Whether the last IO cycle was silent from beginning to end.
    var isSilent: Bool { state.withLock { $0.isSilent } }

    func set(_ value: Float32) {
        let clamped = Self.clamp(value)
        state.withLock { $0.target = clamped }
    }

    /// The gain at the start and at the end of this IO cycle. The lock is held only for a copy
    /// (and, until the route's first sound, a look at the input). `hasSound` is asked only then.
    func next(frames: Int = 0, hasSound: @autoclosure () -> Bool = true) -> (from: Float32, to: Float32) {
        state.withLockUnchecked { state in
            let from = state.applied
            let share = state.start.isDone ? 1 : state.start.next(frames: frames, hasSound: hasSound)
            state.applied = state.target * share
            state.hasRun = true
            state.isSilent = from == 0 && state.applied == 0
            return (from, state.applied)
        }
    }

    private static func clamp(_ value: Float32) -> Float32 {
        value.isFinite ? min(max(value, 0), 1) : 1
    }
}

/// Highest absolute sample level seen since the last `reset()`, written from the real-time IO
/// thread and read from the main thread. The IO side only ever *tries* the lock, so it never
/// blocks; a skipped update is harmless for a level indicator.
final class PeakMeter: Sendable {
    private let level = OSAllocatedUnfairLock<Float32>(initialState: 0)

    init() {}

    var peak: Float32 { level.withLock { $0 } }
    func reset() { level.withLock { $0 = 0 } }
    func record(_ value: Float32) {
        _ = level.withLockIfAvailable { current in
            if value > current { current = value }
        }
    }
}

@MainActor
struct ProcessRouterFactory: AudioRouteFactory {
    func startRoute(
        bundleID: String, processObjectIDs: [AudioObjectID], device: AudioOutputDevice, gain: Float32, settleTime: TimeInterval,
        onInterrupted: @escaping @MainActor () -> Void
    ) throws -> ActiveAudioRoute {
        try ProcessRouter(bundleID: bundleID, target: .processes(processObjectIDs), device: device,
                          gain: gain, settleTime: settleTime, onInterrupted: onInterrupted)
    }

    func startVolumeRoute(
        excluding processObjectIDs: [AudioObjectID], device: AudioOutputDevice, gain: Float32, settleTime: TimeInterval,
        onInterrupted: @escaping @MainActor () -> Void
    ) throws -> ActiveAudioRoute {
        try ProcessRouter(bundleID: SoftwareVolume.routeName, target: .allExcept(processObjectIDs), device: device,
                          gain: gain, settleTime: settleTime, onInterrupted: onInterrupted)
    }

    func holdSound() throws -> SoundHold { try MutingTap() }

    func finish(_ routes: [ActiveAudioRoute], draining: Bool) {
        ProcessRouter.finish(routes.compactMap { $0 as? ProcessRouter }, draining: draining)
    }
}

/// A tap that mutes every other process and that nobody reads. It needs no output device.
@MainActor
final class MutingTap: SoundHold {
    private(set) var tapID = AudioObjectID(kAudioObjectUnknown)

    init() throws {
        guard let own = ProcessRouter.ownProcessObject() else {
            throw CoreAudioError(status: kAudioHardwareBadObjectError, operation: "find own audio process")
        }
        let tap = CATapDescription(stereoGlobalTapButExcludeProcesses: [own])
        tap.name = "AudioRouting hold"
        tap.muteBehavior = .muted
        tap.isPrivate = true
        let status = AudioHardwareCreateProcessTap(tap, &tapID)
        guard status == noErr, tapID != kAudioObjectUnknown else {
            throw CoreAudioError(status: status, operation: "create muting tap")
        }
    }

    func release() {
        guard tapID != kAudioObjectUnknown else { return }
        AudioHardwareDestroyProcessTap(tapID)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }
}
