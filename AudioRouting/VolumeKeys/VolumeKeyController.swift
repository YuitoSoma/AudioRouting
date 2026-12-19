import AppKit
import ApplicationServices
import Foundation
import Observation
import os

/// A volume key on the keyboard, as macOS reports it: an NSSystemDefined event whose `data1`
/// holds the key code and whether it went down or up.
enum VolumeKey: Equatable, Sendable {
    case up, down, mute

    struct Press: Equatable, Sendable {
        let key: VolumeKey
        let isDown: Bool
        let isRepeat: Bool
    }

    /// NSEvent subtype of the media and volume keys (NX_SUBTYPE_AUX_CONTROL_BUTTONS).
    static let eventSubtype: Int16 = 8

    /// Nil for anything other than a volume key (brightness, play/pause, ...).
    static func press(subtype: Int16, data1: Int) -> Press? {
        guard subtype == eventSubtype else { return nil }
        let key: VolumeKey
        switch (data1 & 0xFFFF_0000) >> 16 {
        case 0: key = .up // NX_KEYTYPE_SOUND_UP
        case 1: key = .down // NX_KEYTYPE_SOUND_DOWN
        case 7: key = .mute // NX_KEYTYPE_MUTE
        default: return nil
        }
        switch (data1 & 0xFF00) >> 8 {
        case 0x0A: return Press(key: key, isDown: true, isRepeat: data1 & 1 != 0)
        case 0x0B: return Press(key: key, isDown: false, isRepeat: false)
        default: return nil
        }
    }
}

/// Sees the volume keys before macOS does. The real one is VolumeKeyEventTap.
@MainActor
protocol VolumeKeyTap: AnyObject {
    /// The "Accessibility" permission, which macOS requires for taking keys.
    var isTrusted: Bool { get }
    /// Shows macOS's own permission prompt.
    func requestTrust()
    /// `handler` returns true to keep the press from macOS. False if the tap could not be created.
    func start(_ handler: @escaping @MainActor (VolumeKey.Press) -> Bool) -> Bool
    func stop()
}

/// Makes the keyboard's volume keys move the Mac-wide software volume while the default output has
/// no volume control of its own (HDMI, DisplayPort). There macOS ignores the keys, also for apps
/// routed to another device. With any other default output the keys are left to macOS.
@MainActor
@Observable
final class VolumeKeyController {
    static let defaultsKey = "VolumeKeysEnabled"
    /// Change per key press, in percent.
    static let step = 5
    static let trustPollInterval: TimeInterval = 2

    private(set) var isEnabled: Bool
    private(set) var isActive = false
    /// Turned on, but macOS has not allowed it yet.
    var needsPermission: Bool { isEnabled && !isActive }

    @ObservationIgnored private let router: RoutingManager
    @ObservationIgnored private let tap: VolumeKeyTap
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let scheduler: Scheduler
    @ObservationIgnored private let showVolume: @MainActor (_ volume: Int, _ muted: Bool) -> Void
    @ObservationIgnored private var trustPoll: ScheduledTask?
    /// Keys whose press was taken; their release must be taken too.
    @ObservationIgnored private var held: Set<VolumeKey> = []
    @ObservationIgnored private let logger = Logger(subsystem: "local.audiorouting", category: "VolumeKeys")

    init(router: RoutingManager, tap: VolumeKeyTap, defaults: UserDefaults = .standard, scheduler: Scheduler,
         showVolume: @escaping @MainActor (_ volume: Int, _ muted: Bool) -> Void) {
        self.router = router
        self.tap = tap
        self.defaults = defaults
        self.scheduler = scheduler
        self.showVolume = showVolume
        isEnabled = defaults.bool(forKey: Self.defaultsKey)
        refresh()
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.defaultsKey)
        if enabled, !tap.isTrusted { tap.requestTrust() }
        refresh()
    }

    /// Starts or stops the tap to match the setting and the permission. While the permission is
    /// missing it is read again every few seconds (macOS sends no notification).
    func refresh() {
        trustPoll?.cancel()
        trustPoll = nil
        guard isEnabled, tap.isTrusted else {
            stop()
            if isEnabled { pollAgain() }
            return
        }
        guard !isActive else { return }
        isActive = tap.start { [weak self] in self?.handle($0) ?? false }
        if !isActive {
            logger.error("volume key tap could not be created")
            pollAgain()
        }
    }

    func stop() {
        trustPoll?.cancel()
        trustPoll = nil
        if isActive { tap.stop() }
        isActive = false
        held = []
    }

    private func pollAgain() {
        trustPoll = scheduler.schedule(after: Self.trustPollInterval) { [weak self] in self?.refresh() }
    }

    /// Whether macOS itself can do nothing with the keys.
    private var defaultOutputLacksVolume: Bool {
        let monitor = router.deviceMonitor
        guard let uid = monitor.defaultOutputUID, let device = monitor.device(uid: uid) else { return false }
        return !device.hasVolumeControl
    }

    /// True if the press was used here.
    private func handle(_ press: VolumeKey.Press) -> Bool {
        guard press.isDown else { return held.remove(press.key) != nil }
        guard defaultOutputLacksVolume else { return false }
        held.insert(press.key)
        switch press.key {
        case .up:
            router.setSoftwareVolume(router.softwareVolume + Self.step, muted: false)
        case .down:
            router.setSoftwareVolume(router.softwareVolume - Self.step, muted: false)
        case .mute:
            if !press.isRepeat { router.setSoftwareVolume(muted: !router.softwareMuted) }
        }
        showVolume(router.softwareVolume, router.softwareMuted)
        return true
    }
}

/// The real tap: an event tap on the login session that only receives NSSystemDefined events.
@MainActor
final class VolumeKeyEventTap: VolumeKeyTap {
    /// NX_SYSDEFINED; CGEventType has no case for it.
    private static let systemDefinedEvent: UInt32 = 14

    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var handler: (@MainActor (VolumeKey.Press) -> Bool)?

    var isTrusted: Bool { AXIsProcessTrusted() }

    func requestTrust() {
        // The value of kAXTrustedCheckOptionPrompt, which Swift 6 rejects as a global variable.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    func start(_ handler: @escaping @MainActor (VolumeKey.Press) -> Bool) -> Bool {
        stop()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1) << Self.systemDefinedEvent,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let tap = Unmanaged<VolumeKeyEventTap>.fromOpaque(context).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    MainActor.assumeIsolated { tap.enableAgain() }
                    return Unmanaged.passUnretained(event)
                }
                guard let nsEvent = NSEvent(cgEvent: event), nsEvent.type == .systemDefined,
                      let press = VolumeKey.press(subtype: nsEvent.subtype.rawValue, data1: nsEvent.data1)
                else { return Unmanaged.passUnretained(event) }
                // The source is on the main run loop, so this is the main thread.
                let isUsed = MainActor.assumeIsolated { tap.handler?(press) ?? false }
                return isUsed ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.port = port
        self.source = source
        self.handler = handler
        return true
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMachPortInvalidate(port) }
        source = nil
        port = nil
        handler = nil
    }

    private func enableAgain() {
        if let port, isTrusted { CGEvent.tapEnable(tap: port, enable: true) }
    }
}
