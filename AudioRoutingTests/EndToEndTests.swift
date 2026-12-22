import CoreAudio
import XCTest
@testable import AudioRouting

/// The real RoutingManager with real Core Audio routes: two players (afplay standing in for two
/// apps), two output devices and the software volume. Skipped without permission or a second output.
@MainActor
final class EndToEndTests: XCTestCase {
    /// The real system, seen through a filter: only the test's players, under made-up bundle IDs,
    /// so the user's own apps are never routed.
    private final class PlayerSystem: AudioSystem {
        let real = CoreAudioSystem()
        var bundleIDs: [pid_t: String] = [:]
        /// Overrides the default output without touching the Mac's setting.
        var defaultUID: String?

        func outputDevices() -> [AudioOutputDevice] { real.outputDevices() }
        func defaultOutputDeviceUID() -> String? { defaultUID ?? real.defaultOutputDeviceUID() }
        func setDefaultOutputDevice(_ device: AudioOutputDevice) -> Bool { false }
        func systemSoundDeviceUID() -> String? { nil }
        func setSystemSoundDevice(_ device: AudioOutputDevice) -> Bool { false }
        func audioProcesses() -> [AudioProcess] {
            real.audioProcesses().compactMap { process in
                bundleIDs[process.pid].map {
                    AudioProcess(objectID: process.objectID, pid: process.pid, bundleID: $0, isRunningOutput: process.isRunningOutput)
                }
            }
        }
        func observeDevices(_ handler: @escaping @MainActor () -> Void) -> AudioObservation { real.observeDevices(handler) }
        func observeProcesses(_ handler: @escaping @MainActor () -> Void) -> AudioObservation { real.observeProcesses(handler) }
        func observeServiceRestart(_ handler: @escaping @MainActor () -> Void) -> AudioObservation { real.observeServiceRestart(handler) }
    }

    /// Real routes, with a level meter on each.
    private final class MeteredFactory: AudioRouteFactory {
        private(set) var routes: [String: ProcessRouter] = [:]
        private(set) var starts = 0

        func startRoute(bundleID: String, processObjectIDs: [AudioObjectID], device: AudioOutputDevice, gain: Float32, settleTime: TimeInterval,
                        onInterrupted: @escaping @MainActor () -> Void) throws -> ActiveAudioRoute {
            try start(bundleID, .processes(processObjectIDs), device, gain, settleTime, onInterrupted)
        }

        func startVolumeRoute(excluding processObjectIDs: [AudioObjectID], device: AudioOutputDevice, gain: Float32, settleTime: TimeInterval,
                              onInterrupted: @escaping @MainActor () -> Void) throws -> ActiveAudioRoute {
            try start(SoftwareVolume.routeName, .allExcept(processObjectIDs), device, gain, settleTime, onInterrupted)
        }

        func holdSound() throws -> SoundHold { try ProcessRouterFactory().holdSound() }
        func finish(_ routes: [ActiveAudioRoute], draining: Bool) { ProcessRouterFactory().finish(routes, draining: draining) }

        private func start(_ name: String, _ target: TapTarget, _ device: AudioOutputDevice, _ gain: Float32, _ settleTime: TimeInterval,
                           _ onInterrupted: @escaping @MainActor () -> Void) throws -> ProcessRouter {
            let router = try ProcessRouter(bundleID: name, target: target, device: device, gain: gain, settleTime: settleTime,
                                           metering: true, onInterrupted: onInterrupted)
            routes[name] = router
            starts += 1
            return router
        }
    }

    private var system: PlayerSystem!
    private var factory: MeteredFactory!
    private var manager: RoutingManager!
    private var players: [Process] = []
    private var files: [URL] = []
    private var first: AudioOutputDevice!
    private var second: AudioOutputDevice!

    override func setUp() async throws {
        guard TCCAudioCapturePermission().status == .authorized else {
            throw XCTSkip("「システム音声の録音」が許可されていないためスキップ")
        }
        system = PlayerSystem()
        factory = MeteredFactory()
        let devices = system.outputDevices()
        guard let defaultUID = system.defaultOutputDeviceUID(),
              let first = devices.first(where: { $0.uid == defaultUID }),
              let second = devices.first(where: { $0.uid != defaultUID && Self.canPlay($0, with: first) && OutputProbe.runs($0.objectID) })
        else { throw XCTSkip("動いている出力デバイスが2つないためスキップ") }
        self.first = first
        self.second = second
    }

    override func tearDown() async throws {
        manager?.stopAll()
        manager = nil
        ProcessRouter.waitForTeardowns(timeout: 5)
        for player in players where player.isRunning {
            player.terminate()
            player.waitUntilExit()
        }
        players = []
        files.forEach { try? FileManager.default.removeItem(at: $0) }
        files = []
    }

    /// Two displays cannot play at once on some Macs; even probing the other one stops the first.
    private static func canPlay(_ device: AudioOutputDevice, with first: AudioOutputDevice) -> Bool {
        !(DisplayAudioPolicy.onlyOneDisplayPlays && device.isDisplay && first.isDisplay && device.uid != first.uid)
    }

