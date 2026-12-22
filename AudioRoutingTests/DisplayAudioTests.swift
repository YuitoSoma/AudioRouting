import CoreAudio
import XCTest
@testable import AudioRouting

@MainActor
private final class MockDisplayHardware: DisplayAudioHardware {
    var samples: [String: DisplayEngineSample] = [:]
    private(set) var restarts: [String] = []
    var finishesRestarts = true
    /// Called for each restart, e.g. to make the engine run again.
    var onRestart: (@MainActor (String) -> Void)?

    private(set) var sampleCount = 0
    func sample(deviceUID: String) -> DisplayEngineSample? {
        sampleCount += 1
        return samples[deviceUID]
    }
    func restartLink(of device: AudioOutputDevice, completion: @escaping @MainActor (Bool) -> Void) {
        restarts.append(device.uid)
        onRestart?(device.uid)
        if finishesRestarts { completion(true) }
    }

    private(set) var waits = 0
    private(set) var deviceChanges = 0
    func devicesChanged() { deviceChanges += 1 }
    func waitForRestarts(timeout: TimeInterval) { waits += 1 }

    func set(_ uid: String, running: Bool, count: Int) {
        samples[uid] = DisplayEngineSample(isRunning: running, transferCount: count)
    }
    func move(_ uid: String) { set(uid, running: true, count: (samples[uid]?.transferCount ?? 0) + 4) }
}

/// Noticing a stuck display and restarting its audio.
@MainActor
final class DisplayAudioKeeperTests: XCTestCase {
    private var hardware: MockDisplayHardware!
    private var scheduler: ManualScheduler!
    private var displays: [AudioOutputDevice] = []
    private var recovered: [String] = []
    private var keeper: DisplayAudioKeeper!

    override func setUp() async throws {
        hardware = MockDisplayHardware()
        scheduler = ManualScheduler()
        displays = [.mock(1, "monitor", isDisplay: true)]
        recovered = []
        keeper = DisplayAudioKeeper(displays: { [unowned self] in self.displays }, hardware: hardware, scheduler: scheduler,
                                    onRecovered: { [unowned self] in self.recovered.append($0) })
        keeper.start()
    }

    override func tearDown() async throws { keeper.stop() }

    private func run(_ seconds: Int, moving: Bool = false) {
        for _ in 0..<seconds {
            if moving { hardware.move("monitor") }
            scheduler.advance(by: 1)
        }
    }

    func testWorkingOrIdleDisplayIsLeftAlone() {
        hardware.set("monitor", running: true, count: 0)
        run(60, moving: true)
        hardware.set("monitor", running: false, count: 99)
        run(60)
        XCTAssertEqual(hardware.restarts, [])
        XCTAssertEqual(recovered, [])
    }

    func testStuckDisplayIsRestartedWithinSecondsAndReported() {
        hardware.set("monitor", running: true, count: 0)
        run(3, moving: true)
        // Another display was connected: the engine stops moving while an app keeps it open.
        hardware.onRestart = { [unowned self] in self.hardware.set($0, running: true, count: 1) }
        run(2)
        XCTAssertEqual(hardware.restarts, ["monitor"])
        run(5, moving: true)
        XCTAssertEqual(hardware.restarts, ["monitor"])
        XCTAssertEqual(recovered, ["monitor"])
    }

    func testRestartsThatDoNotHelpAreSpacedOut() {
        hardware.set("monitor", running: true, count: 7)
        run(40)
        XCTAssertEqual(hardware.restarts.count, 4, "after 2, 5 and 15 s")
        run(600)
        XCTAssertLessThanOrEqual(hardware.restarts.count, 15, "then about once a minute")
        XCTAssertEqual(recovered, [])
    }

    func testAChangeOfDevicesGivesAFreshStart() {
        hardware.set("monitor", running: true, count: 7)
        run(40)
        let before = hardware.restarts.count
        keeper.devicesChanged()
        run(2)
        XCTAssertEqual(hardware.restarts.count, before + 1)
    }

    func testOneRestartAtATime() {
        hardware.finishesRestarts = false
        hardware.set("monitor", running: true, count: 7)
        run(60)
        XCTAssertEqual(hardware.restarts.count, 1)
    }

    func testDisplayNotInUseOrWithoutDriverIsIgnored() {
        displays = []
        hardware.set("monitor", running: true, count: 7)
        run(10)
        displays = [.mock(2, "usb-display", isDisplay: true)]
        run(10)
        XCTAssertEqual(hardware.restarts, [])
    }

    // MARK: Preparing displays nobody uses

