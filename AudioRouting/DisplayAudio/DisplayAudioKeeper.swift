import CoreAudio
import Foundation
import os

/// Notices a display whose audio engine is stuck (connecting another display does that on
/// macOS 27) and restarts its audio link, so the sound comes back without replugging anything.
///
/// Where only one display can play, it also prepares the displays nobody uses: the one that played
/// last owns the link, and starting another one would block for 10 s in silence. Restarting the
/// link of an idle display does not disturb the playing one and takes effect at its next start.
@MainActor
final class DisplayAudioKeeper {
    static let interval: TimeInterval = 0.5
    /// While no display plays there is nothing to check; Core Audio says when one starts. This is
    /// only a safety net.
    static let idleInterval: TimeInterval = 10
    /// An engine that is open but has not moved for this long is stuck (it normally moves every 0.26 s).
    static let stuckTime: TimeInterval = 1
    /// Waits after each restart in a row that did not help; the last one repeats.
    static let retryDelays: [TimeInterval] = [2, 5, 15, 60]

    private struct Watch {
        let device: AudioOutputDevice
        var transferCount: Int
        var stuckSince: TimeInterval?
        var restarts = 0
        var nextRestart: TimeInterval = 0
    }

    /// How long a change of devices may wait for idle displays to be prepared (it takes about 0.1 s).
    static let prepareTimeout: TimeInterval = 0.5

    private let displays: @MainActor () -> [AudioOutputDevice]
    private let competing: @MainActor () -> [AudioOutputDevice]
    private let hardware: DisplayAudioHardware
    private let scheduler: Scheduler
    /// Calls the handler whenever the device starts or stops; nil if that cannot be observed.
    typealias RunningObserver = @MainActor (_ device: AudioOutputDevice, _ handler: @escaping @MainActor () -> Void) -> AudioObservation?

    private let observeRunning: RunningObserver
    private var observations: [String: (objectID: AudioObjectID, observation: AudioObservation?)] = [:]
    private var isAsleep = false
    private let onRestart: @MainActor (_ deviceUID: String) -> Void
    private let onRestarted: @MainActor (_ deviceUID: String) -> Void
    private let onRecovered: @MainActor (_ deviceUID: String) -> Void
    private var watches: [String: Watch] = [:]
    private var isRestarting = false
    /// Displays whose next start will work, and the last sample of each.
    private var ready: [String: AudioObjectID] = [:]
    private var owner: String?
    private var lastSamples: [String: DisplayEngineSample] = [:]
    private var timer: ScheduledTask?
    private let logger = Logger(subsystem: "local.audiorouting", category: "DisplayAudio")

    /// `displays` are the ones that should be able to play now; `competing` are all connected
    /// displays if only one of them can play at a time.
    init(displays: @escaping @MainActor () -> [AudioOutputDevice],
         competing: @escaping @MainActor () -> [AudioOutputDevice] = { [] }, hardware: DisplayAudioHardware, scheduler: Scheduler,
         observeRunning: @escaping RunningObserver = { _, _ in nil },
         onRestart: @escaping @MainActor (_ deviceUID: String) -> Void = { _ in },
         onRestarted: @escaping @MainActor (_ deviceUID: String) -> Void = { _ in },
         onRecovered: @escaping @MainActor (_ deviceUID: String) -> Void) {
        self.displays = displays
        self.competing = competing
        self.hardware = hardware
        self.scheduler = scheduler
        self.observeRunning = observeRunning
        self.onRestart = onRestart
        self.onRestarted = onRestarted
        self.onRecovered = onRecovered
    }

    func start() {
        schedule(after: Self.interval)
    }

    private func schedule(after delay: TimeInterval) {
        timer?.cancel()
        timer = scheduler.schedule(after: delay) { [weak self] in
            guard let self else { return }
            isAsleep = check()
            schedule(after: isAsleep ? Self.idleInterval : Self.interval)
        }
    }

    private func runningChanged() {
        guard isAsleep, timer != nil else { return }
        isAsleep = false
        schedule(after: 0)
    }

    func stop() {
        timer?.cancel()
        timer = nil
        watches = [:]
        observations.values.forEach { $0.observation?.invalidate() }
        observations = [:]
    }

    /// Devices came or went, or the Mac woke: a display that could not be revived gets a fresh
    /// start, and idle displays are prepared before anything is started on them.
    func devicesChanged() {
        ready = [:]
        hardware.devicesChanged()
        let competing = competing()
        prepareIdleDisplays(competing, samples: samples(of: competing))
        hardware.waitForRestarts(timeout: Self.prepareTimeout)
        for uid in watches.keys {
            watches[uid]?.restarts = 0
            watches[uid]?.nextRestart = 0
        }
        if isAsleep { runningChanged() }
    }