    private func makeManager(_ settings: AppRoutingSettings = AppRoutingSettings()) -> RoutingManager {
        let store = MemorySettingsStore()
        store.stored = settings
        let manager = RoutingManager(
            deviceMonitor: AudioDeviceMonitor(system: system, scheduler: MainQueueScheduler.shared),
            processMonitor: AudioProcessMonitor(system: system, appName: { $0.bundleID }, scheduler: MainQueueScheduler.shared),
            factory: factory, permission: TCCAudioCapturePermission(), store: store
        )
        self.manager = manager
        manager.reconcile()
        return manager
    }

    /// Plays a quiet tone (or digital silence) as the app `bundleID`.
    private func play(as bundleID: String, silent: Bool = false, seconds: Int = 20) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("audiorouting-e2e-\(UUID().uuidString).wav")
        try AudioDiagnostics.toneWAV(seconds: seconds).write(to: url)
        files.append(url)
        let player = try AudioDiagnostics.startAfplay(url, volume: silent ? "0" : "0.05")
        players.append(player)
        system.bundleIDs[player.processIdentifier] = bundleID
        let seen = await AudioDiagnostics.waitUntil {
            self.system.audioProcesses().contains { $0.pid == player.processIdentifier && $0.isRunningOutput }
        }
        XCTAssertTrue(seen, "\(bundleID) is playing")
        manager?.processMonitor.refresh()
    }

    private func peak(_ name: String, seconds: Double = 0.6) async -> Float32 {
        factory.routes[name]?.meter?.reset()
        try? await Task.sleep(for: .seconds(seconds))
        return factory.routes[name]?.meter?.peak ?? 0
    }

    private func hears(_ name: String) async -> Bool {
        await AudioDiagnostics.waitUntil(seconds: 4) { (self.factory.routes[name]?.meter?.peak ?? 0) > 0.0005 }
    }

    /// App A on one device and app B on the other, at the same time: each device gets only its app.
    func testTwoAppsPlayOnTwoDevicesWithoutMixing() async throws {
        system.defaultUID = "none"
        try await play(as: "test.loud")
        try await play(as: "test.silent", silent: true)
        let manager = makeManager()

        manager.setOutput(app: "test.loud", deviceUID: first.uid)
        manager.setOutput(app: "test.silent", deviceUID: second.uid)

        var loud = await hears("test.loud")
        XCTAssertTrue(loud)
        var silentPeak = await peak("test.silent")
        XCTAssertEqual(silentPeak, 0, "nothing of the loud app on the other device")
        XCTAssertEqual(factory.routes["test.silent"]?.hasRunIO, true)

        // Swap the devices while playing.
        manager.setOutput(app: "test.loud", deviceUID: second.uid)
        manager.setOutput(app: "test.silent", deviceUID: first.uid)
        XCTAssertEqual(factory.routes["test.loud"]?.deviceUID, second.uid)
        loud = await hears("test.loud")
        XCTAssertTrue(loud)
        silentPeak = await peak("test.silent")
        XCTAssertEqual(silentPeak, 0)
    }

    /// Adding and removing a routed app updates the volume route in place.
    func testVolumeRouteFollowsRoutedAppsInPlace() async throws {
        system.defaultUID = first.uid
        try await play(as: "test.loud")
        let manager = makeManager(AppRoutingSettings(softwareVolume: 50))
        let volume = try XCTUnwrap(factory.routes[SoftwareVolume.routeName])
        let heard = await hears(SoftwareVolume.routeName)
        XCTAssertTrue(heard)
        let tap = volume.tapID
        XCTAssertNotEqual(tap, 0)

        for _ in 0..<3 {
            manager.setOutput(app: "test.loud", deviceUID: second.uid)
            XCTAssertTrue(factory.routes[SoftwareVolume.routeName] === volume, "the volume route is updated, not rebuilt")
            let routed = await hears("test.loud")
            XCTAssertTrue(routed)
            manager.setOutput(app: "test.loud", deviceUID: nil)
            XCTAssertTrue(factory.routes[SoftwareVolume.routeName] === volume)
        }
        XCTAssertEqual(volume.tapID, tap)
    }

    /// Two apps on the default output: lowering one leaves the other alone, with no Mac-wide route.
    func testAppVolumeScalesOnlyThatApp() async throws {
        system.defaultUID = first.uid
        try await play(as: "test.quiet")
        try await play(as: "test.other")
        let manager = makeManager()

        manager.setAppVolume(app: "test.quiet", 90)
        let heard = await hears("test.quiet")
        XCTAssertTrue(heard)
        let before = await peak("test.quiet")
        let starts = factory.starts

        manager.setAppVolume(app: "test.quiet", 45)
        try await Task.sleep(for: .milliseconds(200))
        let after = await peak("test.quiet")
        XCTAssertEqual(after / before, 0.25, accuracy: 0.05)
        manager.setAppVolume(app: "test.quiet", muted: true)
        try await Task.sleep(for: .milliseconds(200))
        let muted = await peak("test.quiet")
        XCTAssertEqual(muted, 0)
        XCTAssertEqual(factory.starts, starts, "volume changes keep the route")
        XCTAssertNil(factory.routes["test.other"])
        XCTAssertNil(factory.routes[SoftwareVolume.routeName])

        manager.setAppVolume(app: "test.quiet", 100, muted: false)
        XCTAssertNil(manager.activeRoutes["test.quiet"])
    }

    /// Many quick changes of output, volume and wake-ups: the last choice wins and nothing is left behind.
    func testRapidChangesEndInTheRightStateWithoutLeaks() async throws {
        let baseline = AudioDiagnostics.counts()
        system.defaultUID = first.uid
        try await play(as: "test.loud", seconds: 60)
        let manager = makeManager(AppRoutingSettings(softwareVolume: 50))
        var slowest = Duration.zero

        for round in 0..<20 {
            let start = ContinuousClock.now
            manager.setOutput(app: "test.loud", deviceUID: round.isMultiple(of: 2) ? second.uid : nil)
            manager.setSoftwareVolume(round.isMultiple(of: 5) ? 100 : 30 + round)
            if round.isMultiple(of: 7) { manager.reconcile(rebuilding: manager.deviceMonitor.deviceUIDs) }
            slowest = max(slowest, ContinuousClock.now - start)
            try await Task.sleep(for: .milliseconds(50))
        }
        manager.setOutput(app: "test.loud", deviceUID: second.uid)

        XCTAssertEqual(manager.activeRoutes["test.loud"]?.deviceUID, second.uid)
        XCTAssertEqual(manager.softwareVolumeState, .on(deviceUID: first.uid))
        let heard = await hears("test.loud")
        XCTAssertTrue(heard)
        manager.stopAll()
        XCTAssertTrue(ProcessRouter.waitForTeardowns(timeout: 10))
        let clean = await AudioDiagnostics.waitUntil(seconds: 5) { AudioDiagnostics.counts() == baseline }
        XCTAssertTrue(clean, "left behind: \(AudioDiagnostics.counts()) vs \(baseline)")
        print("slowest change on the main thread:", slowest)
    }

    /// A connected device whose clock never starts is reported as failed, without blocking the main
    /// thread. Runs only while such a device is connected.
    func testHungDeviceIsReportedWithoutBlocking() async throws {
        guard let hung = system.outputDevices().first(where: { Self.canPlay($0, with: first) && !OutputProbe.runs($0.objectID) }) else {
            throw XCTSkip("動かない出力デバイスがないためスキップ")
        }
        system.defaultUID = first.uid
        try await play(as: "test.loud", seconds: 40)
        let manager = makeManager()

        manager.setOutput(app: "test.loud", deviceUID: hung.uid)
        let failed = await AudioDiagnostics.waitUntil(seconds: 20) { manager.failure(for: "test.loud") != nil }
        XCTAssertTrue(failed)
        XCTAssertEqual(manager.failure(for: "test.loud")?.message, RoutingManager.outputNeverRanMessage)

        // Wait for the retry, then leave the hung device while its IO is still starting.
        let retried = await AudioDiagnostics.waitUntil(seconds: 10) { manager.activeRoutes["test.loud"] != nil }
        XCTAssertTrue(retried)
        let start = ContinuousClock.now
        manager.setOutput(app: "test.loud", deviceUID: second.uid)
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(elapsed, .seconds(2))
        let heard = await hears("test.loud")
        XCTAssertTrue(heard)
        print("leaving the hung device took", elapsed)
        ProcessRouter.waitForTeardowns(timeout: 15)
    }

    /// An app that stops playing for longer than the HAL's idle time must be heard again when it resumes.
    func testRouteIsHeardAgainAfterALongPause() async throws {
        system.defaultUID = first.uid
        try await play(as: "test.loud")
        let manager = makeManager(AppRoutingSettings(routes: ["test.loud": second.uid]))
        var heard = await hears("test.loud")
        XCTAssertTrue(heard)
        let pid = try XCTUnwrap(players.first).processIdentifier
        let startsBefore = factory.starts

        kill(pid, SIGSTOP)
        try await Task.sleep(for: .seconds(14))
        kill(pid, SIGCONT)

        factory.routes["test.loud"]?.meter?.reset()
        heard = await hears("test.loud")
        XCTAssertTrue(heard)
        XCTAssertEqual(manager.status(for: "test.loud"), .routed(deviceUID: second.uid))
        XCTAssertNil(manager.failure(for: "test.loud"))
        print("starts during pause:", factory.starts - startsBefore)
    }
}

/// Whether a device really runs (a listed monitor may never start its clock).
@MainActor
enum OutputProbe {
    static func runs(_ device: AudioObjectID) -> Bool {
        let gain = GainRamp()
        var proc: AudioDeviceIOProcID?
        let block = ProcessRouter.makeIOBlock(tapStreamCount: 0, stereo: .first, gain: gain, meter: nil)
        guard AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil, block) == noErr, let proc else { return false }
        defer {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
        }
        guard AudioDeviceStart(device, proc) == noErr else { return false }
        for _ in 0..<20 where !gain.hasRun { Thread.sleep(forTimeInterval: 0.05) }
        return gain.hasRun
    }
}