    private func makeCompeting() {
        keeper.stop()
        let all = [AudioOutputDevice.mock(1, "monitor", isDisplay: true), .mock(2, "elgato", isDisplay: true)]
        keeper = DisplayAudioKeeper(displays: { [unowned self] in self.displays }, competing: { all }, hardware: hardware,
                                    scheduler: scheduler, onRecovered: { [unowned self] in self.recovered.append($0) })
        hardware.set("monitor", running: true, count: 0)
        hardware.set("elgato", running: false, count: 0)
        keeper.start()
    }

    func testIdleDisplayIsPreparedOnceWhileTheOtherPlays() {
        makeCompeting()
        run(30, moving: true)
        XCTAssertEqual(Set(hardware.restarts), ["elgato"], "the playing one is never touched")
        XCTAssertLessThanOrEqual(hardware.restarts.count, 2)
        let before = hardware.restarts.count
        run(30, moving: true)
        XCTAssertEqual(hardware.restarts.count, before)
    }

    func testDisplayThatLostTheLinkIsPreparedOnceItIsIdle() {
        makeCompeting()
        run(5, moving: true)
        let before = hardware.restarts.count
        displays = [.mock(2, "elgato", isDisplay: true)]
        for _ in 0..<3 { hardware.move("elgato"); scheduler.advance(by: 1) }
        XCTAssertEqual(hardware.restarts.count, before, "not while an app still has it open")
        hardware.set("monitor", running: false, count: hardware.samples["monitor"]!.transferCount)
        for _ in 0..<10 { hardware.move("elgato"); scheduler.advance(by: 1) }
        XCTAssertEqual(Array(hardware.restarts.dropFirst(before)), ["monitor"])
    }

    /// Both moved since the last check, but only one is still open: it took the link, and the other
    /// one is prepared once, not twice.
    func testDisplayThatStoppedDuringASwitchIsPreparedOnce() {
        makeCompeting()
        run(3, moving: true)
        let before = hardware.restarts.count
        hardware.set("monitor", running: false, count: 1000)
        hardware.set("elgato", running: true, count: 1000)
        run(1)
        hardware.set("elgato", running: true, count: 1004)
        run(1)
        XCTAssertEqual(hardware.restarts.dropFirst(before).filter { $0 == "monitor" }.count, 1)
    }

    func testDeviceChangePreparesIdleDisplaysBeforeGoingOn() {
        makeCompeting()
        keeper.devicesChanged()
        XCTAssertEqual(hardware.restarts, ["elgato"])
        XCTAssertEqual(hardware.waits, 1)
    }

    func testDisplayIsPreparedAgainRightBeforeASwitchButNeverWhilePlaying() {
        makeCompeting()
        run(5, moving: true)
        let before = hardware.restarts.count
        keeper.prepare(.mock(2, "elgato", isDisplay: true))
        XCTAssertEqual(Array(hardware.restarts.dropFirst(before)), ["elgato"])
        keeper.prepare(.mock(1, "monitor", isDisplay: true))
        keeper.prepare(.mock(3, "speakers"))
        XCTAssertEqual(hardware.restarts.count, before + 1)
    }

    /// There and straight back: the display may still be open from the last time. Unprepared, its
    /// start would silence both displays for 10 s.
    func testDisplayTakingOverIsPreparedEvenIfStillOpen() {
        keeper.stop()
        var events: [String] = []
        let all = [AudioOutputDevice.mock(1, "monitor", isDisplay: true), .mock(2, "elgato", isDisplay: true)]
        keeper = DisplayAudioKeeper(displays: { [unowned self] in self.displays }, competing: { all }, hardware: hardware, scheduler: scheduler,
                                    onRestart: { events.append("restart \($0)") }, onRestarted: { events.append("done \($0)") }, onRecovered: { _ in })
        hardware.set("monitor", running: true, count: 0)
        hardware.set("elgato", running: true, count: 0)
        keeper.prepare(all[1])
        XCTAssertEqual(hardware.restarts, [], "it may be the one that plays")
        keeper.prepare(all[1], takesOver: true)
        XCTAssertEqual(hardware.restarts, ["elgato"])
        XCTAssertEqual(events, ["restart elgato", "done elgato"], "routes wait meanwhile")
    }

