import CoreAudio
@testable import AudioRouting

/// In-memory AudioSystem. Mutate the properties, then call `notifyDevices()` / `notifyProcesses()`.
@MainActor
final class MockAudioSystem: AudioSystem {
    var devices: [AudioOutputDevice] = []
    var defaultUID: String?
    var processes: [AudioProcess] = []

    private var deviceHandlers: [Int: @MainActor () -> Void] = [:]
    private var processHandlers: [Int: @MainActor () -> Void] = [:]
    private var restartHandlers: [Int: @MainActor () -> Void] = [:]
    private var nextToken = 0

    var deviceObserverCount: Int { deviceHandlers.count }
    var processObserverCount: Int { processHandlers.count }
    private(set) var processReads = 0
    private(set) var deviceReads = 0

    func outputDevices() -> [AudioOutputDevice] { deviceReads += 1; return devices }
    func defaultOutputDeviceUID() -> String? { defaultUID }
    private(set) var defaultChanges: [String] = []
    func setDefaultOutputDevice(_ device: AudioOutputDevice) -> Bool {
        defaultUID = device.uid
        defaultChanges.append(device.uid)
        return true
    }
    var systemSoundUID: String?
    func systemSoundDeviceUID() -> String? { systemSoundUID }
    func setSystemSoundDevice(_ device: AudioOutputDevice) -> Bool {
        systemSoundUID = device.uid
        return true
    }
    func audioProcesses() -> [AudioProcess] { processReads += 1; return processes }

    func observeDevices(_ handler: @escaping @MainActor () -> Void) -> AudioObservation {
        let token = takeToken()
        deviceHandlers[token] = handler
        return AudioObservation { [weak self] in
            MainActor.assumeIsolated { self?.deviceHandlers[token] = nil }
        }
    }

    func observeProcesses(_ handler: @escaping @MainActor () -> Void) -> AudioObservation {
        let token = takeToken()
        processHandlers[token] = handler
        return AudioObservation { [weak self] in
            MainActor.assumeIsolated { self?.processHandlers[token] = nil }
        }
    }

    func observeServiceRestart(_ handler: @escaping @MainActor () -> Void) -> AudioObservation {
        let token = takeToken()
        restartHandlers[token] = handler
        return AudioObservation { [weak self] in
            MainActor.assumeIsolated { self?.restartHandlers[token] = nil }
        }
    }

    func notifyServiceRestart() { restartHandlers.values.forEach { $0() } }

    func notifyDevices() { deviceHandlers.values.forEach { $0() } }
    func notifyProcesses() { processHandlers.values.forEach { $0() } }

    private func takeToken() -> Int {
        nextToken += 1
        return nextToken
    }
}

extension AudioOutputDevice {
    static func mock(_ id: AudioObjectID, _ uid: String, _ name: String? = nil, hasVolumeControl: Bool = true, isDisplay: Bool = false) -> AudioOutputDevice {
        AudioOutputDevice(objectID: id, uid: uid, name: name ?? uid, hasVolumeControl: hasVolumeControl, isDisplay: isDisplay)
    }
}

extension AudioProcess {
    static func mock(_ id: AudioObjectID, pid: pid_t, _ bundleID: String, playing: Bool = true) -> AudioProcess {
        AudioProcess(objectID: id, pid: pid, bundleID: bundleID, isRunningOutput: playing)
    }
}

/// Records route starts/stops instead of touching Core Audio.
@MainActor
final class MockRouteFactory: AudioRouteFactory {
    final class Route: ActiveAudioRoute {
        let bundleID: String
        let deviceUID: String
        private(set) var processObjectIDs: [AudioObjectID]
        private(set) var isStopped = false
        private(set) var updateCount = 0
        private(set) var gain: Float32
        var settleTime: TimeInterval = 0
        var failUpdate = false
        var hasRunIO = true
        let interrupt: @MainActor () -> Void
        /// Order in which routes were started and stopped, shared with the factory.
        private let log: (String) -> Void

        init(bundleID: String, deviceUID: String, processObjectIDs: [AudioObjectID], gain: Float32 = 1,
             interrupt: @escaping @MainActor () -> Void, log: @escaping (String) -> Void) {
            self.gain = gain
            self.bundleID = bundleID
            self.deviceUID = deviceUID
            self.processObjectIDs = processObjectIDs
            self.interrupt = interrupt
            self.log = log
        }

        func stop() {
            if !isStopped { log("stop \(bundleID) \(deviceUID)") }
            isStopped = true
        }

        func updateProcesses(_ processObjectIDs: [AudioObjectID]) throws {
            if failUpdate { throw Failure() }
            updateCount += 1
            self.processObjectIDs = processObjectIDs
        }

        func setGain(_ gain: Float32) {
            if gain == 0, self.gain != 0 { log("mute \(bundleID) \(deviceUID)") }
            self.gain = gain
        }
    }

    struct Failure: Error {}

    final class Hold: SoundHold {
        let onRelease: () -> Void
        init(onRelease: @escaping () -> Void) { self.onRelease = onRelease }
        func release() { onRelease() }
    }

    var failHold = false

