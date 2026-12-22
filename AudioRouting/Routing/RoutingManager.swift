import CoreAudio
import Foundation
import Observation
import os

/// A running route; stopping it must release every Core Audio object it created.
@MainActor
protocol ActiveAudioRoute: AnyObject {
    func stop()
    /// Changes the tapped processes in place (same tap, same aggregate, no gap).
    func updateProcesses(_ processObjectIDs: [AudioObjectID]) throws
    /// Volume applied to the route's audio (0...1).
    func setGain(_ gain: Float32)
    /// Whether the output device has played at least one buffer. A device can be listed and accept
    /// a start, yet never run (seen with a DisplayPort monitor): the HAL gives up after about 10 s.
    var hasRunIO: Bool { get }
}

/// Keeps every app silent, whatever its output does, until it is released.
@MainActor
protocol SoundHold: AnyObject {
    func release()
}

/// Starts a route for a set of process objects to one device. The real one is ProcessRouter.
@MainActor
protocol AudioRouteFactory {
    /// `onInterrupted` is called if the route's IO stops on its own after it started.
    /// `gain` is the Mac-wide software volume times the app's own volume.
    func startRoute(
        bundleID: String, processObjectIDs: [AudioObjectID], device: AudioOutputDevice, gain: Float32, settleTime: TimeInterval,
        onInterrupted: @escaping @MainActor () -> Void
    ) throws -> ActiveAudioRoute

    /// Starts the software volume route: every process except `processObjectIDs` (and
    /// AudioRouting itself), scaled by `gain`, to `device`. `updateProcesses` changes the exclusions.
    func startVolumeRoute(
        excluding processObjectIDs: [AudioObjectID], device: AudioOutputDevice, gain: Float32, settleTime: TimeInterval,
        onInterrupted: @escaping @MainActor () -> Void
    ) throws -> ActiveAudioRoute

    func holdSound() throws -> SoundHold

    /// Stops the routes and returns once their output no longer runs for them. With `draining`,
    /// they first play silence until nothing else is left in the output's buffer.
    func finish(_ routes: [ActiveAudioRoute], draining: Bool)
}

/// What the menu shows for one app.
enum AppRouteStatus: Equatable, Sendable {
    case systemDefault
    case routed(deviceUID: String)
    /// The saved device is not connected; the app plays through the default output until it returns.
    case deviceMissing(deviceUID: String)
    /// Another display is playing and only one can; the app plays through the default output.
    case displayBusy(deviceUID: String, playingUID: String)
    case failed(deviceUID: String, message: String)
    case needsPermission(deviceUID: String)
}

/// Why an app's own volume is not applied.
enum AppVolumeProblem: Equatable, Sendable {
    case needsPermission
    case failed(message: String)
    /// No default output device to play the app on.
    case noDevice
}

/// A route that could not be started (or kept running).
struct RouteFailure: Equatable, Sendable {
    let route: DesiredRoute
    let message: String
    /// When the next automatic retry runs (scheduler time); nil once retries are used up.
    let nextRetry: TimeInterval?

    var willRetry: Bool { nextRetry != nil }
}

/// The overall state, for the menu bar icon.
enum RoutingOverallState: Equatable, Sendable {
    case idle
    case routing
    /// A route failed, or saved routes cannot run for lack of permission.
    case needsAttention
}

/// Holds the app -> device settings and keeps the running ProcessRouters in line with them.
@MainActor
@Observable
final class RoutingManager {
    /// Back-off between automatic retries of a route that failed; then it waits for the user.
    static let retryDelays: [TimeInterval] = [2, 5, 15, 30]
    /// A route interrupted sooner than this after starting counts as a failed attempt (back-off);
    /// one that ran longer is restarted at once.
    /// A route whose device never played a buffer is a failed attempt however long it took.
    static let stableRunTime: TimeInterval = 10
    static let outputNeverRanMessage = "出力デバイスが動いていません（接続し直すか、電源を入れ直してください）"
    /// After wake, wait for devices to come back before rebuilding the routes.
    static let wakeRebuildDelay: TimeInterval = 1.5

    private(set) var settings: AppRoutingSettings
    private(set) var permissionStatus: AudioCapturePermissionStatus
    /// Routes currently running, keyed by bundle ID.
    private(set) var activeRoutes: [String: DesiredRoute] = [:]
    /// Routes that failed to start, keyed by bundle ID.
    private(set) var failedRoutes: [String: RouteFailure] = [:]
    /// The Mac-wide software volume route (see SoftwareVolume).
    private(set) var softwareVolumeState: SoftwareVolumeState = .off
    /// The display that plays when only one can; nil when none is wanted.
    private(set) var playingDisplayUID: String?

    /// Called when `permissionStatus` changes (to start/stop polling for it).
    @ObservationIgnored var onPermissionStatusChange: (@MainActor (AudioCapturePermissionStatus) -> Void)?

    /// Called when devices were added, removed or reconnected.
    @ObservationIgnored var onDeviceSetChange: (@MainActor () -> Void)?
    /// Called right before the default output moves to a display.
    @ObservationIgnored var prepareDisplay: (@MainActor (_ device: AudioOutputDevice, _ takesOver: Bool) -> Void)?
    /// Blocks until nothing plays to the display any more, or a short timeout.
    @ObservationIgnored var waitUntilIdle: (@MainActor (_ deviceUID: String) -> Void)?