    func testChecksRestWhileNothingPlaysAndResumeAtOnce() throws {
        keeper.stop()
        var started: (@MainActor () -> Void)?
        let monitor = AudioOutputDevice.mock(1, "monitor", isDisplay: true), elgato = AudioOutputDevice.mock(2, "elgato", isDisplay: true)
        displays = [monitor]
        keeper = DisplayAudioKeeper(displays: { [unowned self] in self.displays }, competing: { [monitor, elgato] }, hardware: hardware,
                                    scheduler: scheduler, observeRunning: { device, handler in
                                        if device.uid == "monitor" { started = handler }
                                        return AudioObservation {}
                                    }, onRecovered: { [unowned self] in self.recovered.append($0) })
        hardware.set("monitor", running: false, count: 3)
        hardware.set("elgato", running: false, count: 3)
        keeper.start()
        run(5)
        XCTAssertEqual(hardware.restarts.sorted(), ["elgato", "monitor"], "prepared before resting")
        let before = hardware.sampleCount
        run(60)
        XCTAssertLessThanOrEqual(hardware.sampleCount - before, 14)

        // Starts and is stuck at once: noticed as fast as ever.
        hardware.set("monitor", running: true, count: 3)
        try XCTUnwrap(started)()
        for _ in 0..<4 { scheduler.advance(by: 0.5) }
        XCTAssertEqual(hardware.restarts.count, 3)
        XCTAssertEqual(hardware.restarts.last, "monitor")
    }

    func testDisplayIsReadOncePerCheck() {
        makeCompeting()
        run(5, moving: true)
        let before = hardware.sampleCount
        for _ in 0..<10 { hardware.move("monitor"); scheduler.advance(by: 0.5) }
        XCTAssertEqual(hardware.sampleCount - before, 20)
    }

    func testCounterResetByPreparingIsNotTakenForPlaying() {
        makeCompeting()
        hardware.set("monitor", running: false, count: 50)
        hardware.set("elgato", running: false, count: 50)
        hardware.onRestart = { [unowned self] in self.hardware.set($0, running: false, count: Int.random(in: 0..<1_000_000)) }
        run(30)
        XCTAssertEqual(hardware.restarts.sorted(), ["elgato", "monitor"])
    }

    func testStopEndsChecking() {
        keeper.stop()
        hardware.set("monitor", running: true, count: 7)
        run(10)
        XCTAssertEqual(hardware.restarts, [])
        XCTAssertEqual(scheduler.pendingCount, 0)
    }

    func testPicksAnotherBitDepthAtTheSameRate() {
        func format(_ rate: Double, _ bits: UInt32, _ channels: UInt32 = 2) -> AudioStreamBasicDescription {
            AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: 4, mBytesPerPacket: 8,
                                        mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: channels, mBitsPerChannel: bits, mReserved: 0)
        }
        let all = [format(48000, 24), format(44100, 24), format(44100, 16), format(48000, 20), format(48000, 16), format(48000, 16, 8)]
        let picked = DCPDisplayAudioHardware.otherFormat(than: format(48000, 24), in: all)
        XCTAssertEqual(picked?.mBitsPerChannel, 16)
        XCTAssertEqual(picked?.mSampleRate, 48000)
        XCTAssertEqual(picked?.mChannelsPerFrame, 2)
        XCTAssertNil(DCPDisplayAudioHardware.otherFormat(than: format(48000, 24), in: [format(48000, 24), format(44100, 16)]))
    }
}

/// Which display plays when macOS lets only one.
@MainActor
final class OneDisplayTests: XCTestCase {
    private let chrome = "com.google.Chrome", music = "com.apple.Music"
    private let monitor = AudioOutputDevice.mock(1, "monitor", isDisplay: true)
    private let elgato = AudioOutputDevice.mock(2, "elgato", isDisplay: true)
    private let speakers = AudioOutputDevice.mock(3, "speakers")
    private var system: MockAudioSystem!
    private var factory: MockRouteFactory!
    private var store: MemorySettingsStore!
    private var scheduler: ManualScheduler!

    override func setUp() async throws {
        system = MockAudioSystem()
        system.devices = [monitor, elgato, speakers]
        system.defaultUID = "monitor"
        system.processes = [.mock(10, pid: 100, chrome), .mock(20, pid: 200, music)]
        factory = MockRouteFactory()
        store = MemorySettingsStore()
        scheduler = ManualScheduler()
    }

    private func makeManager(onlyOne: Bool = true) -> RoutingManager {
        let manager = RoutingManager(
            deviceMonitor: AudioDeviceMonitor(system: system),
            processMonitor: AudioProcessMonitor(system: system, ownPID: 999, appName: { $0.bundleID }),
            factory: factory, permission: MockPermission(.authorized), store: store, scheduler: scheduler,
            onlyOneDisplayPlays: onlyOne
        )
        manager.reconcile()
        return manager
    }

    private func change(devices: [AudioOutputDevice], defaultUID: String) {
        system.devices = devices
        system.defaultUID = defaultUID
        system.notifyDevices()
    }

