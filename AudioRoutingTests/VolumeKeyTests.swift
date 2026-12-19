import AppKit
import XCTest
@testable import AudioRouting

@MainActor
private final class MockVolumeKeyTap: VolumeKeyTap {
    var isTrusted = true
    var canStart = true
    private(set) var requestCount = 0
    private(set) var handler: (@MainActor (VolumeKey.Press) -> Bool)?

    func requestTrust() { requestCount += 1 }
    func start(_ handler: @escaping @MainActor (VolumeKey.Press) -> Bool) -> Bool {
        guard canStart else { return false }
        self.handler = handler
        return true
    }
    func stop() { handler = nil }

    /// Returns whether the press (or release) was kept from macOS.
    @discardableResult
    func send(_ key: VolumeKey, down: Bool = true, isRepeat: Bool = false) -> Bool {
        handler?(VolumeKey.Press(key: key, isDown: down, isRepeat: isRepeat)) ?? false
    }
}

/// The keyboard's volume keys moving the Mac-wide software volume.
@MainActor
final class VolumeKeyTests: XCTestCase {
    private var system: MockAudioSystem!
    private var factory: MockRouteFactory!
    private var scheduler: ManualScheduler!
    private var tap: MockVolumeKeyTap!
    private var defaults: UserDefaults!
    private var router: RoutingManager!
    private var shown: [String] = []
    private let suite = "VolumeKeyTests"

