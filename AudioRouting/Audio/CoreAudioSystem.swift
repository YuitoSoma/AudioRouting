import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import os

/// The real AudioSystem, backed by the Core Audio HAL.
@MainActor
final class CoreAudioSystem: AudioSystem {
    private let logger = Logger(subsystem: "local.audiorouting", category: "CoreAudioSystem")
    private let ownerResolver = AppOwnerResolver()
    private let scheduler: Scheduler
    /// What never changes for a Core Audio object (a device's UID and transport, a process's pid
    /// and bundle ID), so a refresh asks coreaudiod only for what can change. Every property read
    /// is a round trip to coreaudiod on the main thread; this cuts a process refresh from three per
    /// process to one. Object IDs are only reused after coreaudiod restarts, which clears both.
    private var deviceFacts = ObjectInfoCache<DeviceFacts>()
    private var processFacts = ObjectInfoCache<ProcessFacts>()

    private struct DeviceFacts {
        let uid: String
        let isDisplay: Bool
    }

    private struct ProcessFacts {
        let pid: pid_t
        let bundleID: String
    }

    init(scheduler: Scheduler = MainQueueScheduler.shared) {
        self.scheduler = scheduler
    }

    func outputDevices() -> [AudioOutputDevice] {
        let ids: [AudioObjectID]
        do {
            ids = try CoreAudioProperty.array(CoreAudioProperty.systemObject, kAudioHardwarePropertyDevices)
        } catch {
            logger.error("device list: \(error, privacy: .public)")
            return []
        }
        deviceFacts.retain(ids)
        return ids.compactMap { id in
            // Our own aggregates are left out before anything else is asked about them.
            guard let info = info(ofDevice: id),
                  !info.uid.hasPrefix(AudioRoutingConstants.aggregateUIDPrefix),
                  hasOutputStreams(id)
            else { return nil }
            let name = (try? CoreAudioProperty.string(id, kAudioObjectPropertyName)) ?? info.uid
            return AudioOutputDevice(objectID: id, uid: info.uid, name: name, hasVolumeControl: hasVolumeControl(id), isDisplay: info.isDisplay)
        }
    }

    private func info(ofDevice id: AudioObjectID) -> DeviceFacts? {
        deviceFacts.value(for: id, keep: { !$0.uid.isEmpty }) {
            guard let uid = try? CoreAudioProperty.string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            return DeviceFacts(uid: uid, isDisplay: isDisplay(id))
        }
    }

    func defaultOutputDeviceUID() -> String? { deviceUID(kAudioHardwarePropertyDefaultOutputDevice) }
    func setDefaultOutputDevice(_ device: AudioOutputDevice) -> Bool { set(kAudioHardwarePropertyDefaultOutputDevice, device) }
    func systemSoundDeviceUID() -> String? { deviceUID(kAudioHardwarePropertyDefaultSystemOutputDevice) }
    func setSystemSoundDevice(_ device: AudioOutputDevice) -> Bool { set(kAudioHardwarePropertyDefaultSystemOutputDevice, device) }

    private func deviceUID(_ selector: AudioObjectPropertySelector) -> String? {
        guard let id: AudioObjectID = try? CoreAudioProperty.value(
            CoreAudioProperty.systemObject, selector, initial: AudioObjectID(kAudioObjectUnknown)
        ), id != kAudioObjectUnknown else { return nil }
        return info(ofDevice: id)?.uid
    }

    private func set(_ selector: AudioObjectPropertySelector, _ device: AudioOutputDevice) -> Bool {
        var id = device.objectID
        var address = CoreAudioProperty.address(selector)
        let status = AudioObjectSetPropertyData(
            CoreAudioProperty.systemObject, &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &id
        )
        if status != noErr {
            logger.error("set \(CoreAudioProperty.fourCC(selector), privacy: .public): \(CoreAudioError.statusCode(status), privacy: .public)")
        }
        return status == noErr
    }