    func testPolicy() {
        func winner(_ defaultUID: String?, _ targets: Set<String>, _ preferred: String? = nil) -> String? {
            DisplayAudioPolicy.winner(displays: ["a", "b"], defaultUID: defaultUID, routeTargets: targets, preferred: preferred)
        }
        XCTAssertNil(winner("speakers", []))
        XCTAssertNil(winner(nil, ["speakers"], "a"))
        XCTAssertEqual(winner("a", []), "a")
        XCTAssertEqual(winner("a", [], "b"), "a", "a preference nobody uses does not count")
        XCTAssertEqual(winner("a", ["b"]), "b")
        XCTAssertEqual(winner("a", ["b"], "a"), "a")
        XCTAssertEqual(winner("a", ["a", "b"], "b"), "b")
        XCTAssertEqual(winner("speakers", ["b"], "a"), "b")
    }

    /// The everyday case: everything plays on the monitor and the Elgato comes and goes.
    func testConnectingAnotherDisplayChangesNothing() {
        store.stored = AppRoutingSettings(routes: [chrome: "monitor"], softwareVolume: 50)
        system.devices = [monitor, speakers]
        let manager = makeManager()
        let started = factory.started.count
        for devices in [[monitor, elgato, speakers], [monitor, speakers], [monitor, elgato, speakers]] {
            change(devices: devices, defaultUID: "monitor")
        }
        XCTAssertEqual(factory.started.count, started)
        XCTAssertEqual(system.defaultChanges, [])
        XCTAssertEqual(manager.displaysInUse.map(\.uid), ["monitor"])
        XCTAssertEqual(manager.status(for: chrome), .routed(deviceUID: "monitor"))
    }

    func testSendingAnAppToTheOtherDisplayMovesTheDefaultAndBack() {
        let manager = makeManager()
        manager.setSoftwareVolume(50)
        manager.setOutput(app: chrome, deviceUID: "elgato")

        XCTAssertEqual(system.defaultChanges, ["elgato"])
        XCTAssertEqual(manager.displaysInUse.map(\.uid), ["elgato"])
        XCTAssertEqual(store.stored.displacedDefaultUID, "monitor")
        XCTAssertEqual(factory.runningVolume.map(\.deviceUID), ["elgato"])
        XCTAssertEqual(manager.status(for: chrome), .routed(deviceUID: "elgato"))

        manager.setOutput(app: chrome, deviceUID: nil)

        XCTAssertEqual(system.defaultChanges, ["elgato", "monitor"])
        XCTAssertNil(store.stored.displacedDefaultUID)
        XCTAssertEqual(factory.runningVolume.map(\.deviceUID), ["monitor"])
        XCTAssertEqual(manager.displaysInUse.map(\.uid), ["monitor"])
    }

    func testDisplayIsPreparedBeforeTheDefaultMovesToIt() {
        let manager = makeManager()
        var prepared: [String] = []
        manager.prepareDisplay = { [unowned self] in
            XCTAssertNotEqual(self.system.defaultUID, $0.uid)
            XCTAssertTrue($1, "another display has played until now")
            prepared.append($0.uid)
        }
        manager.setOutput(app: chrome, deviceUID: "elgato")
        manager.restoreDefaultOutput()
        XCTAssertEqual(prepared, ["elgato", "monitor"])
    }

    func testSavedRouteFollowsTheDisplayAsItComesAndGoes() {
        store.stored = AppRoutingSettings(routes: [chrome: "elgato"])
        system.devices = [monitor, speakers]
        let manager = makeManager()
        XCTAssertEqual(manager.status(for: chrome), .deviceMissing(deviceUID: "elgato"))
        for _ in 0..<2 {
            scheduler.advance(by: 60)
            change(devices: [monitor, elgato, speakers], defaultUID: "monitor")
            XCTAssertEqual(system.defaultUID, "elgato")
            // macOS falls back to some other output when the default one goes away.
            scheduler.advance(by: 60)
            change(devices: [monitor, speakers], defaultUID: "speakers")
            XCTAssertEqual(system.defaultUID, "monitor")
            XCTAssertNil(store.stored.displacedDefaultUID)
        }
    }

    func testTheLatestChoiceWinsAndTheOtherAppSaysWhy() {
        let manager = makeManager()
        manager.setOutput(app: chrome, deviceUID: "elgato")
        manager.setOutput(app: music, deviceUID: "monitor")

        XCTAssertEqual(manager.displaysInUse.map(\.uid), ["monitor"])
        XCTAssertEqual(system.defaultUID, "monitor")
        XCTAssertEqual(manager.status(for: chrome), .displayBusy(deviceUID: "elgato", playingUID: "monitor"))
        XCTAssertTrue(factory.running.isEmpty)

        manager.setOutput(app: chrome, deviceUID: "elgato")
        XCTAssertEqual(system.defaultUID, "elgato")
        XCTAssertEqual(manager.status(for: music), .displayBusy(deviceUID: "monitor", playingUID: "elgato"))
        XCTAssertEqual(manager.status(for: chrome), .routed(deviceUID: "elgato"))
    }

