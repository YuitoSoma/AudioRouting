import CoreAudio
import XCTest
@testable import AudioRouting

/// Per-app volume: when a route exists for it, its gain, and what is saved.
@MainActor
final class AppVolumeTests: XCTestCase {
    private let spotify = "com.spotify.client"
    private var system: MockAudioSystem!
    private var factory: MockRouteFactory!
    private var permission: MockPermission!
    private var store: MemorySettingsStore!
    private var scheduler: ManualScheduler!

    override func setUp() async throws {
        system = MockAudioSystem()
        system.devices = [.mock(1, "speakers"), .mock(2, "headphones")]
        system.defaultUID = "speakers"
        system.processes = [.mock(10, pid: 100, "com.spotify.client"), .mock(20, pid: 200, "us.zoom.xos")]
        factory = MockRouteFactory()
        permission = MockPermission(.authorized)
        store = MemorySettingsStore()
        scheduler = ManualScheduler()
    }

    private func makeManager() -> RoutingManager {
        let manager = RoutingManager(
            deviceMonitor: AudioDeviceMonitor(system: system),
            processMonitor: AudioProcessMonitor(system: system, ownPID: 999, appName: { $0.bundleID }),
            factory: factory, permission: permission, store: store, scheduler: scheduler
        )
        manager.reconcile()
        return manager
    }

    func testLoweringOneAppRoutesOnlyThatAppToTheDefaultOutput() throws {
        let manager = makeManager()

        manager.setAppVolume(app: spotify, 50)

        XCTAssertEqual(factory.running.count, 1)
        let route = try XCTUnwrap(factory.running.first)
        XCTAssertEqual(route.deviceUID, "speakers")
        XCTAssertEqual(route.processObjectIDs, [10])
        XCTAssertEqual(route.gain, 0.25, accuracy: 0.0001)
        XCTAssertTrue(factory.runningVolume.isEmpty)
        XCTAssertEqual(store.stored.appVolumes, [spotify: AppVolume(volume: 50)])
        XCTAssertEqual(manager.status(for: spotify), .systemDefault)
        XCTAssertNil(manager.appVolumeProblem(for: spotify))
    }

    func testChangingVolumeAndMuteKeepsTheRoute() throws {
        let manager = makeManager()
        manager.setAppVolume(app: spotify, 50)
        let route = try XCTUnwrap(factory.running.first)

        manager.setAppVolume(app: spotify, 20)
        XCTAssertEqual(route.gain, 0.04, accuracy: 0.0001)
        manager.setAppVolume(app: spotify, muted: true)
        XCTAssertEqual(route.gain, 0)
        manager.setAppVolume(app: spotify, muted: false)
        XCTAssertEqual(route.gain, 0.04, accuracy: 0.0001, "the volume is kept while muted")
        XCTAssertEqual(factory.started.count, 1)
    }

    func testBackToFullVolumeRemovesRouteAndSetting() {
        let manager = makeManager()
        manager.setAppVolume(app: spotify, 50)

        manager.setAppVolume(app: spotify, 100)

        XCTAssertTrue(factory.running.isEmpty)
        XCTAssertEqual(store.stored.appVolumes, [:])
    }

    func testRoutedAppsHaveIndependentVolumes() throws {
        let manager = makeManager()
        manager.setOutput(app: spotify, deviceUID: "headphones")
        manager.setAppVolume(app: spotify, 50)
        manager.setAppVolume(app: "us.zoom.xos", 80)

        let gains = Dictionary(uniqueKeysWithValues: factory.running.map { ($0.bundleID, $0.gain) })
        XCTAssertEqual(try XCTUnwrap(gains[spotify]), 0.25, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(gains["us.zoom.xos"]), 0.64, accuracy: 0.0001)
        XCTAssertEqual(factory.started.count, 2, "the routed app keeps its route")

        manager.setAppVolume(app: spotify, 100)
        XCTAssertEqual(factory.running.first { $0.bundleID == spotify }?.gain, 1)
        XCTAssertEqual(factory.running.count, 2, "still routed to the headphones")
    }

    func testMultipliesWithMacWideVolumeWithoutTappingTwice() throws {
        let manager = makeManager()
        manager.setAppVolume(app: spotify, 50)

        manager.setSoftwareVolume(50)

        XCTAssertEqual(try XCTUnwrap(factory.running.first).gain, 0.0625, accuracy: 0.0001)
        let macWide = try XCTUnwrap(factory.runningVolume.first)
        XCTAssertEqual(macWide.gain, 0.25, accuracy: 0.0001)
        XCTAssertEqual(macWide.processObjectIDs, [10], "the app's own route plays it")
    }