    override func setUp() async throws {
        system = MockAudioSystem()
        system.devices = [
            .mock(1, "monitor", hasVolumeControl: false), .mock(2, "headphones"),
            .mock(3, "hdmi", hasVolumeControl: false),
        ]
        system.defaultUID = "monitor"
        system.processes = [.mock(10, pid: 100, "com.google.Chrome")]
        factory = MockRouteFactory()
        scheduler = ManualScheduler()
        tap = MockVolumeKeyTap()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        shown = []
        router = RoutingManager(
            deviceMonitor: AudioDeviceMonitor(system: system),
            processMonitor: AudioProcessMonitor(system: system, ownPID: 999, appName: { $0.bundleID }),
            factory: factory, permission: MockPermission(.authorized), store: MemorySettingsStore(), scheduler: scheduler
        )
        router.reconcile()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func makeController(enabled: Bool = true) -> VolumeKeyController {
        defaults.set(enabled, forKey: VolumeKeyController.defaultsKey)
        return VolumeKeyController(router: router, tap: tap, defaults: defaults, scheduler: scheduler,
                                   showVolume: { [weak self] in self?.shown.append($1 ? "muted" : "\($0)") })
    }

    /// The reported problem: the default output is a monitor and the app was sent elsewhere.
    func testKeysChangeTheVolumeOfAnAppRoutedToAnotherDevice() throws {
        let controller = makeController()
        for device in ["hdmi", "headphones"] {
            router.setSoftwareVolume(100, muted: false)
            router.setOutput(app: "com.google.Chrome", deviceUID: device)

            XCTAssertTrue(tap.send(.down))

            XCTAssertEqual(router.softwareVolume, 95)
            let route = try XCTUnwrap(factory.running.first)
            XCTAssertEqual(route.deviceUID, device)
            XCTAssertEqual(route.gain, 0.9025, accuracy: 0.0001)
        }
        XCTAssertTrue(controller.isActive)
    }

    func testKeysAreLeftToMacOSWhenTheDefaultOutputHasAVolume() {
        let controller = makeController()
        system.defaultUID = "headphones"
        system.notifyDevices()

        XCTAssertFalse(tap.send(.down))
        XCTAssertFalse(tap.send(.down, down: false))
        XCTAssertFalse(tap.send(.mute))

        XCTAssertEqual(router.softwareVolume, 100)
        XCTAssertFalse(router.softwareMuted)
        XCTAssertEqual(shown, [])
        XCTAssertTrue(controller.isActive)
    }

    func testVolumeStaysBetween0And100AndIsShown() {
        let controller = makeController()
        XCTAssertTrue(tap.send(.up))
        XCTAssertEqual(router.softwareVolume, 100)
        for _ in 0..<25 { tap.send(.down, isRepeat: true) }
        XCTAssertEqual(router.softwareVolume, 0)
        XCTAssertEqual(shown.first, "100")
        XCTAssertEqual(shown.last, "0")
        XCTAssertTrue(controller.isActive)
    }

    func testMuteTogglesOncePerPressAndVolumeKeysUnmute() {
        let controller = makeController()
        tap.send(.mute)
        tap.send(.mute, isRepeat: true)
        XCTAssertTrue(router.softwareMuted)
        XCTAssertEqual(shown, ["muted", "muted"])
        tap.send(.mute)
        XCTAssertFalse(router.softwareMuted)
        tap.send(.mute)
        tap.send(.down)
        XCTAssertFalse(router.softwareMuted)
        XCTAssertEqual(router.softwareVolume, 95)
        XCTAssertTrue(controller.isActive)
    }

    /// macOS must see both halves of a press or neither, even if the default output changes meanwhile.
    func testReleaseFollowsItsPress() {
        let controller = makeController()
        XCTAssertTrue(tap.send(.up))
        system.defaultUID = "headphones"
        system.notifyDevices()
        XCTAssertTrue(tap.send(.up, down: false))
        XCTAssertFalse(tap.send(.up, down: false))

        XCTAssertFalse(tap.send(.down))
        system.defaultUID = "monitor"
        system.notifyDevices()
        XCTAssertFalse(tap.send(.down, down: false))
        XCTAssertTrue(controller.isActive)
    }

    func testOffByDefaultAndRemembered() {
        defaults.removeObject(forKey: VolumeKeyController.defaultsKey)
        let controller = VolumeKeyController(router: router, tap: tap, defaults: defaults, scheduler: scheduler, showVolume: { _, _ in })
        XCTAssertFalse(controller.isEnabled)
        XCTAssertNil(tap.handler)

        controller.setEnabled(true)
        XCTAssertTrue(controller.isActive)
        XCTAssertEqual(tap.requestCount, 0, "already allowed: no prompt")
        XCTAssertTrue(defaults.bool(forKey: VolumeKeyController.defaultsKey))

        controller.setEnabled(false)
        XCTAssertFalse(controller.isActive)
        XCTAssertNil(tap.handler)
        XCTAssertFalse(defaults.bool(forKey: VolumeKeyController.defaultsKey))
    }

    func testStartsOnceThePermissionIsGranted() {
        tap.isTrusted = false
        let controller = makeController(enabled: false)
        controller.setEnabled(true)
        XCTAssertEqual(tap.requestCount, 1)
        XCTAssertTrue(controller.needsPermission)

        scheduler.advance(by: VolumeKeyController.trustPollInterval * 3)
        XCTAssertFalse(controller.isActive)
        XCTAssertEqual(tap.requestCount, 1, "macOS's prompt is shown once")

        tap.isTrusted = true
        scheduler.advance(by: VolumeKeyController.trustPollInterval)
        XCTAssertTrue(controller.isActive)
        XCTAssertFalse(controller.needsPermission)
        XCTAssertEqual(scheduler.pendingCount, 0, "polling ends")

        tap.isTrusted = false
        controller.refresh()
        XCTAssertFalse(controller.isActive)
        XCTAssertNil(tap.handler)
        controller.setEnabled(false)
        XCTAssertEqual(scheduler.pendingCount, 0)
    }

    func testTapThatCannotBeCreatedIsRetried() {
        tap.canStart = false
        let controller = makeController()
        XCTAssertTrue(controller.needsPermission)
        tap.canStart = true
        scheduler.advance(by: VolumeKeyController.trustPollInterval)
        XCTAssertTrue(controller.isActive)
    }

    func testReadsVolumeKeysFromSystemEvents() throws {
        func press(_ code: Int, _ state: Int, isRepeat: Bool = false) throws -> VolumeKey.Press? {
            let event = try XCTUnwrap(NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                subtype: VolumeKey.eventSubtype, data1: code << 16 | state << 8 | (isRepeat ? 1 : 0), data2: -1
            ))
            // Through CGEvent and back, as the event tap receives it.
            let received = try XCTUnwrap(NSEvent(cgEvent: try XCTUnwrap(event.cgEvent)))
            return VolumeKey.press(subtype: received.subtype.rawValue, data1: received.data1)
        }
        XCTAssertEqual(try press(0, 0x0A), .init(key: .up, isDown: true, isRepeat: false))
        XCTAssertEqual(try press(1, 0x0A, isRepeat: true), .init(key: .down, isDown: true, isRepeat: true))
        XCTAssertEqual(try press(7, 0x0B), .init(key: .mute, isDown: false, isRepeat: false))
        XCTAssertNil(try press(16, 0x0A), "play/pause")
        XCTAssertNil(VolumeKey.press(subtype: 7, data1: 0x0A00), "another kind of system event")
    }

    /// The real devices on this Mac: whatever macOS can change must not be taken over.
    func testVolumeControlOfRealDevices() {
        for device in CoreAudioSystem().outputDevices() {
            print("volume control: \(device.name) \(device.hasVolumeControl)")
            if device.uid.hasPrefix("BuiltIn") { XCTAssertTrue(device.hasVolumeControl, device.name) }
        }
    }
}