    func testChoosingADefaultOutputInMacOSIsRespected() {
        let manager = makeManager()
        manager.setOutput(app: chrome, deviceUID: "elgato")
        scheduler.advance(by: 60)

        change(devices: system.devices, defaultUID: "monitor")
        XCTAssertEqual(system.defaultUID, "monitor", "not taken back")
        XCTAssertEqual(manager.displaysInUse.map(\.uid), ["monitor"])

        manager.setOutput(app: chrome, deviceUID: "elgato")
        scheduler.advance(by: 60)
        change(devices: system.devices, defaultUID: "speakers")
        XCTAssertEqual(system.defaultUID, "speakers")
        XCTAssertNil(store.stored.displacedDefaultUID)
        XCTAssertEqual(factory.running.map(\.deviceUID), ["elgato"])
    }

    /// Core Audio may still report the old default for a moment after this app changed it.
    func testLateNotificationIsNotTakenForAChoice() {
        let manager = makeManager()
        manager.setOutput(app: chrome, deviceUID: "elgato")
        change(devices: system.devices, defaultUID: "monitor")
        XCTAssertEqual(system.defaultUID, "elgato")
        XCTAssertEqual(store.stored.preferredDisplayUID, "elgato")
        XCTAssertEqual(store.stored.displacedDefaultUID, "monitor")
        XCTAssertEqual(manager.displaysInUse.map(\.uid), ["elgato"])
    }

    func testQuitRestoresTheDefaultAndARelaunchAfterACrashDoesToo() {
        var manager = makeManager()
        manager.setOutput(app: chrome, deviceUID: "elgato")
        manager.restoreDefaultOutput()
        XCTAssertEqual(system.defaultUID, "monitor")
        XCTAssertNil(store.stored.displacedDefaultUID)

        store.stored = AppRoutingSettings()
        store.stored.displacedDefaultUID = "monitor"
        system.defaultUID = "elgato"
        manager = makeManager()
        XCTAssertEqual(system.defaultUID, "monitor")
        XCTAssertNil(store.stored.displacedDefaultUID)
        XCTAssertEqual(manager.displaysInUse.map(\.uid), ["monitor"])
    }

    func testNothingIsHeldBackWhereDisplaysCanPlayTogether() {
        let manager = makeManager(onlyOne: false)
        manager.setOutput(app: chrome, deviceUID: "elgato")
        XCTAssertEqual(system.defaultChanges, [])
        XCTAssertEqual(factory.running.map(\.deviceUID), ["elgato"])
        XCTAssertEqual(Set(manager.displaysInUse.map(\.uid)), ["elgato", "monitor"])
    }

    func testRecoveredDisplayRestartsWhatHadFailedOnIt() {
        store.stored = AppRoutingSettings(routes: [chrome: "monitor"], softwareVolume: 50, appVolumes: [chrome: AppVolume(volume: 80)])
        factory.failingDeviceUIDs = ["monitor"]
        factory.failVolumeRoute = true
        let manager = makeManager()
        XCTAssertNotNil(manager.failure(for: chrome))

        factory.failingDeviceUIDs = []
        factory.failVolumeRoute = false
        manager.displayRecovered(uid: "monitor")

        XCTAssertNil(manager.failure(for: chrome))
        XCTAssertEqual(factory.running.map(\.deviceUID), ["monitor"])
        XCTAssertEqual(manager.softwareVolumeState, .on(deviceUID: "monitor"))
    }

    /// Connecting a display can stop the audio several times in a row; the volume must not lapse.
    func testRoutesStoppedByALinkRestartComeBackAtOnceEveryTime() throws {
        store.stored = AppRoutingSettings(softwareVolume: 50, appVolumes: [chrome: AppVolume(volume: 80)])
        let manager = makeManager()
        for _ in 0..<6 {
            manager.displayRestarting(uid: "monitor")
            scheduler.advance(by: 1)
            try XCTUnwrap(factory.runningVolume.first).interrupt()
            try XCTUnwrap(factory.running.first).interrupt()
            manager.displayRecovered(uid: "monitor")
            XCTAssertTrue(factory.runningVolume.isEmpty && factory.running.isEmpty, "not while the link is being restarted")
            manager.displayRestarted(uid: "monitor")
            XCTAssertTrue(factory.runningVolume.isEmpty && factory.running.isEmpty, "nor until it has settled")
            scheduler.advance(by: RoutingManager.linkSettleTime)
            XCTAssertEqual(factory.runningVolume.count, 1)
            XCTAssertEqual(factory.running.count, 1)
            XCTAssertNil(manager.failure(for: chrome))
            XCTAssertEqual(manager.softwareVolumeState, .on(deviceUID: "monitor"))
        }
        // Much later, or on another output, a route that stops early is a failure as before.
        scheduler.advance(by: RoutingManager.stableRunTime)
        factory.running.first?.interrupt()
        XCTAssertNil(manager.failure(for: chrome), "it ran for a while")
        factory.running.first?.interrupt()
        XCTAssertNotNil(manager.failure(for: chrome))
    }

