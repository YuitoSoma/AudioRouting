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

/// Starts a route for a set of process objects to one device. The real one is ProcessRouter.
@MainActor
protocol AudioRouteFactory {
    /// `onInterrupted` is called if the route's IO stops on its own after it started.
    /// `gain` is the Mac-wide software volume times the app's own volume.
    func startRoute(
        bundleID: String, processObjectIDs: [AudioObjectID], device: AudioOutputDevice, gain: Float32,
        onInterrupted: @escaping @MainActor () -> Void
    ) throws -> ActiveAudioRoute

    /// Starts the software volume route: every process except `processObjectIDs` (and
    /// AudioRouting itself), scaled by `gain`, to `device`. `updateProcesses` changes the exclusions.
    func startVolumeRoute(
        excluding processObjectIDs: [AudioObjectID], device: AudioOutputDevice, gain: Float32,
        onInterrupted: @escaping @MainActor () -> Void
    ) throws -> ActiveAudioRoute
}

/// What the menu shows for one app.
enum AppRouteStatus: Equatable, Sendable {
    case systemDefault
    case routed(deviceUID: String)
    /// The saved device is not connected; the app plays through the default output until it returns.
    case deviceMissing(deviceUID: String)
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

    /// Called when `permissionStatus` changes (to start/stop polling for it).
    @ObservationIgnored var onPermissionStatusChange: (@MainActor (AudioCapturePermissionStatus) -> Void)?

    @ObservationIgnored let deviceMonitor: AudioDeviceMonitor
    @ObservationIgnored let processMonitor: AudioProcessMonitor
    @ObservationIgnored private let factory: AudioRouteFactory
    @ObservationIgnored private let permission: AudioCapturePermission
    @ObservationIgnored private let store: SettingsStore
    @ObservationIgnored private let scheduler: Scheduler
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
        scheduler: Scheduler = MainQueueScheduler.shared
    ) {
        self.deviceMonitor = deviceMonitor
        self.processMonitor = processMonitor
        self.factory = factory
        self.permission = permission
        self.store = store
        self.scheduler = scheduler
        settings = store.load()
        permissionStatus = permission.status

        deviceMonitor.onChange = { [weak self] in self?.devicesChanged() }
        processMonitor.onChange = { [weak self] in self?.reconcile() }
        rememberDeviceNames()
        deviceObjectIDs = currentDeviceObjectIDs()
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
        if let name = deviceMonitor.device(uid: deviceUID)?.name {
            settings.deviceNames[deviceUID] = name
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
        rememberDeviceNames()
        let current = currentDeviceObjectIDs()
        // Unplugged and plugged in again before the change was read: same UID, new object. Routes
        // to the old object are dead, and earlier failures no longer count.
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
        let desired: [String: DesiredRoute]
        if permissionStatus == .authorized {
            desired = RoutingPlanner.desiredRoutes(
                settings: settings,
                apps: processMonitor.apps,
                connectedDeviceUIDs: deviceMonitor.deviceUIDs,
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

        for route in plan.destroy {
            stopRouter(bundleID: route.bundleID)
        }
        for route in plan.update {
            updateRouter(route)
        }
        for route in plan.create where !isWaitingForRetry(route.bundleID) {
            startRouter(route)
        }
        reconcileVolumeRoute(rebuild: deviceMonitor.defaultOutputUID.map(rebuildUIDs.contains) ?? false)
    }

    /// Keeps the software volume route in line with the setting, the default output and the
    /// per-app routes (whose processes it leaves out). A gain change never rebuilds the route.
    private func reconcileVolumeRoute(rebuild: Bool = false) {
        // Apps with their own route (another device, or their own volume) get the Mac-wide volume
        // there too, so the volume really is Mac-wide.
        for (bundleID, router) in routers {
            router.setGain(gain(for: bundleID))
        }
        guard SoftwareVolume.isNeeded(volume: settings.softwareVolume, muted: settings.softwareMuted) else {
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
            route.setGain(gain)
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
        startVolumeRoute(device: device, excluded: excluded, gain: gain)
    }

    /// Starts the route before stopping the old one (default output changed), so no audio
    /// plays at full volume in between.
    private func startVolumeRoute(device: AudioOutputDevice, excluded: [AudioObjectID], gain: Float32) {
        let token = UUID()
        do {
            let route = try factory.startVolumeRoute(
                excluding: excluded, device: device, gain: gain,
                onInterrupted: { [weak self] in self?.volumeRouteInterrupted(token: token) }
            )
            volumeRoute?.stop()
            volumeRoute = route
            volumeRouteDeviceUID = device.uid
            volumeRouteExcluded = excluded
            volumeRouteToken = token
            volumeRouteStartTime = scheduler.now
            softwareVolumeState = .on(deviceUID: device.uid)
        } catch {
            logger.error("start volume route -> \(device.uid, privacy: .public): \(error, privacy: .public)")
            stopVolumeRoute()
            recordVolumeFailure(Self.userMessage(error), deviceUID: device.uid)
        }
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
        if hasRunIO, ranFor >= Self.stableRunTime {
            volumeAttempts = 0
            reconcile()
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
            self.reconcile(rebuilding: self.deviceMonitor.deviceUIDs)
        }
    }

    /// Tears down every route (on quit). Settings are kept.
    func stopAll() {
        stopVolumeRoute()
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
        do {
            let router = try factory.startRoute(
                bundleID: bundleID, processObjectIDs: route.processObjectIDs, device: device, gain: gain(for: bundleID),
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
        routers.removeValue(forKey: bundleID)?.stop()
        routerTokens[bundleID] = nil
        routeStartTimes[bundleID] = nil
        activeRoutes[bundleID] = nil
    }

    private func routeInterrupted(bundleID: String, token: UUID) {
        guard routerTokens[bundleID] == token, let route = activeRoutes[bundleID] else { return }
        let ranFor = scheduler.now - (routeStartTimes[bundleID] ?? scheduler.now)
        let hasRunIO = routers[bundleID]?.hasRunIO ?? false
        logger.error("route \(bundleID, privacy: .public) interrupted after \(ranFor, privacy: .public) s (device ran: \(hasRunIO, privacy: .public))")
        stopRouter(bundleID: bundleID)
        if hasRunIO, ranFor >= Self.stableRunTime {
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
        clearVolumeFailure()
    }

    private static func interruptionMessage(hasRunIO: Bool) -> String {
        hasRunIO ? "出力が止まりました" : outputNeverRanMessage
    }

    private static func userMessage(_ error: Error) -> String {
        (error as? CoreAudioError)?.userMessage ?? String(describing: error)
    }
}