    @ObservationIgnored let deviceMonitor: AudioDeviceMonitor
    @ObservationIgnored let processMonitor: AudioProcessMonitor
    @ObservationIgnored private let factory: AudioRouteFactory
    @ObservationIgnored private let permission: AudioCapturePermission
    @ObservationIgnored private let store: SettingsStore
    @ObservationIgnored private let scheduler: Scheduler
    @ObservationIgnored private let onlyOneDisplayPlays: Bool
    @ObservationIgnored private var lastDefaultUID: String?
    @ObservationIgnored private var systemSoundStandInUID: String?
    /// Pending while the volume route is silent for an app that joins or leaves it.
    @ObservationIgnored private var volumeDip: ScheduledTask?
    @ObservationIgnored private var defaultSwitch: (uid: String, time: TimeInterval)?
    /// The volume route could not run at volume 100, where it is only a precaution; not tried
    /// again on this output until the outputs change or the display's audio is repaired.
    @ObservationIgnored private var standbyFailedUID: String?
    @ObservationIgnored private var soundHold: SoundHold?
    @ObservationIgnored private var soundHoldEnd: ScheduledTask?
    @ObservationIgnored private var linkRestarts: [String: TimeInterval] = [:]
    @ObservationIgnored private var heldDisplays: [String: ScheduledTask] = [:]
    /// When the set of devices last changed, or this app changed the default output.
    @ObservationIgnored private var lastSystemChange: TimeInterval = -.infinity
    @ObservationIgnored private var routers: [String: ActiveAudioRoute] = [:]
    /// Identifies the router instance an interruption callback belongs to.
    @ObservationIgnored private var routerTokens: [String: UUID] = [:]
    @ObservationIgnored private var routeStartTimes: [String: TimeInterval] = [:]
    /// Failed attempts in a row per app (start failures and quick interruptions).
    @ObservationIgnored private var attempts: [String: Int] = [:]
    @ObservationIgnored private var retryTasks: [String: ScheduledTask] = [:]
    @ObservationIgnored private var wakeTask: ScheduledTask?
    /// The Core Audio object of each connected device, to notice one that was reconnected.
    @ObservationIgnored private var deviceObjectIDs: [String: AudioObjectID] = [:]
    @ObservationIgnored private var volumeRoute: ActiveAudioRoute?
    @ObservationIgnored private var volumeRouteDeviceUID: String?
    @ObservationIgnored private var volumeRouteExcluded: [AudioObjectID] = []
    @ObservationIgnored private var volumeRouteToken = UUID()
    @ObservationIgnored private var volumeRouteStartTime: TimeInterval = 0
    @ObservationIgnored private var volumeAttempts = 0
    @ObservationIgnored private var volumeRetryTask: ScheduledTask?
    /// The volume route failed and waits for its retry.
    @ObservationIgnored private var volumeWaitingForRetry = false
    /// The default output the volume route last failed on.
    @ObservationIgnored private var volumeFailedDeviceUID: String?
    @ObservationIgnored private let logger = Logger(subsystem: "local.audiorouting", category: "RoutingManager")

    init(
        deviceMonitor: AudioDeviceMonitor,
        processMonitor: AudioProcessMonitor,
        factory: AudioRouteFactory,
        permission: AudioCapturePermission,
        store: SettingsStore,
        scheduler: Scheduler = MainQueueScheduler.shared,
        onlyOneDisplayPlays: Bool = false
    ) {
        self.deviceMonitor = deviceMonitor
        self.processMonitor = processMonitor
        self.factory = factory
        self.permission = permission
        self.store = store
        self.scheduler = scheduler
        self.onlyOneDisplayPlays = onlyOneDisplayPlays
        settings = store.load()
        permissionStatus = permission.status

        deviceMonitor.onChange = { [weak self] in self?.devicesChanged() }
        // The apps are moving already: fade out now rather than break off.
        deviceMonitor.onDefaultOutputMoving = { [weak self] uid in
            guard let self, self.volumeRouteDeviceUID != uid else { return }
            self.volumeRoute?.setGain(0)
            if let old = self.volumeRouteDeviceUID { self.clearDisplay(old, for: uid, draining: false) }
        }
        processMonitor.onChange = { [weak self] in self?.reconcile() }
        rememberDeviceNames()
        deviceObjectIDs = currentDeviceObjectIDs()
        lastDefaultUID = deviceMonitor.defaultOutputUID
    }

    // MARK: Settings

    func selectedDeviceUID(for bundleID: String) -> String? {
        settings.routes[bundleID]
    }

    /// Sends the app to `deviceUID`, or back to the default output when nil.
    func setOutput(app bundleID: String, deviceUID: String?) {
        guard let deviceUID else {
            revertToDefault(app: bundleID)
            return
        }
        settings.routes[bundleID] = deviceUID
        if let device = deviceMonitor.device(uid: deviceUID) {
            settings.deviceNames[deviceUID] = device.name
            if device.isDisplay { settings.preferredDisplayUID = deviceUID }
        }
        settings.pruneDeviceNames()
        store.save(settings)
        // Choosing an output again is how the user retries a route that gave up.
        clearFailure(bundleID)
        if permission.status == .unknown {
            requestPermission()
        }
        reconcile()
    }

    /// Removes the app's routing so it plays through the system default output again.
    func revertToDefault(app bundleID: String) {
        settings.routes[bundleID] = nil
        settings.pruneDeviceNames()
        store.save(settings)
        clearFailure(bundleID)
        reconcile()
    }

    /// Deletes everything saved for the app: its output and its volume.
    func removeSettings(app bundleID: String) {
        settings.appVolumes[bundleID] = nil
        revertToDefault(app: bundleID)
    }

    // MARK: App volume