    /// Moving the sound to another display: out with a fade, in once the display has settled.
    func testSwitchingDisplaysFadesOutAndLetsTheNewOneSettle() throws {
        store.stored = AppRoutingSettings(softwareVolume: 50)
        let manager = makeManager()
        let old = try XCTUnwrap(factory.runningVolume.first)
        XCTAssertEqual(old.settleTime, 0, "the display was playing already")
        var mutedBeforePreparing: Bool?
        manager.prepareDisplay = { _, _ in mutedBeforePreparing = old.gain == 0 }
        manager.setOutput(app: chrome, deviceUID: "elgato")
        XCTAssertEqual(mutedBeforePreparing, true)
        XCTAssertTrue(old.isStopped)
        let new = try XCTUnwrap(factory.runningVolume.first)
        XCTAssertEqual(new.deviceUID, "elgato")
        XCTAssertEqual(new.gain, 0.25, accuracy: 0.0001)
        XCTAssertEqual(new.settleTime, RoutingManager.displaySettleTime)

        // Later routes to the display that plays join without a gap.
        scheduler.advance(by: RoutingManager.displaySwitchTime)
        manager.setAppVolume(app: chrome, 80)
        XCTAssertEqual(try XCTUnwrap(factory.running.first).settleTime, 0)
    }

    func testChoosingADisplayInMacOSLetsItSettleToo() throws {
        store.stored = AppRoutingSettings(softwareVolume: 50)
        let manager = makeManager()
        scheduler.advance(by: 10)
        system.defaultUID = "elgato"
        system.notifyDevices()
        _ = manager
        let new = try XCTUnwrap(factory.runningVolume.first)
        XCTAssertEqual(new.deviceUID, "elgato")
        XCTAssertEqual(new.settleTime, RoutingManager.displaySettleTime)
        XCTAssertTrue(factory.events.contains("mute \(SoftwareVolume.routeName) monitor"))
    }

    /// At volume 100 nothing else could fade the sound out and keep it silent while a display settles.
    func testVolumeRouteStandsByAtFullVolumeWithTwoDisplays() throws {
        store.stored = AppRoutingSettings()
        let manager = makeManager()
        let old = try XCTUnwrap(factory.runningVolume.first)
        XCTAssertEqual(old.gain, 1)
        XCTAssertEqual(manager.softwareVolumeState, .off, "the volume itself is not in use")
        var mutedBeforePreparing: Bool?
        manager.prepareDisplay = { _, _ in mutedBeforePreparing = old.gain == 0 }
        manager.setOutput(app: chrome, deviceUID: "elgato")
        XCTAssertEqual(mutedBeforePreparing, true)
        XCTAssertTrue(old.isStopped)
        let new = try XCTUnwrap(factory.runningVolume.first)
        XCTAssertEqual(new.deviceUID, "elgato")
        XCTAssertEqual(new.gain, 1)
        XCTAssertEqual(new.settleTime, RoutingManager.displaySettleTime)

        // The volume uses the same route.
        manager.setSoftwareVolume(50)
        XCTAssertEqual(manager.softwareVolumeState, .on(deviceUID: "elgato"))
        manager.setSoftwareVolume(100)
        XCTAssertEqual(manager.softwareVolumeState, .off)
        XCTAssertFalse(new.isStopped)
        XCTAssertEqual(factory.runningVolume.count, 1)
    }

    func testNoStandbyWithoutASecondDisplayOrOnAnotherOutput() {
        store.stored = AppRoutingSettings()
        let manager = makeManager()
        change(devices: [monitor, speakers], defaultUID: "monitor")
        XCTAssertTrue(factory.runningVolume.isEmpty)
        change(devices: [monitor, elgato, speakers], defaultUID: "speakers")
        XCTAssertTrue(factory.runningVolume.isEmpty)
        change(devices: [monitor, elgato, speakers], defaultUID: "elgato")
        XCTAssertEqual(factory.runningVolume.map(\.deviceUID), ["elgato"])
        XCTAssertEqual(manager.softwareVolumeState, .off)
    }

