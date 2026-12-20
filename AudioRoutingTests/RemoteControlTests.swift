import XCTest
@testable import AudioRouting

@MainActor
final class RemoteControlTests: XCTestCase {
    private var system: MockAudioSystem!
    private var factory: MockRouteFactory!
    private var store: MemorySettingsStore!
    private var folder: URL!

    override func setUp() async throws {
        system = MockAudioSystem()
        system.devices = [.mock(1, "speakers", "MacBook スピーカー"), .mock(2, "headphones"), .mock(3, "hdmi")]
        system.defaultUID = "speakers"
        system.processes = [
            .mock(10, pid: 100, "com.spotify.client"),
            .mock(20, pid: 200, "us.zoom.xos", playing: false),
        ]
        factory = MockRouteFactory()
        store = MemorySettingsStore()
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteControlTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeRemote() -> (RoutingManager, RemoteControl) {
        let manager = RoutingManager(
            deviceMonitor: AudioDeviceMonitor(system: system),
            processMonitor: AudioProcessMonitor(system: system, ownPID: 999, appName: { $0.bundleID }),
            factory: factory,
            permission: MockPermission(.authorized),
            store: store
        )
        manager.reconcile()
        return (manager, RemoteControl(router: manager, folder: folder, pid: 4242))
    }

    private func readStatus(_ remote: RemoteControl) throws -> RemoteStatus {
        try JSONDecoder().decode(RemoteStatus.self, from: Data(contentsOf: remote.statusURL))
    }

    private func writeRequest(_ remote: RemoteControl, _ name: String, _ json: String) throws {
        try json.write(to: remote.requestsURL.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    func testWritesStatusWithDevicesAppsAndSavedRoutes() throws {
        store.stored = AppRoutingSettings(routes: ["com.apple.Music": "headphones"])
        let (_, remote) = makeRemote()

        remote.tick()

        let status = try readStatus(remote)
        XCTAssertEqual(status.version, 1)
        XCTAssertEqual(status.pid, 4242)
        XCTAssertEqual(status.permission, "authorized")
        XCTAssertEqual(status.defaultOutputUID, "speakers")
        XCTAssertEqual(status.devices.map(\.uid), ["speakers", "headphones", "hdmi"])
        XCTAssertEqual(status.devices.first?.name, "MacBook スピーカー")
        XCTAssertEqual(status.apps.map(\.bundleID), ["com.spotify.client", "us.zoom.xos", "com.apple.Music"])
        let zoom = try XCTUnwrap(status.apps.first { $0.bundleID == "us.zoom.xos" })
        XCTAssertTrue(zoom.running)
        XCTAssertFalse(zoom.playing)
        XCTAssertNil(zoom.deviceUID)
        XCTAssertEqual(zoom.state, "default")
        let music = try XCTUnwrap(status.apps.last)
        XCTAssertFalse(music.running)
        XCTAssertEqual(music.deviceUID, "headphones")
    }

    func testRequestRoutesAppAndIsDeleted() throws {
        let (manager, remote) = makeRemote()
        remote.tick()

        try writeRequest(remote, "1.json", #"{"bundleID":"com.spotify.client","deviceUID":"headphones"}"#)
        remote.tick()

        XCTAssertEqual(manager.selectedDeviceUID(for: "com.spotify.client"), "headphones")
        XCTAssertEqual(factory.running.map(\.deviceUID), ["headphones"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remote.requestsURL.path), [])
        let spotify = try XCTUnwrap(try readStatus(remote).apps.first { $0.bundleID == "com.spotify.client" })
        XCTAssertEqual(spotify.deviceUID, "headphones")
        XCTAssertEqual(spotify.state, "routed")
    }

    func testNullOrEmptyDeviceRevertsToDefault() throws {
        store.stored = AppRoutingSettings(routes: ["com.spotify.client": "headphones", "us.zoom.xos": "hdmi"])
        let (manager, remote) = makeRemote()
        remote.tick()

        try writeRequest(remote, "1.json", #"{"bundleID":"com.spotify.client","deviceUID":null}"#)
        try writeRequest(remote, "2.json", #"{"bundleID":"us.zoom.xos","deviceUID":""}"#)
        remote.tick()

        XCTAssertNil(manager.selectedDeviceUID(for: "com.spotify.client"))
        XCTAssertNil(manager.selectedDeviceUID(for: "us.zoom.xos"))
        XCTAssertEqual(store.stored.routes, [:])
    }

    func testRequestsApplyInFileNameOrder() throws {
        let (manager, remote) = makeRemote()
        remote.tick()

        try writeRequest(remote, "0002.json", #"{"bundleID":"com.spotify.client","deviceUID":"hdmi"}"#)
        try writeRequest(remote, "0001.json", #"{"bundleID":"com.spotify.client","deviceUID":"headphones"}"#)
        remote.tick()

        XCTAssertEqual(manager.selectedDeviceUID(for: "com.spotify.client"), "hdmi")
    }

    func testMalformedRequestsAreDeletedAndIgnored() throws {
        let (manager, remote) = makeRemote()
        remote.tick()

        try writeRequest(remote, "1.json", "not json")
        try writeRequest(remote, "2.json", #"{"bundleID":"  ","deviceUID":"hdmi"}"#)
        remote.tick()

        XCTAssertEqual(store.stored.routes, [:])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remote.requestsURL.path), [])
        XCTAssertNil(manager.selectedDeviceUID(for: "com.spotify.client"))
    }

    func testHalfWrittenDotFilesAndOtherExtensionsAreLeftAlone() throws {
        let (manager, remote) = makeRemote()
        remote.tick()

        try writeRequest(remote, ".1.json", #"{"bundleID":"com.spotify.client","deviceUID":"hdmi"}"#)
        try writeRequest(remote, "1.tmp", #"{"bundleID":"com.spotify.client","deviceUID":"hdmi"}"#)
        remote.tick()

        XCTAssertNil(manager.selectedDeviceUID(for: "com.spotify.client"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remote.requestsURL.path).sorted(), [".1.json", "1.tmp"])
    }

    func testStatusIsWrittenOnlyWhenChanged() throws {
        let (_, remote) = makeRemote()

        remote.tick()
        remote.tick()
        XCTAssertEqual(remote.statusWriteCount, 1)

        system.processes.append(.mock(30, pid: 300, "com.apple.Safari"))
        system.notifyProcesses()
        remote.tick()
        XCTAssertEqual(remote.statusWriteCount, 2)
        XCTAssertTrue(try readStatus(remote).apps.contains { $0.bundleID == "com.apple.Safari" })

        try FileManager.default.removeItem(at: remote.statusURL)
        remote.tick()
        XCTAssertEqual(remote.statusWriteCount, 3)
    }

    // MARK: Without polling

    private func eventually(_ timeout: TimeInterval = 3, _ condition: () throws -> Bool) async rethrows -> TimeInterval? {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .seconds(timeout) {
            if try condition() { return Double((ContinuousClock.now - start).components.attoseconds) / 1e18 + Double((ContinuousClock.now - start).components.seconds) }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    func testRequestIsAppliedAndStatusWrittenWithoutWaitingForThePoll() async throws {
        let (manager, remote) = makeRemote()
        remote.start(interval: 1000)
        defer { remote.stop() }
        for (index, device) in ["headphones", "hdmi"].enumerated() {
            try writeRequest(remote, "\(index).json", #"{"bundleID":"com.spotify.client","deviceUID":"\#(device)"}"#)
            let time = await eventually { manager.selectedDeviceUID(for: "com.spotify.client") == device }
            XCTAssertLessThan(try XCTUnwrap(time), 0.9)
            let written = try await eventually { try readStatus(remote).apps.first { $0.bundleID == "com.spotify.client" }?.deviceUID == device }
            XCTAssertNotNil(written)
        }
    }

    func testEveryKindOfChangeIsWrittenWithoutThePoll() async throws {
        let (manager, remote) = makeRemote()
        remote.start(interval: 1000)
        defer { remote.stop() }
        system.processes.append(.mock(30, pid: 300, "com.apple.Safari"))
        system.notifyProcesses()
        var seen = try await eventually { try readStatus(remote).apps.contains { $0.bundleID == "com.apple.Safari" } }
        XCTAssertNotNil(seen, "app")
        manager.setSoftwareVolume(40)
        seen = try await eventually { try readStatus(remote).softwareVolume?.volume == 40 }
        XCTAssertNotNil(seen, "volume")
        system.defaultUID = "headphones"
        system.notifyDevices()
        seen = try await eventually { try readStatus(remote).defaultOutputUID == "headphones" }
        XCTAssertNotNil(seen, "default output")
        system.devices.removeLast()
        system.notifyDevices()
        seen = try await eventually { try readStatus(remote).devices.count == 2 }
        XCTAssertNotNil(seen, "devices")
        // Nothing changes any more: nothing is written.
        try await Task.sleep(for: .milliseconds(200))
        let count = remote.statusWriteCount
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(remote.statusWriteCount, count)
    }

    /// A writer that does not rename: the file is seen while still empty.
    func testRequestWrittenInPlaceIsNotLost() async throws {
        let (manager, remote) = makeRemote()
        remote.start(interval: 1000)
        defer { remote.stop() }
        let url = remote.requestsURL.appendingPathComponent("slow.json")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        try await Task.sleep(for: .milliseconds(300))
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data(#"{"bundleID":"com.spotify.client","deviceUID":"hdmi"}"#.utf8))
        try handle.close()
        let time = await eventually { manager.selectedDeviceUID(for: "com.spotify.client") == "hdmi" }
        XCTAssertNotNil(time)
    }

    func testMalformedRequestIsStillDeleted() async throws {
        let (_, remote) = makeRemote()
        remote.start(interval: 1000)
        defer { remote.stop() }
        try writeRequest(remote, "bad.json", "nonsense")
        let time = try await eventually { try FileManager.default.contentsOfDirectory(atPath: remote.requestsURL.path).isEmpty }
        XCTAssertNotNil(time)
    }

    func testRequestsFolderThatIsDeletedIsMadeAndWatchedAgain() async throws {
        let (manager, remote) = makeRemote()
        remote.start(interval: 1000)
        defer { remote.stop() }
        try FileManager.default.removeItem(at: remote.requestsURL)
        let made = await eventually { FileManager.default.fileExists(atPath: remote.requestsURL.path) }
        XCTAssertNotNil(made)
        try await Task.sleep(for: .milliseconds(100))
        try writeRequest(remote, "1.json", #"{"bundleID":"com.spotify.client","deviceUID":"hdmi"}"#)
        let time = await eventually { manager.selectedDeviceUID(for: "com.spotify.client") == "hdmi" }
        XCTAssertNotNil(time)
    }

    func testStopRemovesStatus() {
        let (_, remote) = makeRemote()
        remote.tick()
        XCTAssertTrue(FileManager.default.fileExists(atPath: remote.statusURL.path))

        remote.stop()

        XCTAssertFalse(FileManager.default.fileExists(atPath: remote.statusURL.path))
    }

    func testFailedRouteReportsMessage() {
        XCTAssertEqual(RemoteControl.describe(.failed(deviceUID: "x", message: "boom")).message, "boom")
        XCTAssertEqual(RemoteControl.describe(.deviceMissing(deviceUID: "x")).state, "deviceMissing")
        XCTAssertEqual(RemoteControl.permissionName(.denied), "denied")
    }
}