    func appVolume(for bundleID: String) -> AppVolume {
        settings.appVolumes[bundleID] ?? .full
    }

    /// Sets the app's own volume (0...100) and/or mute. Nil leaves that value as it is.
    func setAppVolume(app bundleID: String, _ volume: Int? = nil, muted: Bool? = nil) {
        let current = appVolume(for: bundleID)
        let updated = AppVolume(volume: volume ?? current.volume, muted: muted ?? current.muted)
        guard updated != current else { return }
        settings.appVolumes[bundleID] = updated.isNeeded ? updated : nil
        store.save(settings)
        clearFailure(bundleID)
        if permission.status == .unknown, updated.isNeeded {
            requestPermission()
        }
        reconcile()
    }

    /// Why a running app's own volume is not applied right now; nil when it is (or none is set).
    func appVolumeProblem(for bundleID: String) -> AppVolumeProblem? {
        guard appVolume(for: bundleID).isNeeded, activeRoutes[bundleID] == nil else { return nil }
        if permissionStatus != .authorized { return .needsPermission }
        if let failure = failedRoutes[bundleID] { return .failed(message: failure.message) }
        return .noDevice
    }

    // MARK: Software volume

    var softwareVolume: Int { settings.softwareVolume }
    var softwareMuted: Bool { settings.softwareMuted }

    /// Sets the Mac-wide software volume (0...100) and/or mute. Nil leaves that value as it is.
    func setSoftwareVolume(_ volume: Int? = nil, muted: Bool? = nil) {
        var updated = settings
        if let volume { updated.softwareVolume = min(max(volume, 0), 100) }
        if let muted { updated.softwareMuted = muted }
        guard updated != settings else { return }
        settings = updated
        store.save(settings)
        clearVolumeFailure()
        if permission.status == .unknown, SoftwareVolume.isNeeded(volume: updated.softwareVolume, muted: updated.softwareMuted) {
            requestPermission()
        }
        reconcile()
    }

    /// Re-reads the permission and reconciles if it changed (granted or revoked in System Settings).
    func refreshPermission() {
        if permission.status != permissionStatus {
            reconcile()
        }
    }

    func requestPermission() {
        permission.request { [weak self] _ in
            self?.reconcile()
        }
    }

    // MARK: Reconciling

    /// Called when devices are added or removed or the default output changes. Apps whose device
    /// went away fall back to the default output (their tap is destroyed); their setting is kept,
    /// so they are routed again when the device comes back.
    func devicesChanged() {
        standbyFailedUID = nil
        rememberDeviceNames()
        let current = currentDeviceObjectIDs()
        // Unplugged and plugged in again before the change was read: same UID, new object. Routes
        // to the old object are dead, and earlier failures no longer count.
        if current != deviceObjectIDs {
            lastSystemChange = scheduler.now
            onDeviceSetChange?()
        }
        noticeDefaultOutputChoice()
        let reconnected = Set(current.filter { uid, id in deviceObjectIDs[uid].map { $0 != id } ?? false }.keys)
        deviceObjectIDs = current
        for (bundleID, failure) in failedRoutes where reconnected.contains(failure.route.deviceUID) {
            clearFailure(bundleID)
        }
        if let uid = volumeFailedDeviceUID, reconnected.contains(uid) { clearVolumeFailure() }
        reconcile(rebuilding: reconnected)
    }

    private func currentDeviceObjectIDs() -> [String: AudioObjectID] {
        Dictionary(deviceMonitor.devices.map { ($0.uid, $0.objectID) }, uniquingKeysWith: { first, _ in first })
    }

    /// Saves the names of connected devices that routes use (also fills in names for settings
    /// saved before names were kept).
    private func rememberDeviceNames() {
        var updated = settings
        for uid in Set(settings.routes.values) {
            if let name = deviceMonitor.device(uid: uid)?.name, updated.deviceNames[uid] != name {
                updated.deviceNames[uid] = name
            }
        }
        guard updated != settings else { return }
        settings = updated
        store.save(settings)
    }

    /// The device's name: connected name first, then the saved one, then the UID.
    func deviceName(uid: String) -> String {
        deviceMonitor.device(uid: uid)?.name ?? settings.deviceNames[uid] ?? uid
    }

    /// Computes the routes that should exist and creates/updates/destroys only the difference.
    /// Routes to the devices in `rebuilding` are replaced even if nothing else changed; each old
    /// route is stopped only once its replacement runs.
    func reconcile(rebuilding rebuildUIDs: Set<String> = []) {
        updatePermissionStatus()
        let busyDisplays = chooseDisplay()
        let desired: [String: DesiredRoute]
        if permissionStatus == .authorized {
            desired = RoutingPlanner.desiredRoutes(
                settings: settings,
                apps: processMonitor.apps,
                connectedDeviceUIDs: deviceMonitor.deviceUIDs.subtracting(busyDisplays),
                defaultOutputUID: deviceMonitor.defaultOutputUID
            )
        } else {
            desired = [:]
        }

        // A failure is about an app and a device; it is forgotten when either is no longer wanted.
        for (bundleID, failure) in failedRoutes where desired[bundleID]?.deviceUID != failure.route.deviceUID {
            clearFailure(bundleID)
        }
        for bundleID in Array(attempts.keys) where desired[bundleID] == nil {
            attempts[bundleID] = nil
        }
        var plan = RoutingPlanner.plan(desired: desired, active: activeRoutes)
        if !rebuildUIDs.isEmpty {
            let planned = Set(plan.create.map(\.bundleID))
            let rebuilt = desired.values.filter { route in
                rebuildUIDs.contains(route.deviceUID) && activeRoutes[route.bundleID] != nil && !planned.contains(route.bundleID)
            }
            plan.create += rebuilt.sorted { $0.bundleID < $1.bundleID }
            plan.update.removeAll { rebuildUIDs.contains($0.deviceUID) }
        }

        dipVolumeRoute(joining: plan.destroy, leaving: plan.create)
        // Stopped last: until the volume route covers the app, it would play at full volume.
        let leaving = plan.destroy.compactMap { forgetRouter(bundleID: $0.bundleID) }
        for route in plan.update {
            updateRouter(route)
        }
        for route in plan.create where !isWaitingForRetry(route.bundleID) && heldDisplays[route.deviceUID] == nil {
            startRouter(route)
        }
        reconcileVolumeRoute(rebuild: deviceMonitor.defaultOutputUID.map(rebuildUIDs.contains) ?? false)
        leaving.forEach { $0.stop() }
    }

