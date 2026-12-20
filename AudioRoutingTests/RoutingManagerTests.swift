import XCTest
@testable import AudioRouting

@MainActor
final class RoutingManagerTests: XCTestCase {
    private var system: MockAudioSystem!
    private var factory: MockRouteFactory!
    private var permission: MockPermission!
    private var store: MemorySettingsStore!
    private var scheduler: ManualScheduler!

    override func setUp() async throws {
        system = MockAudioSystem()
        system.devices = [.mock(1, "speakers"), .mock(2, "headphones"), .mock(3, "hdmi")]
        system.defaultUID = "speakers"
        system.processes = [
            .mock(10, pid: 100, "com.spotify.client"),
            .mock(20, pid: 200, "us.zoom.xos"),
        ]
        factory = MockRouteFactory()
        permission = MockPermission(.authorized)
        store = MemorySettingsStore()
        scheduler = ManualScheduler()
    }

    private func makeManager() -> RoutingManager {
        let manager = RoutingManager(
            deviceMonitor: AudioDeviceMonitor(system: system),
            processMonitor: AudioProcessMonitor(system: system, ownPID: 999, appName: { $0.bundleID }),
            factory: factory,
            permission: permission,
            store: store,
            scheduler: scheduler
        )
        manager.reconcile()
        return manager
    }

    // MARK: Settings

    func testSetOutputStartsRouteAndSaves() {
        let manager = makeManager()

        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        XCTAssertEqual(factory.running.map(\.deviceUID), ["headphones"])
        XCTAssertEqual(factory.running.first?.processObjectIDs, [10])
        XCTAssertEqual(store.stored.routes, ["com.spotify.client": "headphones"])
        XCTAssertEqual(manager.status(for: "com.spotify.client"), .routed(deviceUID: "headphones"))
        XCTAssertEqual(manager.status(for: "us.zoom.xos"), .systemDefault)
    }

    func testRestoresSavedRoutesOnLaunch() {
        store.stored = AppRoutingSettings(routes: ["com.spotify.client": "headphones"])

        _ = makeManager()

        XCTAssertEqual(factory.running.map(\.bundleID), ["com.spotify.client"])
    }

    func testReconcileIsIdempotent() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        manager.reconcile()
        manager.reconcile()

