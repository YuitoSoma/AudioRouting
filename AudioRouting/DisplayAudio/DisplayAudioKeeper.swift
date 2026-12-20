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
         onRestart: @escaping @MainActor (_ deviceUID: String) -> Void = { _ in },
         onRestarted: @escaping @MainActor (_ deviceUID: String) -> Void = { _ in },
         onRecovered: @escaping @MainActor (_ deviceUID: String) -> Void) {
        self.displays = displays
        self.competing = competing
        self.hardware = hardware
        self.scheduler = scheduler
        self.onRestart = onRestart
        self.onRestarted = onRestarted
        self.onRecovered = onRecovered
    }

    func start() {
        timer?.cancel()
        timer = scheduler.schedule(after: Self.interval) { [weak self] in
            self?.check()
            self?.start()
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        watches = [:]
    }

    /// Devices came or went, or the Mac woke: a display that could not be revived gets a fresh
    /// start, and idle displays are prepared before anything is started on them.
    func devicesChanged() {
        ready = [:]
        prepareIdleDisplays()
        hardware.waitForRestarts(timeout: Self.prepareTimeout)
        for uid in watches.keys {
            watches[uid]?.restarts = 0
            watches[uid]?.nextRestart = 0
        }
    }

    /// Sound is about to move to this display. Prepares it even if that was done before: another
    /// display may have started since the last check.
    func prepare(_ device: AudioOutputDevice) {
        guard competing().contains(device), hardware.sample(deviceUID: device.uid)?.isRunning == false else { return }
        ready[device.uid] = device.objectID
        hardware.restartLink(of: device) { _ in }
        hardware.waitForRestarts(timeout: Self.prepareTimeout)
    }

    func check() {
        let devices = displays()
        let uids = Set(devices.map(\.uid))
        watches = watches.filter { uids.contains($0.key) }
        for device in devices { check(device) }
        prepareIdleDisplays()
    }

    private func prepareIdleDisplays() {
        let devices = competing()
        let samples = Dictionary(devices.compactMap { device in
            hardware.sample(deviceUID: device.uid).map { (device.uid, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let played = devices.filter { device in
            guard let now = samples[device.uid], let last = lastSamples[device.uid] else { return false }
            return now.transferCount != last.transferCount && (now.isRunning || last.isRunning)
        }
        lastSamples = samples
        // Whatever played took the link from all others. With two, the order is unknown.
        if played.count == 1, ready[played[0].uid] != played[0].objectID || owner != played[0].uid {
            ready = [played[0].uid: played[0].objectID]
            owner = played[0].uid
        } else if played.count > 1 {
            ready = [:]
            owner = nil
        }
        for device in devices where ready[device.uid] != device.objectID && samples[device.uid]?.isRunning == false {
            ready[device.uid] = device.objectID
            hardware.restartLink(of: device) { _ in }
        }
    }

    private func check(_ device: AudioOutputDevice) {
        guard let sample = hardware.sample(deviceUID: device.uid) else { return }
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