    /// Long enough for the tap's change to pass through the volume route.
    static let volumeDipTime: TimeInterval = 0.1

    /// An app that joins or leaves the volume route starts or ends there in the middle of a wave.
    /// If nothing else plays through it, the route fades out for the change and in again after it.
    private func dipVolumeRoute(joining: [DesiredRoute], leaving: [DesiredRoute]) {
        let moving = joining + leaving.filter { activeRoutes[$0.bundleID] == nil }
        guard !moving.isEmpty, let volumeRoute, volumeRouteDeviceUID == deviceMonitor.defaultOutputUID else { return }
        let ids = Set(moving.flatMap(\.processObjectIDs))
        let playing = Set(processMonitor.processes.filter(\.isRunningOutput).map(\.objectID))
        guard !playing.isDisjoint(with: ids), playing.subtracting(ids).isSubset(of: volumeRouteExcluded) else { return }
        volumeRoute.setGain(0)
        volumeDip?.cancel()
        volumeDip = scheduler.schedule(after: Self.volumeDipTime) { [weak self] in
            guard let self else { return }
            self.volumeDip = nil
            if self.volumeRouteDeviceUID == self.deviceMonitor.defaultOutputUID { self.volumeRoute?.setGain(self.currentGain) }
        }
    }

    // MARK: Displays

    /// How long after devices come or go a new default output is macOS's doing, not the user's.
    static let defaultOutputSettleTime: TimeInterval = 5

    /// All connected displays if only one of them can play, for DisplayAudioKeeper.
    var competingDisplays: [AudioOutputDevice] {
        onlyOneDisplayPlays ? deviceMonitor.devices.filter(\.isDisplay) : []
    }

    /// The displays that should be able to play now, for DisplayAudioKeeper.
    var displaysInUse: [AudioOutputDevice] {
        if onlyOneDisplayPlays { return playingDisplayUID.flatMap(deviceMonitor.device(uid:)).map { [$0] } ?? [] }
        let wanted = Set(activeRoutes.values.map(\.deviceUID)).union(failedRoutes.values.map(\.route.deviceUID))
            .union([deviceMonitor.defaultOutputUID].compactMap { $0 })
        return deviceMonitor.devices.filter { $0.isDisplay && wanted.contains($0.uid) }
    }

    /// Routes to a display stop when its audio link is restarted; for this long that is expected.
    static let linkRestartTime: TimeInterval = 5
    /// Core Audio is still reconfiguring the display for about 0.1 s after the format reads back.
    static let linkSettleTime: TimeInterval = 0.2
    /// Never hold routes back longer than this, even if Core Audio does not answer.
    static let maximumHoldTime: TimeInterval = 15

    /// The display's audio link is about to be restarted. No route is started on it until that is
    /// done: starting one while Core Audio reconfigures the device can block both for 10 s.
    func displayRestarting(uid: String) {
        linkRestarts[uid] = scheduler.now
        holdRoutes(to: uid, for: Self.maximumHoldTime)
    }

    func displayRestarted(uid: String) {
        guard heldDisplays[uid] != nil else { return }
        linkRestarts[uid] = scheduler.now
        holdRoutes(to: uid, for: Self.linkSettleTime)
    }

    /// A display that just got its audio link needs a moment to lock on to the signal. Routes to it
    /// stay silent for this long; the app needs about as long to move its sound there.
    /// The link of the display that was left is prepared within this time as well (0.2-0.4 s after
    /// the switch), so that never happens while the sound comes in.
    static let displaySettleTime: TimeInterval = 0.8
    /// For this long after the switch, a route to the display counts as part of the switch.
    static let displaySwitchTime: TimeInterval = 1

    private func settleTime(for device: AudioOutputDevice) -> TimeInterval {
        guard device.isDisplay else { return 0 }
        let switched = defaultSwitch.map { $0.uid == device.uid && scheduler.now - $0.time < Self.displaySwitchTime } ?? false
        return switched || isRestarting(device.uid) ? Self.displaySettleTime : 0
    }

    /// Where the sound may have to move between displays, the volume route runs even at volume 100.
    /// Without it nothing could fade the sound out, or keep it silent while the display settles, and
    /// putting it in place only for the switch would be heard itself. It costs nothing in silence.
    private func isStandby(on uid: String?) -> Bool {
        permissionStatus == .authorized && uid != standbyFailedUID
            && competingDisplays.count > 1 && competingDisplays.contains { $0.uid == uid }
    }

    /// How long all apps stay silent after a display was cleared: until the new route runs, whose
    /// own silence (`displaySettleTime`) takes over.
    static let soundHoldTime: TimeInterval = 0.5