        XCTAssertEqual(factory.started.count, 1)
    }

    // MARK: Switching devices

    func testSwitchingDeviceStartsNewRouteBeforeStoppingOld() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        manager.setOutput(app: "com.spotify.client", deviceUID: "hdmi")

        XCTAssertEqual(factory.events, [
            "start com.spotify.client headphones",
            "mute com.spotify.client headphones",
            "start com.spotify.client hdmi",
            "stop com.spotify.client headphones",
        ])
    }

    func testSwitchingToFailingDeviceStopsOldRoute() {
        factory.failingDeviceUIDs = ["hdmi"]
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        manager.setOutput(app: "com.spotify.client", deviceUID: "hdmi")

        XCTAssertTrue(factory.running.isEmpty, "the old device is no longer wanted")
        guard case .failed(deviceUID: "hdmi", _) = manager.status(for: "com.spotify.client") else {
            return XCTFail("expected failed, got \(manager.status(for: "com.spotify.client"))")
        }
    }

    func testSwitchingDeviceDestroysOldRouteAndCreatesNew() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        let old = factory.started[0]

        manager.setOutput(app: "com.spotify.client", deviceUID: "hdmi")

        XCTAssertTrue(old.isStopped)
        XCTAssertEqual(factory.running.map(\.deviceUID), ["hdmi"])
    }

    func testRevertToDefaultDestroysRouteAndForgetsSetting() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        manager.revertToDefault(app: "com.spotify.client")

        XCTAssertTrue(factory.running.isEmpty)
        XCTAssertEqual(store.stored.routes, [:])
        XCTAssertEqual(manager.status(for: "com.spotify.client"), .systemDefault)
    }

    func testSetOutputNilRevertsToDefault() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        manager.setOutput(app: "com.spotify.client", deviceUID: nil)

        XCTAssertTrue(factory.running.isEmpty)
        XCTAssertNil(manager.selectedDeviceUID(for: "com.spotify.client"))
    }

    func testRoutingToCurrentDefaultNeedsNoTap() {
        let manager = makeManager()

        manager.setOutput(app: "com.spotify.client", deviceUID: "speakers")

        XCTAssertTrue(factory.started.isEmpty)
        XCTAssertEqual(manager.status(for: "com.spotify.client"), .routed(deviceUID: "speakers"))
    }

    func testDefaultOutputChangeAddsOrRemovesTap() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "speakers")

        system.defaultUID = "headphones"
        system.notifyDevices()
        XCTAssertEqual(factory.running.map(\.deviceUID), ["speakers"])

        system.defaultUID = "speakers"
        system.notifyDevices()
        XCTAssertTrue(factory.running.isEmpty)
        _ = manager
    }

    // MARK: Device disconnect / reconnect

    func testDisconnectFallsBackToDefaultAndReconnectRestores() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        let first = factory.started[0]

        system.devices.removeAll { $0.uid == "headphones" }
        system.notifyDevices()

        XCTAssertTrue(first.isStopped)
        XCTAssertTrue(factory.running.isEmpty)
        XCTAssertEqual(manager.status(for: "com.spotify.client"), .deviceMissing(deviceUID: "headphones"))
        XCTAssertEqual(store.stored.routes, ["com.spotify.client": "headphones"], "setting is kept while unplugged")

        system.devices.append(.mock(4, "headphones"))
        system.notifyDevices()

        XCTAssertEqual(factory.running.map(\.deviceUID), ["headphones"])
        XCTAssertEqual(manager.status(for: "com.spotify.client"), .routed(deviceUID: "headphones"))
    }

    func testDisconnectOnlyAffectsAppsOnThatDevice() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        manager.setOutput(app: "us.zoom.xos", deviceUID: "hdmi")

        system.devices.removeAll { $0.uid == "headphones" }
        system.notifyDevices()

        XCTAssertEqual(factory.running.map(\.bundleID), ["us.zoom.xos"])
    }

    // MARK: App quit / launch

    func testAppQuitDestroysRouteAndRelaunchRestoresIt() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        system.processes.removeAll { $0.bundleID == "com.spotify.client" }
        system.notifyProcesses()
        XCTAssertTrue(factory.running.isEmpty)

        system.processes.append(.mock(30, pid: 300, "com.spotify.client"))
        system.notifyProcesses()
        XCTAssertEqual(factory.running.map(\.processObjectIDs), [[30]])
        _ = manager
    }

    func testNewHelperProcessUpdatesTapInPlace() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        system.processes.append(.mock(11, pid: 101, "com.spotify.client"))
        system.notifyProcesses()

        XCTAssertEqual(factory.started.count, 1, "no new tap/aggregate")
        XCTAssertFalse(factory.started[0].isStopped)
        XCTAssertEqual(factory.started[0].updateCount, 1)
        XCTAssertEqual(factory.running.map(\.processObjectIDs), [[10, 11]])
        XCTAssertEqual(manager.activeRoutes["com.spotify.client"]?.processObjectIDs, [10, 11])

        system.processes.removeAll { $0.objectID == 11 }
        system.notifyProcesses()
        XCTAssertEqual(factory.started.count, 1)
        XCTAssertEqual(factory.running.map(\.processObjectIDs), [[10]])
    }

    func testFailedTapUpdateRebuildsNewRouteBeforeStoppingOld() {
        factory.failUpdates = true
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        system.processes.append(.mock(11, pid: 101, "com.spotify.client"))
        system.notifyProcesses()

        XCTAssertEqual(factory.events, [
            "start com.spotify.client headphones",
            "start com.spotify.client headphones",
            "stop com.spotify.client headphones",
        ])
        XCTAssertEqual(factory.running.map(\.processObjectIDs), [[10, 11]])
        _ = manager
    }

    func testStopAllStopsEverythingButKeepsSettings() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        manager.setOutput(app: "us.zoom.xos", deviceUID: "hdmi")

        manager.stopAll()

        XCTAssertTrue(factory.running.isEmpty)
        XCTAssertEqual(store.stored.routes.count, 2)
    }

    // MARK: Failures

    func testFailedStartIsReportedAndNotRetriedInALoop() {
        factory.failingDeviceUIDs = ["headphones"]
        let manager = makeManager()

        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        manager.reconcile()
        system.notifyProcesses()

        XCTAssertTrue(factory.started.isEmpty)
        XCTAssertEqual(factory.startAttempts, 1, "not retried before its back-off delay")
        guard case .failed(deviceUID: "headphones", _) = manager.status(for: "com.spotify.client") else {
            return XCTFail("expected failed, got \(manager.status(for: "com.spotify.client"))")
        }

        factory.failingDeviceUIDs = []
        manager.setOutput(app: "com.spotify.client", deviceUID: "hdmi")
        XCTAssertEqual(factory.running.map(\.deviceUID), ["hdmi"])
    }

    // MARK: Permission

    func testNoPermissionCreatesNoRoutesAndReportsIt() {
        permission = MockPermission(.denied)
        let manager = makeManager()

        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        XCTAssertTrue(factory.started.isEmpty)
        XCTAssertEqual(manager.permissionStatus, .denied)
        XCTAssertEqual(manager.status(for: "com.spotify.client"), .needsPermission(deviceUID: "headphones"))
        XCTAssertEqual(permission.requestCount, 0, "a denied permission is not re-requested; the UI points to System Settings")
    }

    func testUnknownPermissionIsRequestedThenRoutes() {
        permission = MockPermission(.unknown)
        let manager = makeManager()
        XCTAssertTrue(factory.started.isEmpty)

        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        XCTAssertEqual(permission.requestCount, 1)
        XCTAssertEqual(manager.permissionStatus, .authorized)
        XCTAssertEqual(factory.running.map(\.deviceUID), ["headphones"])
    }

    func testRefusedRequestLeavesNoRoutes() {
        permission = MockPermission(.unknown)
        permission.grantOnRequest = false
        let manager = makeManager()

        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        XCTAssertTrue(factory.started.isEmpty)
        XCTAssertEqual(manager.status(for: "com.spotify.client"), .needsPermission(deviceUID: "headphones"))
    }

    func testRevokedPermissionTearsDownRoutes() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        permission.status = .denied
        manager.reconcile()

        XCTAssertTrue(factory.running.isEmpty)
        XCTAssertEqual(manager.permissionStatus, .denied)
    }

    // MARK: Retry, permission changes, service restart

    func testChoosingOutputAgainRetriesAFailedRoute() {
        factory.failingDeviceUIDs = ["headphones"]
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        XCTAssertTrue(factory.started.isEmpty)

        factory.failingDeviceUIDs = []
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        XCTAssertEqual(factory.running.map(\.deviceUID), ["headphones"])
        XCTAssertEqual(manager.status(for: "com.spotify.client"), .routed(deviceUID: "headphones"))
    }

    func testPermissionGrantedLaterIsPickedUpByRefresh() {
        permission = MockPermission(.denied)
        store.stored = AppRoutingSettings(routes: ["com.spotify.client": "headphones"])
        let manager = makeManager()
        XCTAssertTrue(factory.started.isEmpty)

        manager.refreshPermission()
        XCTAssertTrue(factory.started.isEmpty, "nothing changed yet")

        permission.status = .authorized
        manager.refreshPermission()

        XCTAssertEqual(manager.permissionStatus, .authorized)
        XCTAssertEqual(factory.running.map(\.deviceUID), ["headphones"])
    }

    func testServiceRestartRebuildsRoutesEvenWithSameObjectIDs() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        let before = factory.started[0]

        manager.audioServiceRestarted()

        XCTAssertTrue(before.isStopped)
        XCTAssertEqual(factory.running.count, 1)
        XCTAssertFalse(factory.running[0] === before)
        XCTAssertEqual(system.deviceObserverCount, 1, "monitors re-subscribed without piling up observers")
        XCTAssertEqual(system.processObserverCount, 1)
    }

    func testServiceRestartClearsFailures() {
        factory.failingDeviceUIDs = ["headphones"]
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        factory.failingDeviceUIDs = []
        manager.audioServiceRestarted()

        XCTAssertEqual(factory.running.map(\.deviceUID), ["headphones"])
    }

    // MARK: Automatic retries (back-off)

    func testFailedStartIsRetriedWithBackoffThenGivesUp() {
        factory.failingDeviceUIDs = ["headphones"]
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        XCTAssertEqual(factory.startAttempts, 1)
        XCTAssertEqual(manager.failure(for: "com.spotify.client")?.willRetry, true)

        for (index, delay) in RoutingManager.retryDelays.enumerated() {
            XCTAssertEqual(scheduler.pendingDelays, [delay])
            scheduler.advance(by: delay - 0.1)
            XCTAssertEqual(factory.startAttempts, index + 1, "not before the delay")
            scheduler.advance(by: 0.1)
            XCTAssertEqual(factory.startAttempts, index + 2)
        }

        XCTAssertEqual(scheduler.pendingCount, 0, "gave up")
        XCTAssertEqual(manager.failure(for: "com.spotify.client")?.willRetry, false)
        guard case .failed = manager.status(for: "com.spotify.client") else { return XCTFail() }

        scheduler.advance(by: 3600)
        XCTAssertEqual(factory.startAttempts, 1 + RoutingManager.retryDelays.count)

        factory.failingDeviceUIDs = []
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        XCTAssertEqual(factory.running.map(\.deviceUID), ["headphones"], "choosing again still retries")
    }

    func testRetrySucceedsOnceTheDeviceWorks() {
        factory.failingDeviceUIDs = ["headphones"]
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        factory.failingDeviceUIDs = []
        scheduler.advance(by: RoutingManager.retryDelays[0])

        XCTAssertEqual(factory.running.map(\.deviceUID), ["headphones"])
        XCTAssertEqual(manager.status(for: "com.spotify.client"), .routed(deviceUID: "headphones"))
        XCTAssertNil(manager.failure(for: "com.spotify.client"))
    }

    func testRetryIsCancelledWhenTheUserRevertsToDefault() {
        factory.failingDeviceUIDs = ["headphones"]
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        manager.revertToDefault(app: "com.spotify.client")

        XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertNil(manager.failure(for: "com.spotify.client"))
    }

    // MARK: Interruptions and wake

    func testInterruptedRouteThatRanLongIsRestartedAtOnce() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        let first = factory.started[0]

        scheduler.advance(by: RoutingManager.stableRunTime + 1)
        first.interrupt()

        XCTAssertTrue(first.isStopped)
        XCTAssertEqual(factory.running.count, 1)
        XCTAssertFalse(factory.running[0] === first)
        XCTAssertEqual(manager.status(for: "com.spotify.client"), .routed(deviceUID: "headphones"))
    }

    func testRouteThatKeepsDyingBacksOff() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        factory.started[0].interrupt()

        XCTAssertTrue(factory.running.isEmpty)
        XCTAssertEqual(manager.failure(for: "com.spotify.client")?.message, "出力が止まりました")
        XCTAssertEqual(scheduler.pendingDelays, [RoutingManager.retryDelays[0]])

        scheduler.advance(by: RoutingManager.retryDelays[0])
        XCTAssertEqual(factory.running.count, 1)
        factory.running[0].interrupt()
        XCTAssertEqual(scheduler.pendingDelays, [RoutingManager.retryDelays[1]], "attempts are not reset by a start that dies at once")
    }

    /// A listed device that never plays (the HAL gives up after about 10 s) must be reported, not
    /// restarted forever with the app silent.
    func testDeviceThatNeverRunsBacksOffAndGivesUp() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        for delay in RoutingManager.retryDelays {
            factory.running[0].hasRunIO = false
            scheduler.advance(by: RoutingManager.stableRunTime + 1)
            factory.running[0].interrupt()
            XCTAssertTrue(factory.running.isEmpty)
            XCTAssertEqual(manager.failure(for: "com.spotify.client")?.message, RoutingManager.outputNeverRanMessage)
            XCTAssertEqual(scheduler.pendingDelays, [delay])
            scheduler.advance(by: delay)
        }
        factory.running[0].hasRunIO = false
        scheduler.advance(by: RoutingManager.stableRunTime + 1)
        factory.running[0].interrupt()

        XCTAssertEqual(manager.failure(for: "com.spotify.client")?.willRetry, false)
        XCTAssertEqual(manager.overallState, .needsAttention)
    }

    func testInterruptionFromAnOldRouterIsIgnored() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        let old = factory.started[0]
        manager.setOutput(app: "com.spotify.client", deviceUID: "hdmi")

        old.interrupt()

        XCTAssertEqual(factory.running.map(\.deviceUID), ["hdmi"])
        XCTAssertNil(manager.failure(for: "com.spotify.client"))
    }

    func testWakeRebuildsRoutesAfterADelay() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        let before = factory.started[0]

        manager.systemDidWake()
        manager.systemDidWake()
        XCTAssertFalse(before.isStopped, "waits for devices to settle")

        scheduler.advance(by: RoutingManager.wakeRebuildDelay)

        XCTAssertTrue(before.isStopped)
        XCTAssertEqual(factory.started.count, 2, "rebuilt once, not once per notification")
        XCTAssertEqual(factory.running.map(\.deviceUID), ["headphones"])
    }

    func testWakeReplacesRoutesWithoutAGap() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        manager.setSoftwareVolume(50)
        let before = factory.events.count

        manager.systemDidWake()
        scheduler.advance(by: RoutingManager.wakeRebuildDelay)

        XCTAssertEqual(Array(factory.events.dropFirst(before)), [
            "start com.spotify.client headphones", "stop com.spotify.client headphones",
            "start mac-volume speakers", "stop mac-volume speakers",
        ])
    }

    /// Same UID, new Core Audio object: the device was reconnected between two reads.
    func testReconnectedDeviceGetsANewRoute() {
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        manager.setOutput(app: "us.zoom.xos", deviceUID: "hdmi")
        let zoom = factory.running.first { $0.bundleID == "us.zoom.xos" }

        system.devices = [.mock(1, "speakers"), .mock(12, "headphones"), .mock(3, "hdmi")]
        manager.deviceMonitor.refresh()

        XCTAssertTrue(factory.started[0].isStopped)
        XCTAssertEqual(factory.running.map(\.deviceUID).sorted(), ["hdmi", "headphones"])
        XCTAssertEqual(factory.started.count, 3)
        XCTAssertEqual(zoom?.isStopped, false, "the other device's route is left alone")
    }

    func testReconnectingADeviceThatGaveUpTriesAgain() {
        let manager = makeManager()
        factory.failingDeviceUIDs = ["headphones"]
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        for delay in RoutingManager.retryDelays { scheduler.advance(by: delay) }
        XCTAssertEqual(manager.failure(for: "com.spotify.client")?.willRetry, false)

        factory.failingDeviceUIDs = []
        system.devices = [.mock(1, "speakers"), .mock(12, "headphones"), .mock(3, "hdmi")]
        manager.deviceMonitor.refresh()

        XCTAssertNil(manager.failure(for: "com.spotify.client"))
        XCTAssertEqual(factory.running.map(\.deviceUID), ["headphones"])
    }

    // MARK: Overall state

    func testOverallState() {
        let manager = makeManager()
        XCTAssertEqual(manager.overallState, .idle)

        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        XCTAssertEqual(manager.overallState, .routing)

        factory.failingDeviceUIDs = ["hdmi"]
        manager.setOutput(app: "us.zoom.xos", deviceUID: "hdmi")
        XCTAssertEqual(manager.overallState, .needsAttention)
    }

    func testMissingPermissionWithSavedRoutesNeedsAttentionAndIsReported() {
        permission = MockPermission(.authorized)
        store.stored = AppRoutingSettings(routes: ["com.spotify.client": "headphones"])
        let manager = makeManager()
        var reported: [AudioCapturePermissionStatus] = []
        manager.onPermissionStatusChange = { reported.append($0) }

        permission.status = .denied
        manager.refreshPermission()

        XCTAssertEqual(reported, [.denied])
        XCTAssertEqual(manager.overallState, .needsAttention)
        XCTAssertEqual(MenuBarIcon.symbol(for: manager.overallState), "exclamationmark.triangle")
    }

    // MARK: Device names

    func testDisconnectedDeviceIsShownBySavedName() {
        system.devices = [.mock(1, "speakers", "MacBook Speakers"), .mock(2, "headphones", "AirPods Pro")]
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        XCTAssertEqual(store.stored.deviceNames, ["headphones": "AirPods Pro"])

        system.devices.removeAll { $0.uid == "headphones" }
        system.notifyDevices()

        XCTAssertEqual(manager.deviceName(uid: "headphones"), "AirPods Pro")
        XCTAssertEqual(manager.deviceName(uid: "unknown"), "unknown")
    }

    func testNamesAreFilledInForOldSettingsAndDroppedWithTheRoute() {
        system.devices = [.mock(1, "speakers"), .mock(2, "headphones", "AirPods Pro")]
        store.stored = AppRoutingSettings(routes: ["com.spotify.client": "headphones"])
        let manager = makeManager()
        XCTAssertEqual(store.stored.deviceNames, ["headphones": "AirPods Pro"])

        manager.revertToDefault(app: "com.spotify.client")
        XCTAssertEqual(store.stored.deviceNames, [:])
    }

    func testSavedRouteListIsSortedByAppNameAndIncludesAppsNotRunning() {
        let settings = AppRoutingSettings(routes: ["z.app": "hdmi", "a.app": "gone"], deviceNames: ["gone": "Old DAC"])
        let entries = SavedRouteList.entries(
            settings: settings,
            appName: { ["z.app": "Alpha", "a.app": "Beta"][$0] ?? $0 },
            deviceName: { settings.deviceNames[$0] ?? $0 }
        )
        XCTAssertEqual(entries, [
            .init(bundleID: "z.app", appName: "Alpha", deviceName: "hdmi"),
            .init(bundleID: "a.app", appName: "Beta", deviceName: "Old DAC"),
        ])
    }
}