    func audioProcesses() -> [AudioProcess] {
        let ids: [AudioObjectID]
        do {
            ids = try CoreAudioProperty.array(CoreAudioProperty.systemObject, kAudioHardwarePropertyProcessObjectList)
        } catch {
            logger.error("process list: \(error, privacy: .public)")
            return []
        }
        processFacts.retain(ids)
        let processes: [AudioProcess] = ids.compactMap { id in
            // A bundle ID that is not known yet is asked for again next time.
            guard let info = processFacts.value(for: id, keep: { !$0.bundleID.isEmpty }, read: {
                guard let pid: pid_t = try? CoreAudioProperty.value(id, kAudioProcessPropertyPID, initial: pid_t(-1)),
                      pid > 0
                else { return nil }
                return ProcessFacts(pid: pid, bundleID: (try? CoreAudioProperty.string(id, kAudioProcessPropertyBundleID)) ?? "")
            }) else { return nil }
            let pid = info.pid, bundleID = info.bundleID
            let running: UInt32 = (try? CoreAudioProperty.value(id, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))) ?? 0
            let owner = ownerResolver.owner(pid: pid, bundleID: bundleID)
            return AudioProcess(objectID: id, pid: pid, bundleID: bundleID, isRunningOutput: running != 0,
                                appBundleID: owner.bundleID, appPID: owner.pid, isUserApp: owner.isUserApp)
        }
        ownerResolver.retain(pids: Set(processes.map(\.pid)))
        return processes
    }

    func observeDevices(_ handler: @escaping @MainActor () -> Void) -> AudioObservation {
        let observations = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDefaultSystemOutputDevice,
        ].map { selector in
            RetryingObservation.start(scheduler: scheduler, onGiveUp: handler) {
                CoreAudioProperty.listen(CoreAudioProperty.systemObject, selector, handler: handler)
            }
        }
        return AudioObservation { observations.forEach { $0.invalidate() } }
    }

    func observeServiceRestart(_ handler: @escaping @MainActor () -> Void) -> AudioObservation {
        RetryingObservation.start(scheduler: scheduler) { [weak self] in
            CoreAudioProperty.listen(CoreAudioProperty.systemObject, kAudioHardwarePropertyServiceRestarted) {
                // The new coreaudiod numbers its objects afresh.
                self?.deviceFacts.removeAll()
                self?.processFacts.removeAll()
                handler()
            }
        }
    }

    func observeProcesses(_ handler: @escaping @MainActor () -> Void) -> AudioObservation {
        let observer = ProcessListObserver(scheduler: scheduler, handler: handler)
        // An app that just launched may have been looked up before NSRunningApplication knew it
        // (and so not been listed as a user app); look its processes up again.
        let launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.ownerResolver.removeAll()
                handler()
            }
        }
        return AudioObservation {
            NSWorkspace.shared.notificationCenter.removeObserver(launchObserver)
            MainActor.assumeIsolated { observer.stop() }
        }
    }

    /// The volume macOS's own slider and volume keys change (it covers devices that only have
    /// per-channel controls).
    private func hasVolumeControl(_ device: AudioObjectID) -> Bool {
        var address = CoreAudioProperty.address(
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput
        )
        var isSettable = DarwinBoolean(false)
        return AudioObjectHasProperty(device, &address)
            && AudioObjectIsPropertySettable(device, &address, &isSettable) == noErr && isSettable.boolValue
    }

    private func isDisplay(_ device: AudioObjectID) -> Bool {
        let transport: UInt32 = (try? CoreAudioProperty.value(device, kAudioDevicePropertyTransportType, initial: 0)) ?? 0
        return transport == kAudioDeviceTransportTypeHDMI || transport == kAudioDeviceTransportTypeDisplayPort
    }

    private func hasOutputStreams(_ device: AudioObjectID) -> Bool {
        let streams: [AudioStreamID] = (try? CoreAudioProperty.array(
            device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput
        )) ?? []
        return !streams.isEmpty
    }
}

/// Watches the process list, and each process's running state, re-registering per-process
/// listeners whenever the list changes.
@MainActor
private final class ProcessListObserver {
    /// A new process object usually appears before it starts output, so its flags must be watched.
    /// `IsRunningOutput` alone is not enough: on macOS 27 its listener never fires when playback
    /// starts, while `IsRunning` does (observed with afplay).
    private static let perProcessSelectors = [
        kAudioProcessPropertyIsRunning,
        kAudioProcessPropertyIsRunningOutput,
    ]