    /// Two displays must not run at the same time, not even while the sound moves: the one that
    /// starts takes the link, and the other one's transfer hangs in the middle, which is heard as a
    /// crackle. So everything of ours on the old display ends before the new one starts. The apps
    /// stay on it until the default output moves; the hold keeps them from being heard.
    @discardableResult
    private func clearDisplay(_ uid: String, for next: String, draining: Bool) -> Bool {
        let displays = Set(competingDisplays.map(\.uid))
        guard uid != next, displays.contains(uid), displays.contains(next),
              processMonitor.processes.contains(where: \.isRunningOutput) else { return false }
        var routes = activeRoutes.values.filter { $0.deviceUID == uid }.compactMap { routers[$0.bundleID] }
        if volumeRouteDeviceUID == uid, let volumeRoute { routes.append(volumeRoute) }
        guard !routes.isEmpty else { return false }
        do {
            let hold = try factory.holdSound()
            soundHold?.release()
            soundHold = hold
        } catch {
            // Without it the apps would be heard at full volume; the routes end after the switch.
            logger.error("hold sound: \(error, privacy: .public)")
            return false
        }
        factory.finish(routes, draining: draining)
        for route in activeRoutes.values where route.deviceUID == uid { _ = forgetRouter(bundleID: route.bundleID) }
        if volumeRouteDeviceUID == uid { stopVolumeRoute() }
        soundHoldEnd?.cancel()
        soundHoldEnd = scheduler.schedule(after: Self.soundHoldTime) { [weak self] in self?.releaseSound() }
        return true
    }

    /// macOS moves the apps' own (now silent) output to the new display before it has left the old
    /// one, so by itself that would make both run for up to 0.03 s. A stop at the Mac's own output
    /// in between gives the old display time to end.
    private func parkApps(leaving uid: String) {
        guard let own = deviceMonitor.devices.first(where: { $0.uid.hasPrefix("BuiltIn") }), deviceMonitor.setDefaultOutput(own) else { return }
        waitUntilIdle?(uid)
    }

    private func releaseSound() {
        soundHoldEnd?.cancel()
        soundHoldEnd = nil
        soundHold?.release()
        soundHold = nil
    }

    private func holdRoutes(to uid: String, for time: TimeInterval) {
        heldDisplays[uid]?.cancel()
        heldDisplays[uid] = scheduler.schedule(after: time) { [weak self] in
            self?.heldDisplays[uid] = nil
            self?.reconcile()
        }
    }

    private func isRestarting(_ uid: String) -> Bool {
        linkRestarts[uid].map { scheduler.now - $0 < Self.linkRestartTime } ?? false
    }

    /// A display's audio runs again: start what had failed on it.
    func displayRecovered(uid: String) {
        for (bundleID, failure) in failedRoutes where failure.route.deviceUID == uid {
            clearFailure(bundleID)
        }
        if volumeFailedDeviceUID == uid { clearVolumeFailure() }
        standbyFailedUID = nil
        reconcile()
    }

    /// Puts the user's default output back (on quit).
    func restoreDefaultOutput() {
        moveSystemSounds(busy: [], to: nil)
        guard let uid = settings.displacedDefaultUID, let device = deviceMonitor.device(uid: uid) else { return }
        changeDefaultOutput(to: device, displacing: nil, previousDisplay: playingDisplayUID)
    }

    /// The user picked another default output in macOS: it counts as their latest choice.
    private func noticeDefaultOutputChoice() {
        let uid = deviceMonitor.defaultOutputUID
        if uid != lastDefaultUID, let uid { defaultSwitch = (uid, scheduler.now) }
        defer { lastDefaultUID = uid }
        guard uid != lastDefaultUID, let uid, scheduler.now - lastSystemChange >= Self.defaultOutputSettleTime else { return }
        var updated = settings
        updated.displacedDefaultUID = nil
        if deviceMonitor.device(uid: uid)?.isDisplay == true { updated.preferredDisplayUID = uid }
        guard updated != settings else { return }
        settings = updated
        store.save(settings)
    }

    /// Decides which display plays and returns the ones that cannot. An app only produces sound
    /// while its own output (the default one) runs, so when the default output is a display that
    /// has to be silent, the playing display stands in as the default until it is no longer needed.
    private func chooseDisplay() -> Set<String> {
        guard onlyOneDisplayPlays else { return [] }
        let devices = deviceMonitor.devices
        let displays = Set(devices.filter(\.isDisplay).map(\.uid))
        let displaced = settings.displacedDefaultUID.flatMap(deviceMonitor.device(uid:))
        let running = processMonitor.apps.filter { !$0.processes.isEmpty }.map(\.bundleID)
        let winner = DisplayAudioPolicy.winner(
            displays: displays, defaultUID: displaced?.uid ?? deviceMonitor.defaultOutputUID,
            routeTargets: permissionStatus == .authorized ? Set(running.compactMap { settings.routes[$0] }) : [],
            preferred: settings.preferredDisplayUID
        )
        let previous = playingDisplayUID
        if winner != playingDisplayUID { playingDisplayUID = winner }
        let busy = winner.map { displays.subtracting([$0]) } ?? []
        if let displaced, !busy.contains(displaced.uid) {
            changeDefaultOutput(to: displaced, displacing: nil, previousDisplay: previous)
        } else if let current = deviceMonitor.defaultOutputUID, busy.contains(current),
                  let device = winner.flatMap(deviceMonitor.device(uid:)) {
            changeDefaultOutput(to: device, displacing: displaced?.uid ?? current, previousDisplay: previous)
        }
        moveSystemSounds(busy: busy, to: winner.flatMap(deviceMonitor.device(uid:)))
        return busy
    }