    func testFollowsDefaultOutputStartingNewRouteFirst() {
        let manager = makeManager()
        manager.setAppVolume(app: spotify, 50)

        system.defaultUID = "headphones"
        manager.deviceMonitor.refresh()

        XCTAssertEqual(factory.events.suffix(2), ["start \(spotify) headphones", "stop \(spotify) speakers"])
        XCTAssertEqual(factory.running.first?.gain, 0.25)
    }

    func testSavedDeviceMissingKeepsVolumeOnDefaultOutput() {
        store.stored = AppRoutingSettings(routes: [spotify: "airpods"], appVolumes: [spotify: AppVolume(volume: 50)])

        let manager = makeManager()

        XCTAssertEqual(factory.running.map(\.deviceUID), ["speakers"])
        XCTAssertEqual(manager.status(for: spotify), .deviceMissing(deviceUID: "airpods"))

        system.devices.append(.mock(3, "airpods"))
        manager.deviceMonitor.refresh()
        XCTAssertEqual(factory.running.map(\.deviceUID), ["airpods"])
        XCTAssertEqual(factory.running.first?.gain, 0.25)
    }

    func testFailureIsReportedAndRetried() {
        factory.failingDeviceUIDs = ["speakers"]
        let manager = makeManager()

        manager.setAppVolume(app: spotify, 50)

        guard case .failed = manager.appVolumeProblem(for: spotify) else { return XCTFail("expected a failure") }
        XCTAssertEqual(manager.overallState, .needsAttention)
        factory.failingDeviceUIDs = []
        scheduler.advance(by: RoutingManager.retryDelays[0])
        XCTAssertNil(manager.appVolumeProblem(for: spotify))
        XCTAssertEqual(factory.running.first?.gain, 0.25)
    }

    func testAsksForPermissionAndReportsWhenDenied() {
        permission.status = .unknown
        permission.grantOnRequest = false
        let manager = makeManager()

        manager.setAppVolume(app: spotify, 50)

        XCTAssertEqual(permission.requestCount, 1)
        XCTAssertTrue(factory.running.isEmpty)
        XCTAssertEqual(manager.appVolumeProblem(for: spotify), .needsPermission)
        XCTAssertEqual(manager.overallState, .needsAttention)
    }

    func testNoDefaultOutput() {
        system.defaultUID = nil
        let manager = makeManager()

        manager.setAppVolume(app: spotify, 50)

        XCTAssertEqual(manager.appVolumeProblem(for: spotify), .noDevice)
    }

    func testChangingOutputKeepsVolumeAndRemovingSettingsClearsBoth() {
        let manager = makeManager()
        manager.setOutput(app: spotify, deviceUID: "headphones")
        manager.setAppVolume(app: spotify, 50)

        manager.revertToDefault(app: spotify)
        XCTAssertEqual(factory.running.map(\.deviceUID), ["speakers"])
        XCTAssertEqual(manager.appVolume(for: spotify).volume, 50)

        manager.removeSettings(app: spotify)
        XCTAssertTrue(factory.running.isEmpty)
        XCTAssertEqual(store.stored, AppRoutingSettings())
    }

    func testSavedListIncludesVolumeOnlyApps() {
        let entries = SavedRouteList.entries(
            settings: AppRoutingSettings(routes: ["b": "hp"], appVolumes: ["a": AppVolume(volume: 30), "b": AppVolume(muted: true)]),
            appName: { $0.uppercased() }, deviceName: { $0 }
        )
        XCTAssertEqual(entries.map(\.title), ["A · 音量 30%", "B → hp · 消音"])
    }

    func testSettingsRoundTripClampAndOldFormat() throws {
        let settings = AppRoutingSettings(appVolumes: [spotify: AppVolume(volume: 40, muted: true)])
        XCTAssertEqual(try JSONDecoder().decode(AppRoutingSettings.self, from: JSONEncoder().encode(settings)), settings)
        let clamped = try JSONDecoder().decode(AppRoutingSettings.self, from: Data(#"{"appVolumes":{"a":{"volume":900}}}"#.utf8))
        XCTAssertEqual(clamped.appVolumes["a"], .full)
        let old = try JSONDecoder().decode(AppRoutingSettings.self, from: Data(#"{"routes":{"a":"b"}}"#.utf8))
        XCTAssertEqual(old.appVolumes, [:])
    }
}