    func testStandbyThatCannotRunIsNotAnError() throws {
        store.stored = AppRoutingSettings()
        factory.failVolumeRoute = true
        let manager = makeManager()
        XCTAssertEqual(manager.softwareVolumeState, .off)
        let attempts = factory.startAttempts
        scheduler.advance(by: 60)
        manager.reconcile()
        XCTAssertEqual(factory.startAttempts, attempts, "not tried over and over")
        factory.failVolumeRoute = false
        manager.displayRecovered(uid: "monitor")
        try XCTUnwrap(factory.runningVolume.first).interrupt()
        manager.reconcile()
        XCTAssertTrue(factory.runningVolume.isEmpty)
        XCTAssertEqual(manager.softwareVolumeState, .off)
    }

    /// Two displays running at once, however briefly, makes the older one crackle.
    func testOldDisplayEndsBeforeTheNewOneStarts() throws {
        system.processes = [AudioProcess(objectID: 70, pid: 700, bundleID: "com.example.player", isRunningOutput: true)]
        store.stored = AppRoutingSettings(softwareVolume: 50)
        let manager = makeManager()
        let name = SoftwareVolume.routeName
        let before = factory.events.count
        var preparedAfter: [String] = []
        manager.prepareDisplay = { [factory] _, _ in preparedAfter = Array(factory!.events.dropFirst(before)) }
        manager.setOutput(app: "com.example.player", deviceUID: "elgato")
        XCTAssertEqual(preparedAfter, ["mute \(name) monitor", "hold", "stop \(name) monitor"])
        XCTAssertEqual(Array(factory.events.dropFirst(before)), preparedAfter + ["start \(name) elgato"])
        scheduler.advance(by: RoutingManager.soundHoldTime)
        XCTAssertEqual(factory.events.last, "release")
        XCTAssertEqual(factory.runningVolume.map(\.deviceUID), ["elgato"])
        XCTAssertLessThan(RoutingManager.soundHoldTime, RoutingManager.displaySettleTime)

        // Chosen in macOS: as soon as it is seen.
        scheduler.advance(by: 10)
        let next = factory.events.count
        system.defaultUID = "monitor"
        system.notifyDevices()
        XCTAssertEqual(Array(factory.events.dropFirst(next).prefix(4)),
                       ["mute \(name) elgato", "hold", "stop \(name) elgato", "start \(name) monitor"])
        manager.stopAll()
        XCTAssertEqual(factory.events.last, "release", "nothing stays silent after quitting")
    }

    /// The apps leave the old display before they arrive at the new one.
    func testAppsAreParkedOnTheMacsOwnOutputInBetween() {
        system.devices.append(.mock(4, "BuiltInSpeakerDevice"))
        system.processes = [AudioProcess(objectID: 70, pid: 700, bundleID: "com.example.player", isRunningOutput: true)]
        store.stored = AppRoutingSettings()
        let manager = makeManager()
        var waited: [String] = []
        manager.waitUntilIdle = { [system] in waited.append("\($0) \(system!.defaultUID ?? "")") }
        manager.setOutput(app: "com.example.player", deviceUID: "elgato")
        XCTAssertEqual(system.defaultChanges, ["BuiltInSpeakerDevice", "elgato"])
        XCTAssertEqual(waited, ["monitor BuiltInSpeakerDevice"])
        XCTAssertEqual(manager.deviceMonitor.defaultOutputUID, "elgato")
        XCTAssertEqual(store.stored.displacedDefaultUID, "monitor")
        // In silence there is nothing to keep apart.
        system.processes = [AudioProcess(objectID: 70, pid: 700, bundleID: "com.example.player", isRunningOutput: false)]
        system.notifyProcesses()
        manager.revertToDefault(app: "com.example.player")
        XCTAssertEqual(system.defaultChanges.last, "monitor")
        XCTAssertEqual(system.defaultChanges.count, 3)
    }

    func testSwitchWithoutTheHoldStillWorks() {
        system.processes = [AudioProcess(objectID: 70, pid: 700, bundleID: "com.example.player", isRunningOutput: true)]
        store.stored = AppRoutingSettings(softwareVolume: 50)
        factory.failHold = true
        let manager = makeManager()
        manager.setOutput(app: "com.example.player", deviceUID: "elgato")
        XCTAssertEqual(factory.runningVolume.map(\.deviceUID), ["elgato"])
        XCTAssertFalse(factory.events.contains("release"))
    }