    /// An alert on a display that has to be silent would take the audio link from the playing one
    /// and stop its sound. So system sounds play on that one too, until it is no longer needed.
    private func moveSystemSounds(busy: Set<String>, to winner: AudioOutputDevice?) {
        guard let current = deviceMonitor.systemSoundUID else { return }
        var displaced = settings.displacedSystemSoundUID
        // Somebody picked another output since: that is the user's choice now.
        if let standIn = systemSoundStandInUID, standIn != current { displaced = nil }
        if let uid = displaced, !busy.contains(uid), let device = deviceMonitor.device(uid: uid) {
            if uid == current || deviceMonitor.setSystemSoundOutput(device) { displaced = nil }
        } else if busy.contains(current), let winner, deviceMonitor.setSystemSoundOutput(winner) {
            logger.notice("system sounds -> \(winner.name, privacy: .public) (standing in)")
            displaced = displaced ?? current
        }
        systemSoundStandInUID = displaced == nil ? nil : deviceMonitor.systemSoundUID
        guard settings.displacedSystemSoundUID != displaced else { return }
        settings.displacedSystemSoundUID = displaced
        store.save(settings)
    }

    private func changeDefaultOutput(to device: AudioOutputDevice, displacing displaced: String?, previousDisplay: String?) {
        if device.uid != deviceMonitor.defaultOutputUID {
            // Fades out while the display is prepared, instead of breaking off when the apps move.
            if volumeRouteDeviceUID != device.uid { volumeRoute?.setGain(0) }
            let leaving = deviceMonitor.defaultOutputUID
            if let leaving, clearDisplay(leaving, for: device.uid, draining: true) { parkApps(leaving: leaving) }
            if device.isDisplay { prepareDisplay?(device, previousDisplay != nil && previousDisplay != device.uid) }
            guard deviceMonitor.setDefaultOutput(device) else {
                if let old = leaving.flatMap(deviceMonitor.device(uid:)), old.uid != deviceMonitor.defaultOutputUID { _ = deviceMonitor.setDefaultOutput(old) }
                return
            }
            logger.notice("default output -> \(device.name, privacy: .public)\(displaced == nil ? "" : " (standing in)", privacy: .public)")
            lastSystemChange = scheduler.now
            lastDefaultUID = device.uid
            defaultSwitch = (device.uid, scheduler.now)
        }
        guard settings.displacedDefaultUID != displaced else { return }
        settings.displacedDefaultUID = displaced
        store.save(settings)
    }

    /// Keeps the software volume route in line with the setting, the default output and the
    /// per-app routes (whose processes it leaves out). A gain change never rebuilds the route.
    private func reconcileVolumeRoute(rebuild: Bool = false) {
        // Apps with their own route (another device, or their own volume) get the Mac-wide volume
        // there too, so the volume really is Mac-wide.
        for (bundleID, router) in routers {
            router.setGain(gain(for: bundleID))
        }
        guard isVolumeNeeded || isStandby(on: deviceMonitor.defaultOutputUID) else {
            stopVolumeRoute()
            clearVolumeFailure()
            softwareVolumeState = .off
            return
        }
        guard permissionStatus == .authorized else {
            stopVolumeRoute()
            softwareVolumeState = .needsPermission
            return
        }
        guard let uid = deviceMonitor.defaultOutputUID, let device = deviceMonitor.device(uid: uid) else {
            stopVolumeRoute()
            softwareVolumeState = .noDevice
            return
        }
        // A failure is about one device; another default output gets a fresh start.
        if let failedUID = volumeFailedDeviceUID, failedUID != uid {
            clearVolumeFailure()
        }
        let gain = currentGain
        let excluded = Array(Set(activeRoutes.values.flatMap(\.processObjectIDs))).sorted()
        if let route = volumeRoute, volumeRouteDeviceUID == uid, !rebuild {
            if volumeDip == nil { route.setGain(gain) }
            softwareVolumeState = isVolumeNeeded ? .on(deviceUID: uid) : .off
            guard excluded != volumeRouteExcluded else { return }
            do {
                try route.updateProcesses(excluded)
                volumeRouteExcluded = excluded
                return
            } catch {
                logger.error("update volume route: \(error, privacy: .public); rebuilding")
            }
        } else if volumeWaitingForRetry {
            return
        }
        guard heldDisplays[uid] == nil else { return }
        startVolumeRoute(device: device, excluded: excluded, gain: gain)
    }

    /// Starts the route before stopping the old one (default output changed), so no audio
    /// plays at full volume in between.
    private func startVolumeRoute(device: AudioOutputDevice, excluded: [AudioObjectID], gain: Float32) {
        let token = UUID()
        if volumeRouteDeviceUID != device.uid { volumeRoute?.setGain(0) }
        do {
            let route = try factory.startVolumeRoute(
                excluding: excluded, device: device, gain: gain, settleTime: settleTime(for: device),
                onInterrupted: { [weak self] in self?.volumeRouteInterrupted(token: token) }
            )
            volumeRoute?.stop()
            volumeRoute = route
            volumeRouteDeviceUID = device.uid
            volumeRouteExcluded = excluded
            volumeRouteToken = token
            volumeRouteStartTime = scheduler.now
            softwareVolumeState = isVolumeNeeded ? .on(deviceUID: device.uid) : .off
        } catch {
            logger.error("start volume route -> \(device.uid, privacy: .public): \(error, privacy: .public)")
            stopVolumeRoute()
            // Without a volume to apply, the sound is fine without the route.
            if isVolumeNeeded { recordVolumeFailure(Self.userMessage(error), deviceUID: device.uid) } else { standbyFailedUID = device.uid }
        }
    }

