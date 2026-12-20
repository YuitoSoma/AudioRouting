import CoreAudio
import Foundation

/// An output-capable audio device as the rest of the app sees it.
struct AudioOutputDevice: Identifiable, Hashable, Sendable {
    let objectID: AudioObjectID
    let uid: String
    let name: String
    /// False for outputs whose volume macOS cannot change (HDMI, DisplayPort).
    var hasVolumeControl = true
    /// Connected by HDMI or DisplayPort (see DisplayAudioPolicy).
    var isDisplay = false

    var id: String { uid }

    /// Menu labels: the device name, plus the end of its UID when several devices share a name.
    static func displayNames(_ devices: [AudioOutputDevice]) -> [String: String] {
        let counts = Dictionary(grouping: devices, by: \.name).mapValues(\.count)
        var result: [String: String] = [:]
        for device in devices {
            if counts[device.name, default: 0] > 1 {
                result[device.uid] = "\(device.name)（\(shortUID(device.uid))）"
            } else {
                result[device.uid] = device.name
            }
        }
        return result
    }

    /// Last 8 characters of the UID, ignoring a trailing ":output"/":input" style suffix.
    static func shortUID(_ uid: String) -> String {
        let core = uid.split(separator: ":").first.map(String.init) ?? uid
        return core.count > 8 ? "…" + String(core.suffix(8)) : core
    }
}

/// One Core Audio process object (a process that has an audio client).
struct AudioProcess: Identifiable, Hashable, Sendable {
    let objectID: AudioObjectID
    let pid: pid_t
    /// Empty when Core Audio reports no bundle ID (e.g. command-line tools).
    let bundleID: String
    let isRunningOutput: Bool
    /// The app this process plays audio for. For helpers (Safari's com.apple.WebKit.GPU,
    /// Chrome Helper, ...) this is the parent app; otherwise the process itself.
    let appBundleID: String
    let appPID: pid_t
    /// False for daemons and agents (assistantd, systemsoundserverd, ...), which are not
    /// listed as apps.
    let isUserApp: Bool

    init(objectID: AudioObjectID, pid: pid_t, bundleID: String, isRunningOutput: Bool,
         appBundleID: String? = nil, appPID: pid_t? = nil, isUserApp: Bool = true) {
        self.objectID = objectID
        self.pid = pid
        self.bundleID = bundleID
        self.isRunningOutput = isRunningOutput
        self.appBundleID = appBundleID ?? bundleID
        self.appPID = appPID ?? pid
        self.isUserApp = isUserApp
    }

    var id: AudioObjectID { objectID }
}

/// Keeps a Core Audio listener (or a mock's subscription) alive; removes it on deinit.
final class AudioObservation {
    private var cancel: (() -> Void)?

    init(cancel: @escaping () -> Void) {
        self.cancel = cancel
    }

    func invalidate() {
        cancel?()
        cancel = nil
    }

    /// Forgets the subscription without removing it, for objects that no longer exist
    /// (removing a listener from a dead Core Audio object only logs an error).
    func discard() {
        cancel = nil
    }

    deinit {
        invalidate()
    }
}

/// Everything the app needs from Core Audio, behind a protocol so logic can be tested with a mock.
/// Change handlers are called on the main queue.
@MainActor
protocol AudioSystem: AnyObject {
    func outputDevices() -> [AudioOutputDevice]
    func defaultOutputDeviceUID() -> String?
    /// Changes the Mac's own default output. False if Core Audio refused.
    func setDefaultOutputDevice(_ device: AudioOutputDevice) -> Bool
    /// The output for alerts and other system sounds; macOS keeps it apart from the default output.
    func systemSoundDeviceUID() -> String?
    func setSystemSoundDevice(_ device: AudioOutputDevice) -> Bool
    func audioProcesses() -> [AudioProcess]

    /// Device added/removed, or the default output or the one for system sounds changed.
    func observeDevices(_ handler: @escaping @MainActor () -> Void) -> AudioObservation
    /// Process list changed or a process started/stopped playing.
    func observeProcesses(_ handler: @escaping @MainActor () -> Void) -> AudioObservation
    /// coreaudiod restarted (crash or `killall coreaudiod`); all audio object IDs are invalid.
    func observeServiceRestart(_ handler: @escaping @MainActor () -> Void) -> AudioObservation
}

enum AudioRoutingConstants {
    /// UID prefix of the aggregate devices this app creates; they are hidden from device lists.
    static let aggregateUIDPrefix = "local.audiorouting.aggregate."
}
