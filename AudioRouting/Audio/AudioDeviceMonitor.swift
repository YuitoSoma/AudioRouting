import Foundation
import Observation

/// Publishes the connected output devices and the system default output, and notifies on changes.
@MainActor
@Observable
final class AudioDeviceMonitor {
    private(set) var devices: [AudioOutputDevice] = []
    private(set) var defaultOutputUID: String?
    /// Where alerts and other system sounds play.
    private(set) var systemSoundUID: String?

    /// Called after every refresh that changed the device set or the default output.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    /// Called at once when another default output is seen; `onChange` always follows, after the
    /// usual short wait for more changes.
    @ObservationIgnored var onDefaultOutputMoving: (@MainActor (_ uid: String) -> Void)?
    @ObservationIgnored private var announcedMove = false

    @ObservationIgnored private let system: AudioSystem
    @ObservationIgnored private var observation: AudioObservation?
    /// Core Audio sends bursts of notifications (one per property, per process); they are
    /// coalesced into one refresh. Without a scheduler (tests) every notification refreshes.
    @ObservationIgnored private var refreshDebouncer: Debouncer!

    init(system: AudioSystem, scheduler: Scheduler? = nil, refreshDelay: TimeInterval = 0.075) {
        self.system = system
        refreshDebouncer = Debouncer(delay: refreshDelay, scheduler: scheduler) { [weak self] in self?.refresh() }
        restartObservation()
    }

    /// (Re)subscribes to Core Audio change notifications and refreshes, e.g. after coreaudiod restarted.
    func restartObservation() {
        observation = nil
        refreshDebouncer.cancel()
        observation = system.observeDevices { [weak self] in
            self?.announceMove()
            self?.refreshDebouncer.trigger()
        }
        refresh()
    }

    var deviceUIDs: Set<String> { Set(devices.map(\.uid)) }

    func device(uid: String) -> AudioOutputDevice? {
        devices.first { $0.uid == uid }
    }

    /// Changes the Mac's default output; `onChange` is not called for it.
    func setDefaultOutput(_ device: AudioOutputDevice) -> Bool {
        guard system.setDefaultOutputDevice(device) else { return false }
        defaultOutputUID = device.uid
        return true
    }

    /// The same for the output of system sounds.
    func setSystemSoundOutput(_ device: AudioOutputDevice) -> Bool {
        guard system.setSystemSoundDevice(device) else { return false }
        systemSoundUID = device.uid
        return true
    }

    private func announceMove() {
        guard !announcedMove, let uid = system.defaultOutputDeviceUID(), uid != defaultOutputUID else { return }
        announcedMove = true
        onDefaultOutputMoving?(uid)
    }

    func refresh() {
        let newDevices = system.outputDevices()
        let newDefault = system.defaultOutputDeviceUID()
        let newSystemSound = system.systemSoundDeviceUID()
        guard newDevices != devices || newDefault != defaultOutputUID || newSystemSound != systemSoundUID || announcedMove else { return }
        announcedMove = false
        systemSoundUID = newSystemSound
        devices = newDevices
        defaultOutputUID = newDefault
        onChange?()
    }
}
