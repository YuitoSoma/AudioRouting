import Foundation
import os

/// Notices a display whose audio engine is stuck (connecting another display does that on
/// macOS 27) and restarts its audio link, so the sound comes back without replugging anything.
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

    private let displays: @MainActor () -> [AudioOutputDevice]
    private let hardware: DisplayAudioHardware
    private let scheduler: Scheduler
    private let onRestart: @MainActor (_ deviceUID: String) -> Void
    private let onRecovered: @MainActor (_ deviceUID: String) -> Void
    private var watches: [String: Watch] = [:]
    private var isRestarting = false
    private var timer: ScheduledTask?
    private let logger = Logger(subsystem: "local.audiorouting", category: "DisplayAudio")

    /// `displays` are the ones that should be able to play now.
    init(displays: @escaping @MainActor () -> [AudioOutputDevice], hardware: DisplayAudioHardware, scheduler: Scheduler,
         onRestart: @escaping @MainActor (_ deviceUID: String) -> Void = { _ in },
         onRecovered: @escaping @MainActor (_ deviceUID: String) -> Void) {
        self.displays = displays
        self.hardware = hardware
        self.scheduler = scheduler
        self.onRestart = onRestart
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

    /// Devices came or went: a display that could not be revived gets a fresh start.
    func devicesChanged() {
        for uid in watches.keys {
            watches[uid]?.restarts = 0
            watches[uid]?.nextRestart = 0
        }
    }

    func check() {
        let devices = displays()
        let uids = Set(devices.map(\.uid))
        watches = watches.filter { uids.contains($0.key) }
        for device in devices { check(device) }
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
        hardware.restartLink(of: device) { [weak self] _ in self?.isRestarting = false }
    }
}