    private let handler: @MainActor () -> Void
    private var listObservation: AudioObservation?
    private var perProcess: [AudioObjectID: [AudioObservation]] = [:]

    init(scheduler: Scheduler, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        listObservation = RetryingObservation.start(scheduler: scheduler, onGiveUp: handler) { [weak self] in
            CoreAudioProperty.listen(CoreAudioProperty.systemObject, kAudioHardwarePropertyProcessObjectList) {
                self?.syncProcessListeners()
                self?.handler()
            }
        }
        syncProcessListeners()
    }

    func stop() {
        listObservation?.invalidate()
        listObservation = nil
        perProcess.values.joined().forEach { $0.invalidate() }
        perProcess.removeAll()
    }

    private func syncProcessListeners() {
        let ids: [AudioObjectID] = (try? CoreAudioProperty.array(
            CoreAudioProperty.systemObject, kAudioHardwarePropertyProcessObjectList
        )) ?? []
        let current = Set(ids)
        for (id, observations) in perProcess where !current.contains(id) {
            observations.forEach { $0.discard() }
            perProcess[id] = nil
        }
        for id in current where perProcess[id] == nil {
            // A failure is logged by `listen`; the process may already be gone, so it is not retried.
            perProcess[id] = Self.perProcessSelectors.compactMap { selector in
                CoreAudioProperty.listen(id, selector) { [weak self] in
                    self?.handler()
                }
            }
        }
    }
}

/// A Core Audio listener that is registered again later if Core Audio refuses it at first
/// (e.g. while coreaudiod is restarting). Gives up after the last delay; `onGiveUp` can then
/// fall back to polling once so the caller's state is at least refreshed.
@MainActor
final class RetryingObservation {
    static let defaultDelays: [TimeInterval] = [0.5, 1, 2, 5, 10, 30]

    private let register: @MainActor () -> AudioObservation?
    private let scheduler: Scheduler
    private let delays: [TimeInterval]
    private let onGiveUp: (@MainActor () -> Void)?
    private var current: AudioObservation?
    private var retry: ScheduledTask?
    private var attempts = 0
    private let logger = Logger(subsystem: "local.audiorouting", category: "RetryingObservation")

    private(set) var isRegistered = false

    private init(scheduler: Scheduler, delays: [TimeInterval], onGiveUp: (@MainActor () -> Void)?,
                 register: @escaping @MainActor () -> AudioObservation?) {
        self.scheduler = scheduler
        self.delays = delays
        self.onGiveUp = onGiveUp
        self.register = register
    }

    /// Registers now and returns an observation that also cancels pending retries.
    static func start(
        scheduler: Scheduler,
        delays: [TimeInterval] = defaultDelays,
        onGiveUp: (@MainActor () -> Void)? = nil,
        register: @escaping @MainActor () -> AudioObservation?
    ) -> AudioObservation {
        let retrying = RetryingObservation(scheduler: scheduler, delays: delays, onGiveUp: onGiveUp, register: register)
        retrying.attempt()
        return AudioObservation {
            MainActor.assumeIsolated { retrying.invalidate() }
        }
    }

    private func attempt() {
        retry = nil
        if let observation = register() {
            current = observation
            isRegistered = true
            if attempts > 0 { logger.notice("listener registered after \(self.attempts, privacy: .public) retries") }
            return
        }
        guard attempts < delays.count else {
            logger.error("listener registration failed; giving up after \(self.attempts, privacy: .public) retries")
            onGiveUp?()
            return
        }
        let delay = delays[attempts]
        attempts += 1
        logger.error("listener registration failed; retrying in \(delay, privacy: .public) s")
        retry = scheduler.schedule(after: delay) { [weak self] in self?.attempt() }
    }

    func invalidate() {
        retry?.cancel()
        retry = nil
        current?.invalidate()
        current = nil
        isRegistered = false
    }
}