    private var isVolumeNeeded: Bool {
        SoftwareVolume.isNeeded(volume: settings.softwareVolume, muted: settings.softwareMuted)
    }

    /// The gain of the Mac-wide software volume (1 at 100 and not muted).
    private var currentGain: Float32 {
        SoftwareVolume.gain(volume: settings.softwareVolume, muted: settings.softwareMuted)
    }

    /// The gain of an app's route: the Mac-wide volume times the app's own.
    private func gain(for bundleID: String) -> Float32 {
        currentGain * appVolume(for: bundleID).gain
    }

    private func stopVolumeRoute() {
        volumeRoute?.stop()
        volumeRoute = nil
        volumeRouteDeviceUID = nil
        volumeRouteExcluded = []
    }

    private func volumeRouteInterrupted(token: UUID) {
        guard volumeRouteToken == token, let route = volumeRoute, let deviceUID = volumeRouteDeviceUID else { return }
        let hasRunIO = route.hasRunIO
        let ranFor = scheduler.now - volumeRouteStartTime
        logger.error("volume route interrupted after \(ranFor, privacy: .public) s (device ran: \(hasRunIO, privacy: .public))")
        stopVolumeRoute()
        // Expected: it comes back as soon as the restart is done.
        if isRestarting(deviceUID) {
            reconcile()
        } else if hasRunIO, ranFor >= Self.stableRunTime {
            volumeAttempts = 0
            reconcile()
        } else if !isVolumeNeeded {
            standbyFailedUID = deviceUID
            softwareVolumeState = .off
        } else {
            recordVolumeFailure(Self.interruptionMessage(hasRunIO: hasRunIO), deviceUID: deviceUID)
        }
    }

    private func recordVolumeFailure(_ message: String, deviceUID: String) {
        volumeFailedDeviceUID = deviceUID
        volumeAttempts += 1
        volumeRetryTask?.cancel()
        volumeRetryTask = nil
        if volumeAttempts <= Self.retryDelays.count {
            volumeRetryTask = scheduler.schedule(after: Self.retryDelays[volumeAttempts - 1]) { [weak self] in
                guard let self else { return }
                self.volumeRetryTask = nil
                self.volumeWaitingForRetry = false
                self.reconcile()
            }
        }
        volumeWaitingForRetry = true
        softwareVolumeState = .failed(message: message)
    }

    private func clearVolumeFailure() {
        volumeRetryTask?.cancel()
        volumeRetryTask = nil
        volumeWaitingForRetry = false
        volumeFailedDeviceUID = nil
        volumeAttempts = 0
    }

    /// coreaudiod restarted: every tap, aggregate and process object ID is gone. Drop the stale
    /// routers and failures and build everything again from the settings.
    func audioServiceRestarted() {
        logger.notice("audio service restarted; rebuilding routes")
        stopAll()
        clearAllFailures()
        deviceMonitor.restartObservation()
        processMonitor.restartObservation()
        reconcile()
    }

    /// After sleep the HAL may have stopped the aggregate devices' IO without telling anyone, so
    /// every route is rebuilt once devices have settled. Routes that still run keep playing until
    /// replaced, so nothing is heard on the wrong output or at full volume in between.
    func systemDidWake() {
        wakeTask?.cancel()
        wakeTask = scheduler.schedule(after: Self.wakeRebuildDelay) { [weak self] in
            guard let self else { return }
            self.wakeTask = nil
            self.logger.notice("woke from sleep; rebuilding \(self.routers.count, privacy: .public) routes")
            self.deviceMonitor.refresh()
            self.processMonitor.refresh()
            self.clearAllFailures()
            self.onDeviceSetChange?()
            self.reconcile(rebuilding: self.deviceMonitor.deviceUIDs)
        }
    }

    /// Tears down every route (on quit). Settings are kept.
    func stopAll() {
        stopVolumeRoute()
        releaseSound()
        for bundleID in Array(routers.keys) {
            stopRouter(bundleID: bundleID)
        }
    }

    func status(for bundleID: String) -> AppRouteStatus {
        guard let deviceUID = settings.routes[bundleID] else { return .systemDefault }
        if let route = activeRoutes[bundleID], route.deviceUID == deviceUID {
            return .routed(deviceUID: deviceUID)
        }
        // A failure on another device is about the app's volume on the default output.
        if let failure = failedRoutes[bundleID], failure.route.deviceUID == deviceUID {
            return .failed(deviceUID: deviceUID, message: failure.message)
        }
        if !deviceMonitor.deviceUIDs.contains(deviceUID) {
            return .deviceMissing(deviceUID: deviceUID)
        }
        if permissionStatus != .authorized {
            return .needsPermission(deviceUID: deviceUID)
        }
        if let playing = playingDisplayUID, playing != deviceUID, deviceMonitor.device(uid: deviceUID)?.isDisplay == true {
            return .displayBusy(deviceUID: deviceUID, playingUID: playing)
        }
        // Running app whose saved device is the current default, or app not running.
        return .routed(deviceUID: deviceUID)
    }

    func failure(for bundleID: String) -> RouteFailure? {
        failedRoutes[bundleID]
    }

