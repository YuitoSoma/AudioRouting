import CoreAudio
import XCTest
@testable import AudioRouting

/// The Mac-wide software volume: the route's life in RoutingManager, the remote requests and the gain.
@MainActor
final class SoftwareVolumeTests: XCTestCase {
    private var system: MockAudioSystem!
    private var factory: MockRouteFactory!
    private var permission: MockPermission!
    private var store: MemorySettingsStore!
    private var scheduler: ManualScheduler!

    override func setUp() async throws {
        system = MockAudioSystem()
        system.devices = [.mock(1, "speakers"), .mock(2, "headphones"), .mock(3, "hdmi")]
        system.defaultUID = "hdmi"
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

    func testNoRouteAtFullVolume() {
        let manager = makeManager()

        XCTAssertTrue(factory.runningVolume.isEmpty)
        XCTAssertEqual(manager.softwareVolumeState, .off)
        XCTAssertEqual(manager.overallState, .idle)
    }

    func testLoweringVolumeStartsRouteToDefaultOutputAndSaves() throws {
        let manager = makeManager()

        manager.setSoftwareVolume(50)

        let route = try XCTUnwrap(factory.runningVolume.first)
        XCTAssertEqual(route.deviceUID, "hdmi")
        XCTAssertEqual(route.gain, 0.25, accuracy: 0.0001)
        XCTAssertEqual(route.processObjectIDs, [], "nothing routed elsewhere to leave out")
        XCTAssertEqual(store.stored.softwareVolume, 50)
        XCTAssertEqual(manager.softwareVolumeState, .on(deviceUID: "hdmi"))
        XCTAssertEqual(manager.overallState, .routing)
    }

    func testDefaultOutputThatNeverRunsFailsAndAnotherDefaultStartsAtOnce() throws {
        let manager = makeManager()
        manager.setSoftwareVolume(50)
        let route = try XCTUnwrap(factory.runningVolume.first)
        route.hasRunIO = false
        scheduler.advance(by: RoutingManager.stableRunTime + 1)

        route.interrupt()

        XCTAssertTrue(factory.runningVolume.isEmpty)
        XCTAssertEqual(manager.softwareVolumeState, .failed(message: RoutingManager.outputNeverRanMessage))

        system.defaultUID = "speakers"
        manager.deviceMonitor.refresh()

        XCTAssertEqual(factory.runningVolume.map(\.deviceUID), ["speakers"])
        XCTAssertEqual(manager.softwareVolumeState, .on(deviceUID: "speakers"))
        XCTAssertTrue(scheduler.pendingDelays.isEmpty)
    }

    func testChangingVolumeKeepsRouteAndChangesGain() throws {
        let manager = makeManager()
        manager.setSoftwareVolume(50)

        manager.setSoftwareVolume(20)
        manager.setSoftwareVolume(muted: true)

        XCTAssertEqual(factory.started.count, 1, "no new tap for a volume change")
        XCTAssertEqual(try XCTUnwrap(factory.runningVolume.first).gain, 0)
        manager.setSoftwareVolume(muted: false)
        XCTAssertEqual(try XCTUnwrap(factory.runningVolume.first).gain, 0.04, accuracy: 0.0001)
    }

    func testBackToFullVolumeStopsRoute() {
        let manager = makeManager()
        manager.setSoftwareVolume(50)

        manager.setSoftwareVolume(100)

        XCTAssertTrue(factory.runningVolume.isEmpty)
        XCTAssertEqual(manager.softwareVolumeState, .off)
    }

    func testMutedAtFullVolumeStillNeedsRoute() {
        let manager = makeManager()

        manager.setSoftwareVolume(muted: true)

        XCTAssertEqual(factory.runningVolume.first?.gain, 0)
    }

    func testRestoresSavedVolumeOnLaunch() {
        store.stored = AppRoutingSettings(softwareVolume: 30)

        _ = makeManager()

        XCTAssertEqual(factory.runningVolume.map(\.deviceUID), ["hdmi"])
    }

    func testLeavesOutAppsRoutedToOtherDevices() throws {
        let manager = makeManager()
        manager.setSoftwareVolume(50)

        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")

        let route = try XCTUnwrap(factory.runningVolume.first)
        XCTAssertEqual(route.processObjectIDs, [10])
        XCTAssertEqual(route.updateCount, 1, "updated in place")

        manager.revertToDefault(app: "com.spotify.client")
        XCTAssertEqual(route.processObjectIDs, [])
        XCTAssertEqual(factory.runningVolume.count, 1)
    }

    func testRoutedAppsGetTheSameVolume() throws {
        let manager = makeManager()
        manager.setSoftwareVolume(50)

        manager.setOutput(app: "com.spotify.client", deviceUID: "speakers")
        let appRoute = try XCTUnwrap(factory.running.first)
        XCTAssertEqual(appRoute.gain, 0.25, accuracy: 0.0001, "starts at the current volume")

        manager.setSoftwareVolume(20)
        XCTAssertEqual(appRoute.gain, 0.04, accuracy: 0.0001)
        manager.setSoftwareVolume(muted: true)
        XCTAssertEqual(appRoute.gain, 0)
        manager.setSoftwareVolume(100)
        manager.setSoftwareVolume(muted: false)
        XCTAssertEqual(appRoute.gain, 1)
        XCTAssertTrue(factory.runningVolume.isEmpty)
        XCTAssertEqual(factory.running.count, 1, "the app route is kept, not rebuilt")
    }

    func testRouteStartedAtFullVolumeIsUnchanged() throws {
        let manager = makeManager()

        manager.setOutput(app: "com.spotify.client", deviceUID: "speakers")

        XCTAssertEqual(try XCTUnwrap(factory.running.first).gain, 1)
    }

    func testDefaultOutputChangeMovesRouteStartingNewFirst() {
        let manager = makeManager()
        manager.setSoftwareVolume(50)

        system.defaultUID = "speakers"
        system.notifyDevices()

        XCTAssertEqual(factory.runningVolume.map(\.deviceUID), ["speakers"])
        XCTAssertEqual(Array(factory.events.suffix(2)), [
            "start \(SoftwareVolume.routeName) speakers",
            "stop \(SoftwareVolume.routeName) hdmi",
        ])
        XCTAssertEqual(manager.softwareVolumeState, .on(deviceUID: "speakers"))
    }

    func testNeedsPermission() {
        permission.status = .denied
        let manager = makeManager()

        manager.setSoftwareVolume(50)

        XCTAssertTrue(factory.runningVolume.isEmpty)
        XCTAssertEqual(manager.softwareVolumeState, .needsPermission)
        XCTAssertEqual(manager.overallState, .needsAttention)
    }

    func testFailureRetriesAfterDelay() {
        factory.failVolumeRoute = true
        let manager = makeManager()
        manager.setSoftwareVolume(50)
        guard case .failed = manager.softwareVolumeState else {
            return XCTFail("expected failed, got \(manager.softwareVolumeState)")
        }
        XCTAssertEqual(manager.overallState, .needsAttention)

        manager.reconcile()
        XCTAssertEqual(factory.startAttempts, 1, "waits for the retry")

        factory.failVolumeRoute = false
        scheduler.advance(by: RoutingManager.retryDelays[0])
        XCTAssertEqual(factory.runningVolume.count, 1)
        XCTAssertEqual(manager.softwareVolumeState, .on(deviceUID: "hdmi"))
    }

    func testStopAllStopsVolumeRoute() {
        let manager = makeManager()
        manager.setSoftwareVolume(50)

        manager.stopAll()

        XCTAssertTrue(factory.runningVolume.isEmpty)
    }

    // MARK: Remote

    func testRemoteRequestSetsVolumeAndStatusReportsIt() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoftwareVolumeTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = makeManager()
        let remote = RemoteControl(router: manager, folder: folder, pid: 1)
        remote.tick()
        var status = try JSONDecoder().decode(RemoteStatus.self, from: Data(contentsOf: remote.statusURL))
        XCTAssertEqual(status.softwareVolume, RemoteStatus.Volume(volume: 100, muted: false, state: "off", message: nil))

        try #"{"volume":35,"muted":false}"#.write(
            to: remote.requestsURL.appendingPathComponent("1.json"), atomically: true, encoding: .utf8
        )
        remote.tick()