    func holdSound() throws -> SoundHold {
        if failHold { throw Failure() }
        events.append("hold")
        return Hold { [weak self] in self?.events.append("release") }
    }

    func finish(_ routes: [ActiveAudioRoute], draining: Bool) {
        if draining { routes.forEach { $0.setGain(0) } }
        routes.forEach { $0.stop() }
    }

    private(set) var started: [Route] = []
    private(set) var events: [String] = [] {
        didSet { if let last = events.last { onEvent?(last) } }
    }
    /// Called for each event as it happens.
    var onEvent: (@MainActor (String) -> Void)?
    private(set) var startAttempts = 0
    var failingDeviceUIDs: Set<String> = []
    var failVolumeRoute = false
    var failUpdates = false

    /// Running per-app routes (the software volume route is listed in `runningVolume`).
    var running: [Route] { started.filter { !$0.isStopped && $0.bundleID != SoftwareVolume.routeName } }
    var runningVolume: [Route] { started.filter { !$0.isStopped && $0.bundleID == SoftwareVolume.routeName } }

    func startRoute(
        bundleID: String, processObjectIDs: [AudioObjectID], device: AudioOutputDevice, gain: Float32, settleTime: TimeInterval,
        onInterrupted: @escaping @MainActor () -> Void
    ) throws -> ActiveAudioRoute {
        startAttempts += 1
        if failingDeviceUIDs.contains(device.uid) { throw Failure() }
        let route = Route(bundleID: bundleID, deviceUID: device.uid, processObjectIDs: processObjectIDs, gain: gain,
                          interrupt: onInterrupted, log: { [weak self] in self?.events.append($0) })
        route.failUpdate = failUpdates
        route.settleTime = settleTime
        events.append("start \(bundleID) \(device.uid)")
        started.append(route)
        return route
    }

    func startVolumeRoute(
        excluding processObjectIDs: [AudioObjectID], device: AudioOutputDevice, gain: Float32, settleTime: TimeInterval,
        onInterrupted: @escaping @MainActor () -> Void
    ) throws -> ActiveAudioRoute {
        startAttempts += 1
        if failVolumeRoute { throw Failure() }
        let route = Route(bundleID: SoftwareVolume.routeName, deviceUID: device.uid, processObjectIDs: processObjectIDs,
                          gain: gain, interrupt: onInterrupted, log: { [weak self] in self?.events.append($0) })
        route.failUpdate = failUpdates
        route.settleTime = settleTime
        events.append("start \(SoftwareVolume.routeName) \(device.uid)")
        started.append(route)
        return route
    }
}

@MainActor
final class MockPermission: AudioCapturePermission {
    var status: AudioCapturePermissionStatus
    var grantOnRequest = true
    private(set) var requestCount = 0

    init(_ status: AudioCapturePermissionStatus) {
        self.status = status
    }

    func request(_ completion: @escaping @MainActor (Bool) -> Void) {
        requestCount += 1
        if grantOnRequest { status = .authorized }
        completion(grantOnRequest)
    }
}

final class MemorySettingsStore: SettingsStore {
    var stored = AppRoutingSettings()
    private(set) var saveCount = 0

    func load() -> AppRoutingSettings { stored }
    func save(_ settings: AppRoutingSettings) {
        stored = settings
        saveCount += 1
    }
}

@MainActor
final class MockLoginItemService: LoginItemService {
    struct Failure: Error {}

    var status: LoginItemStatus = .disabled
    var statusAfterRegister: LoginItemStatus = .enabled
    var failNext = false
    private(set) var openedSettings = false

    func register() throws {
        if failNext { failNext = false; throw Failure() }
        status = statusAfterRegister
    }

    func unregister() throws {
        if failNext { failNext = false; throw Failure() }
        status = .disabled
    }

    func openSystemSettings() { openedSettings = true }
}

/// A scheduler whose clock only moves when the test calls `advance(by:)`.
@MainActor
final class ManualScheduler: Scheduler {
    private struct Entry {
        let id: Int
        let fireAt: TimeInterval
        let action: @MainActor () -> Void
    }

    private(set) var now: TimeInterval = 1000
    private var entries: [Entry] = []
    private var nextID = 0

    var pendingCount: Int { entries.count }
    /// Delays of the pending tasks, from now, soonest first.
    var pendingDelays: [TimeInterval] { entries.map { $0.fireAt - now }.sorted() }

    @discardableResult
    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor @Sendable () -> Void) -> ScheduledTask {
        nextID += 1
        let id = nextID
        entries.append(Entry(id: id, fireAt: now + delay, action: action))
        return ScheduledTask { [weak self] in
            MainActor.assumeIsolated { self?.entries.removeAll { $0.id == id } }
        }
    }

    /// Moves the clock forward, running every task that comes due, in order.
    func advance(by seconds: TimeInterval) {
        let target = now + seconds
        while let next = entries.filter({ $0.fireAt <= target }).min(by: { ($0.fireAt, $0.id) < ($1.fireAt, $1.id) }) {
            entries.removeAll { $0.id == next.id }
            now = max(now, next.fireAt)
            next.action()
        }
        now = target
    }
}