    var overallState: RoutingOverallState {
        if !failedRoutes.isEmpty { return .needsAttention }
        if case .failed = softwareVolumeState { return .needsAttention }
        if permissionStatus != .authorized,
           !settings.routes.isEmpty || !settings.appVolumes.isEmpty || softwareVolumeState == .needsPermission {
            return .needsAttention
        }
        if case .on = softwareVolumeState { return .routing }
        return activeRoutes.isEmpty ? .idle : .routing
    }

    // MARK: Routers

    private func updatePermissionStatus() {
        let status = permission.status
        guard status != permissionStatus else { return }
        permissionStatus = status
        onPermissionStatusChange?(status)
    }

    /// Starts the route. If the app already has a route (to another device) it is stopped only
    /// after the new one runs, so no audio leaks to the default output in between.
    private func startRouter(_ route: DesiredRoute) {
        let bundleID = route.bundleID
        guard let device = deviceMonitor.device(uid: route.deviceUID) else { return }
        let token = UUID()
        if let old = activeRoutes[bundleID], old.deviceUID != device.uid { routers[bundleID]?.setGain(0) }
        do {
            let router = try factory.startRoute(
                bundleID: bundleID, processObjectIDs: route.processObjectIDs, device: device, gain: gain(for: bundleID),
                settleTime: settleTime(for: device),
                onInterrupted: { [weak self] in self?.routeInterrupted(bundleID: bundleID, token: token) }
            )
            routers.removeValue(forKey: bundleID)?.stop()
            routers[bundleID] = router
            routerTokens[bundleID] = token
            routeStartTimes[bundleID] = scheduler.now
            activeRoutes[bundleID] = route
            failedRoutes[bundleID] = nil
        } catch {
            logger.error("start route \(bundleID, privacy: .public) -> \(route.deviceUID, privacy: .public): \(error, privacy: .public)")
            // The old route (if any) went to a device that is no longer wanted.
            stopRouter(bundleID: bundleID)
            recordFailure(route, message: Self.userMessage(error))
        }
    }

    private func updateRouter(_ route: DesiredRoute) {
        guard let router = routers[route.bundleID] else {
            startRouter(route)
            return
        }
        do {
            try router.updateProcesses(route.processObjectIDs)
            activeRoutes[route.bundleID] = route
        } catch {
            logger.error("update route \(route.bundleID, privacy: .public): \(error, privacy: .public); rebuilding")
            startRouter(route)
        }
    }

    private func stopRouter(bundleID: String) {
        forgetRouter(bundleID: bundleID)?.stop()
    }

    private func forgetRouter(bundleID: String) -> ActiveAudioRoute? {
        defer { routeStartTimes[bundleID] = nil }
        let router = routers.removeValue(forKey: bundleID)
        routerTokens[bundleID] = nil
        activeRoutes[bundleID] = nil
        return router
    }

    private func routeInterrupted(bundleID: String, token: UUID) {
        guard routerTokens[bundleID] == token, let route = activeRoutes[bundleID] else { return }
        let ranFor = scheduler.now - (routeStartTimes[bundleID] ?? scheduler.now)
        let hasRunIO = routers[bundleID]?.hasRunIO ?? false
        logger.error("route \(bundleID, privacy: .public) interrupted after \(ranFor, privacy: .public) s (device ran: \(hasRunIO, privacy: .public))")
        stopRouter(bundleID: bundleID)
        if isRestarting(route.deviceUID) {
            reconcile()
        } else if hasRunIO, ranFor >= Self.stableRunTime {
            attempts[bundleID] = nil
            reconcile()
        } else {
            recordFailure(route, message: Self.interruptionMessage(hasRunIO: hasRunIO))
            // The app is no longer routed: the software volume must cover it again.
            reconcileVolumeRoute()
        }
    }

    // MARK: Failures and retries

    private func isWaitingForRetry(_ bundleID: String) -> Bool {
        failedRoutes[bundleID] != nil
    }

    private func recordFailure(_ route: DesiredRoute, message: String) {
        let bundleID = route.bundleID
        let attempt = (attempts[bundleID] ?? 0) + 1
        attempts[bundleID] = attempt
        retryTasks.removeValue(forKey: bundleID)?.cancel()
        var nextRetry: TimeInterval?
        if attempt <= Self.retryDelays.count {
            let delay = Self.retryDelays[attempt - 1]
            nextRetry = scheduler.now + delay
            retryTasks[bundleID] = scheduler.schedule(after: delay) { [weak self] in
                self?.retry(bundleID)
            }
            logger.notice("route \(bundleID, privacy: .public): retry \(attempt, privacy: .public) in \(delay, privacy: .public) s")
        } else {
            logger.error("route \(bundleID, privacy: .public): giving up after \(attempt, privacy: .public) attempts")
        }
        failedRoutes[bundleID] = RouteFailure(route: route, message: message, nextRetry: nextRetry)
    }

    private func retry(_ bundleID: String) {
        retryTasks[bundleID] = nil
        guard failedRoutes.removeValue(forKey: bundleID) != nil else { return }
        reconcile()
    }

    private func clearFailure(_ bundleID: String) {
        retryTasks.removeValue(forKey: bundleID)?.cancel()
        failedRoutes[bundleID] = nil
        attempts[bundleID] = nil
    }

    private func clearAllFailures() {
        for bundleID in Set(failedRoutes.keys).union(attempts.keys) {
            clearFailure(bundleID)
        }
        standbyFailedUID = nil
        clearVolumeFailure()
    }

    private static func interruptionMessage(hasRunIO: Bool) -> String {
        hasRunIO ? "出力が止まりました" : outputNeverRanMessage
    }

    private static func userMessage(_ error: Error) -> String {
        (error as? CoreAudioError)?.userMessage ?? String(describing: error)
    }
}