        XCTAssertEqual(manager.softwareVolume, 35)
        status = try JSONDecoder().decode(RemoteStatus.self, from: Data(contentsOf: remote.statusURL))
        XCTAssertEqual(status.softwareVolume?.volume, 35)
        XCTAssertEqual(status.softwareVolume?.state, "on")
    }

    func testParseVolumeRequests() {
        XCTAssertEqual(RemoteControl.parseRequest(Data(#"{"volume":150}"#.utf8)), RemoteRequest(volume: 100))
        XCTAssertEqual(RemoteControl.parseRequest(Data(#"{"muted":true}"#.utf8)), RemoteRequest(muted: true))
        XCTAssertNil(RemoteControl.parseRequest(Data(#"{"deviceUID":"hdmi"}"#.utf8)), "names no app and no volume")
        XCTAssertNil(RemoteControl.parseRequest(Data("{}".utf8)))
        XCTAssertEqual(
            RemoteControl.parseRequest(Data(#"{"bundleID":"a.app","deviceUID":"hdmi"}"#.utf8)),
            RemoteRequest(bundleID: "a.app", deviceUID: "hdmi")
        )
    }

    func testOldSettingsLoadAtFullVolume() throws {
        let old = Data(#"{"routes":{"a.app":"hdmi"}}"#.utf8)
        let settings = try JSONDecoder().decode(AppRoutingSettings.self, from: old)
        XCTAssertEqual(settings.softwareVolume, 100)
        XCTAssertFalse(settings.softwareMuted)
    }

    // MARK: Gain

    func testGainCurve() {
        XCTAssertEqual(SoftwareVolume.gain(volume: 100, muted: false), 1)
        XCTAssertEqual(SoftwareVolume.gain(volume: 50, muted: false), 0.25)
        XCTAssertEqual(SoftwareVolume.gain(volume: 0, muted: false), 0)
        XCTAssertEqual(SoftwareVolume.gain(volume: 80, muted: true), 0)
        XCTAssertFalse(SoftwareVolume.isNeeded(volume: 100, muted: false))
        XCTAssertTrue(SoftwareVolume.isNeeded(volume: 99, muted: false))
    }

    func testGainRampMovesToTargetOnce() {
        let ramp = GainRamp(1)
        ramp.set(0.5)
        XCTAssertEqual(ramp.next().from, 1)
        XCTAssertEqual(ramp.next().from, 0.5)
        ramp.set(7)
        XCTAssertEqual(ramp.target, 1, "clamped")
    }

    /// An app leaving its own route must be covered by the volume route before its own one goes.
    func testAppLeavingItsRouteNeverPlaysAtFullVolume() {
        store.stored = AppRoutingSettings(routes: ["com.spotify.client": "headphones"], softwareVolume: 50)
        let manager = makeManager()
        let own = factory.running[0]
        var coveredBefore: Bool?
        factory.onEvent = { [factory] event in
            if event.hasPrefix("stop com.spotify") { coveredBefore = factory!.runningVolume.contains { $0.processObjectIDs.isEmpty } }
        }
        manager.revertToDefault(app: "com.spotify.client")
        XCTAssertTrue(own.isStopped)
        XCTAssertEqual(coveredBefore, true)
    }

    /// The only app that plays moves to its own route and back: no cut in the middle of a wave.
    func testVolumeRouteDipsWhileTheOnlyPlayingAppJoinsOrLeaves() throws {
        store.stored = AppRoutingSettings(softwareVolume: 50)
        system.processes = [.mock(10, pid: 100, "com.spotify.client"), .mock(20, pid: 200, "us.zoom.xos", playing: false)]
        let manager = makeManager()
        let route = try XCTUnwrap(factory.runningVolume.first)
        for step in ["headphones", nil] as [String?] {
            if let step { manager.setOutput(app: "com.spotify.client", deviceUID: step) } else { manager.revertToDefault(app: "com.spotify.client") }
            XCTAssertEqual(route.gain, 0)
            manager.setSoftwareVolume(60)
            XCTAssertEqual(route.gain, 0, "still on the way")
            scheduler.advance(by: RoutingManager.volumeDipTime)
            XCTAssertEqual(route.gain, SoftwareVolume.gain(volume: 60, muted: false), accuracy: 0.0001)
        }
        XCTAssertFalse(route.isStopped)
    }

    func testVolumeRouteDoesNotDipWhileOthersPlay() throws {
        store.stored = AppRoutingSettings(softwareVolume: 50)
        let manager = makeManager()
        manager.setOutput(app: "com.spotify.client", deviceUID: "headphones")
        XCTAssertFalse(factory.events.contains { $0.hasPrefix("mute") }, "Zoom plays through it")
    }

    func testNewRouteSettlesThenFadesInFromTheFirstSound() {
        let ramp = GainRamp(0.5, start: StartFade(settleFrames: 1000, waitFrames: 5000, fadeFrames: 1000))
        for _ in 0..<2 { XCTAssertEqual(ramp.next(frames: 500, hasSound: true).to, 0, "settling") }
        XCTAssertEqual(ramp.next(frames: 500, hasSound: false).to, 0, "nothing to fade yet")
        XCTAssertTrue(ramp.isSilent)
        let first = ramp.next(frames: 500, hasSound: true)
        XCTAssertEqual(first.from, 0)
        XCTAssertEqual(first.to, 0.25)
        let second = ramp.next(frames: 500, hasSound: false)
        XCTAssertEqual(second.from, 0.25)
        XCTAssertEqual(second.to, 0.5, "a quiet moment does not stop the fade")
        XCTAssertEqual(ramp.next(frames: 500, hasSound: false).from, 0.5)
    }

    func testSoundThatStartsMuchLaterIsNotFaded() {
        let ramp = GainRamp(1, start: StartFade(settleFrames: 0, waitFrames: 1000, fadeFrames: 1000))
        for _ in 0..<2 { _ = ramp.next(frames: 500, hasSound: false) }
        let next = ramp.next(frames: 500, hasSound: true)
        XCTAssertEqual(next.from, 1)
        XCTAssertEqual(next.to, 1)
    }

    func testRampIsSilentOnlyAfterAWholeSilentCycle() {
        let ramp = GainRamp(1)
        _ = ramp.next()
        ramp.set(0)
        XCTAssertEqual(ramp.next().to, 0)
        XCTAssertFalse(ramp.isSilent, "this cycle still fades out")
        _ = ramp.next()
        XCTAssertTrue(ramp.isSilent)
    }

    func testApplyGainRampsAcrossFrames() {
        let frames = 4
        let samples = UnsafeMutablePointer<Float32>.allocate(capacity: frames * 2)
        defer { samples.deallocate() }
        samples.initialize(repeating: 1, count: frames * 2)
        let list = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(list.unsafeMutablePointer) }
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float32>.size), mData: samples)

        AudioBufferCopy.applyGain(to: list.unsafeMutablePointer, from: 1, to: 0)

        XCTAssertEqual((0..<frames).map { samples[$0 * 2] }, [0.75, 0.5, 0.25, 0])
        XCTAssertEqual((0..<frames).map { samples[$0 * 2 + 1] }, [0.75, 0.5, 0.25, 0])
    }
}