    func testTemporaryFormatIsNotTakenForTheOriginal() {
        func bits(_ current: Int, _ last: FormatMemory?) -> Int { FormatMemory.originalBits(current: current, last: last, now: 1000) }
        XCTAssertEqual(bits(24, nil), 24)
        XCTAssertEqual(bits(16, FormatMemory(original: 24, other: 16, restoredAt: nil)), 24, "cut short")
        XCTAssertEqual(bits(16, FormatMemory(original: 24, other: 16, restoredAt: 995)), 24, "read too early")
        XCTAssertEqual(bits(16, FormatMemory(original: 24, other: 16, restoredAt: 900)), 16, "chosen by the user since")
        XCTAssertEqual(bits(24, FormatMemory(original: 24, other: 16, restoredAt: nil)), 24)
        XCTAssertEqual(bits(20, FormatMemory(original: 24, other: 16, restoredAt: nil)), 20)
    }

    /// An alert on the silent display would stop the playing one.
    func testSystemSoundsFollowThePlayingDisplayAndComeBack() {
        system.systemSoundUID = "monitor"
        let manager = makeManager()
        manager.setOutput(app: chrome, deviceUID: "elgato")
        XCTAssertEqual(system.systemSoundUID, "elgato")
        XCTAssertEqual(store.stored.displacedSystemSoundUID, "monitor")
        manager.revertToDefault(app: chrome)
        XCTAssertEqual(system.systemSoundUID, "monitor")
        XCTAssertNil(store.stored.displacedSystemSoundUID)

        manager.setOutput(app: chrome, deviceUID: "elgato")
        manager.restoreDefaultOutput()
        XCTAssertEqual(system.systemSoundUID, "monitor", "on quit")

        system.systemSoundUID = "elgato"
        store.stored.displacedSystemSoundUID = "monitor"
        store.stored.routes = [:]
        system.defaultUID = "monitor"
        store.stored.displacedDefaultUID = nil
        _ = makeManager()
        XCTAssertEqual(system.systemSoundUID, "monitor", "after a crash")
    }

    func testSystemSoundsElsewhereAreLeftAlone() {
        system.systemSoundUID = "speakers"
        let manager = makeManager()
        manager.setOutput(app: chrome, deviceUID: "elgato")
        XCTAssertEqual(system.systemSoundUID, "speakers")

        // Picked by the user while the Elgato stood in: kept.
        system.systemSoundUID = "monitor"
        system.notifyDevices()
        XCTAssertEqual(system.systemSoundUID, "elgato")
        system.systemSoundUID = "speakers"
        system.notifyDevices()
        manager.revertToDefault(app: chrome)
        XCTAssertEqual(system.systemSoundUID, "speakers")
        XCTAssertNil(store.stored.displacedSystemSoundUID)
    }

    /// The old route fades out at once, and comes back if the default output did not change after all.
    func testRouteIsMutedAsSoonAsTheDefaultMoves() throws {
        store.stored = AppRoutingSettings(softwareVolume: 50)
        let devices = AudioDeviceMonitor(system: system, scheduler: scheduler)
        let manager = RoutingManager(
            deviceMonitor: devices, processMonitor: AudioProcessMonitor(system: system, ownPID: 999, appName: { $0.bundleID }),
            factory: factory, permission: MockPermission(.authorized), store: store, scheduler: scheduler, onlyOneDisplayPlays: true
        )
        manager.reconcile()
        let route = try XCTUnwrap(factory.runningVolume.first)
        system.defaultUID = "elgato"
        system.notifyDevices()
        XCTAssertEqual(route.gain, 0)
        system.defaultUID = "monitor"
        system.notifyDevices()
        scheduler.advance(by: 1)
        XCTAssertEqual(factory.runningVolume.map(\.deviceUID), ["monitor"])
        XCTAssertEqual(factory.runningVolume.map(\.gain), [0.25])
        XCTAssertEqual(factory.events.last, "release")
    }

    func testOtherOutputsAreNotHeldBackAndAnUnfinishedRestartGivesUp() throws {
        store.stored = AppRoutingSettings(softwareVolume: 50)
        let manager = makeManager()
        manager.displayRestarting(uid: "monitor")
        try XCTUnwrap(factory.runningVolume.first).interrupt()
        manager.setOutput(app: music, deviceUID: "speakers")
        XCTAssertEqual(factory.running.map(\.deviceUID), ["speakers"])
        XCTAssertTrue(factory.runningVolume.isEmpty)
        scheduler.advance(by: RoutingManager.maximumHoldTime)
        XCTAssertEqual(factory.runningVolume.map(\.deviceUID), ["monitor"])
    }

    func testOldSettingsStillLoad() throws {
        let old = try JSONDecoder().decode(AppRoutingSettings.self, from: Data(#"{"routes":{"a":"b"}}"#.utf8))
        XCTAssertNil(old.preferredDisplayUID)
        XCTAssertNil(old.displacedDefaultUID)
    }
}