    /// Sound is about to move to this display. Prepares it even if that was done before: another
    /// display may have started since the last check.
    /// - takesOver: another display has played until now. If this one is open all the same, it is
    ///   stuck (e.g. left over from a switch there and back), and starting it unprepared would
    ///   silence both for 10 s; so it is restarted like any stuck display.
    func prepare(_ device: AudioOutputDevice, takesOver: Bool = false) {
        guard competing().contains(device), let sample = hardware.sample(deviceUID: device.uid),
              takesOver || !sample.isRunning else { return }
        ready[device.uid] = device.objectID
        if sample.isRunning {
            logger.notice("\(device.name, privacy: .public): still open from before; restarting its link")
            onRestart(device.uid)
            hardware.restartLink(of: device) { [weak self] _ in self?.onRestarted(device.uid) }
        } else {
            hardware.restartLink(of: device) { _ in }
        }
        hardware.waitForRestarts(timeout: Self.prepareTimeout)
    }

    /// How long a switch waits for the display that is left; normally it takes about 0.05 s.
    static let idleTimeout: TimeInterval = 0.3

    func waitUntilIdle(_ deviceUID: String) {
        let deadline = ContinuousClock.now + .seconds(Self.idleTimeout)
        while hardware.sample(deviceUID: deviceUID)?.isRunning == true {
            guard ContinuousClock.now < deadline else {
                logger.notice("\(deviceUID, privacy: .public): still in use while the sound moves on")
                return
            }
            usleep(3_000)
        }
    }

    /// Returns true if nothing needs watching until a display starts playing.
    @discardableResult
    func check() -> Bool {
        let devices = displays()
        let competing = competing()
        let all = competing + devices.filter { device in !competing.contains { $0.uid == device.uid } }
        // Read once, used for both.
        let samples = samples(of: all)
        observe(all)
        let uids = Set(devices.map(\.uid))
        watches = watches.filter { uids.contains($0.key) }
        for device in devices { check(device, sample: samples[device.uid]) }
        prepareIdleDisplays(competing, samples: samples)
        return !isRestarting && all.allSatisfy { observations[$0.uid]?.observation != nil }
            && !samples.values.contains(where: \.isRunning)
    }

    private func samples(of devices: [AudioOutputDevice]) -> [String: DisplayEngineSample] {
        Dictionary(devices.compactMap { device in
            hardware.sample(deviceUID: device.uid).map { (device.uid, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }

    private func observe(_ devices: [AudioOutputDevice]) {
        for (uid, entry) in observations where !devices.contains(where: { $0.uid == uid && $0.objectID == entry.objectID }) {
            entry.observation?.discard()
            observations[uid] = nil
        }
        for device in devices where observations[device.uid] == nil {
            observations[device.uid] = (device.objectID, observeRunning(device) { [weak self] in self?.runningChanged() })
        }
    }

    private func prepareIdleDisplays(_ devices: [AudioOutputDevice], samples: [String: DisplayEngineSample]) {
        let played = devices.filter { device in
            guard let now = samples[device.uid], let last = lastSamples[device.uid] else { return false }
            return now.transferCount != last.transferCount && (now.isRunning || last.isRunning)
        }
        lastSamples = samples
        // Whatever played took the link from all others. If two did, the one still open came last.
        let stillOpen = played.filter { samples[$0.uid]?.isRunning == true }
        let last = played.count == 1 ? played.first : stillOpen.count == 1 ? stillOpen.first : nil
        if let last {
            if ready[last.uid] != last.objectID || owner != last.uid {
                ready = [last.uid: last.objectID]
                owner = last.uid
            }
        } else if played.count > 1 {
            ready = [:]
            owner = nil
        }
        for device in devices where ready[device.uid] != device.objectID && samples[device.uid]?.isRunning == false {
            ready[device.uid] = device.objectID
            hardware.restartLink(of: device) { _ in }
        }
    }

    private func check(_ device: AudioOutputDevice, sample: DisplayEngineSample?) {
        guard let sample else { return }
        guard var watch = watches[device.uid], watch.device.objectID == device.objectID else {
            watches[device.uid] = Watch(device: device, transferCount: sample.transferCount)
            return
        }
        defer { watches[device.uid] = watch }
        if sample.transferCount != watch.transferCount {
            watch.transferCount = sample.transferCount
            watch.stuckSince = nil
            if watch.restarts > 0 {
                watch.restarts = 0
                watch.nextRestart = 0
                owner = nil
                logger.notice("\(device.name, privacy: .public): audio runs again")
                let uid = device.uid
                scheduler.schedule(after: 0) { [weak self] in self?.onRecovered(uid) }
            }
            return
        }
        guard sample.isRunning else {
            // Nobody plays to it, so there is nothing to tell whether it works.
            watch.stuckSince = nil
            return
        }
        let now = scheduler.now
        let since = watch.stuckSince ?? now
        watch.stuckSince = since
        guard now - since >= Self.stuckTime, now >= watch.nextRestart, !isRestarting else { return }
        let delay = Self.retryDelays[min(watch.restarts, Self.retryDelays.count - 1)]
        watch.restarts += 1
        watch.nextRestart = now + delay
        watch.stuckSince = nil
        isRestarting = true
        logger.notice("\(device.name, privacy: .public): audio engine stuck; restarting its link (try \(watch.restarts, privacy: .public))")
        onRestart(device.uid)
        hardware.restartLink(of: device) { [weak self] _ in
            self?.isRestarting = false
            self?.onRestarted(device.uid)
        }
    }
}
