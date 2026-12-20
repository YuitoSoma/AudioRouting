import Foundation
import os

/// What other programs (MacRemoteViewer over SSH) read: the devices, the apps and their routes.
/// Written to `status.json` in the remote folder whenever it changes.
struct RemoteStatus: Codable, Equatable, Sendable {
    struct Device: Codable, Equatable, Sendable {
        let uid: String
        let name: String
    }

    struct App: Codable, Equatable, Sendable {
        let bundleID: String
        let name: String
        /// False for an app that has a saved route but no audio process right now.
        let running: Bool
        let playing: Bool
        /// The saved output; absent means the system default output.
        let deviceUID: String?
        /// default / routed / deviceMissing / failed / needsPermission
        let state: String
        let message: String?
    }

    /// The Mac-wide software volume (see SoftwareVolume). Absent in status files of versions
    /// before 0.4.0, so a reader can tell whether it can ask for it.
    struct Volume: Codable, Equatable, Sendable {
        /// 0...100
        let volume: Int
        let muted: Bool
        /// off (100 and not muted, no tap) / on / needsPermission / noDevice / failed
        let state: String
        let message: String?
    }

    static let currentVersion = 1

    var version = RemoteStatus.currentVersion
    var pid: Int32
    /// authorized / denied / unknown
    var permission: String
    var defaultOutputUID: String?
    var devices: [Device]
    var apps: [App]
    var softwareVolume: Volume?
}

/// One change asked for by another program: a JSON file `<anything>.json` in `requests/`.
/// An app's output: `bundleID` and `deviceUID` (absent or null sends the app back to the default output).
/// The software volume: `volume` (0...100) and/or `muted`. One request can carry both.
struct RemoteRequest: Codable, Equatable, Sendable {
    var bundleID: String?
    var deviceUID: String?
    var volume: Int?
    var muted: Bool?
}

/// File-based remote control, so the routes can be changed from another computer over SSH
/// without a network listener:
///
///     ~/Library/Application Support/AudioRouting/Remote/status.json     (written by the app)
///     ~/Library/Application Support/AudioRouting/Remote/requests/*.json (written by others)
///
/// Writers should write to a dot-file first and rename it, so a half-written request is never read.
/// Requests are applied in file-name order and deleted; malformed ones are deleted and logged.
@MainActor
final class RemoteControl {
    static let statusFileName = "status.json"
    static let requestsFolderName = "requests"
    /// Larger files are not requests (a request is a bundle ID and a device UID).
    static let maxRequestSize = 4096

    let folder: URL
    var statusURL: URL { folder.appendingPathComponent(Self.statusFileName) }
    var requestsURL: URL { folder.appendingPathComponent(Self.requestsFolderName, isDirectory: true) }

    private let router: RoutingManager
    private let fileManager: FileManager
    private let pid: Int32
    private var lastWritten: RemoteStatus?
    private var timer: Timer?
    private var requestsWatcher: DispatchSourceFileSystemObject?
    private var retry: DispatchWorkItem?
    private var isTracking = false
    private let logger = Logger(subsystem: "local.audiorouting", category: "RemoteControl")

    /// Number of times status.json was written (for tests).
    private(set) var statusWriteCount = 0

    static var defaultFolder: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("AudioRouting", isDirectory: true)
            .appendingPathComponent("Remote", isDirectory: true)
    }

    init(router: RoutingManager, folder: URL = RemoteControl.defaultFolder,
         fileManager: FileManager = .default,
         pid: Int32 = ProcessInfo.processInfo.processIdentifier) {
        self.router = router
        self.folder = folder
        self.fileManager = fileManager
        self.pid = pid
    }

    /// Reacts to changes: the kernel reports new requests, Observation reports a new status. The
    /// slow poll is only a safety net (e.g. someone deleted status.json).
    func start(interval: TimeInterval = 30) {
        tick()
        watchRequests()
        trackStatus()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
                self?.watchRequests()
            }
        }
        timer?.tolerance = interval / 3
    }

    private func watchRequests() {
        guard requestsWatcher == nil else { return }
        let descriptor = open(requestsURL.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let watcher = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .revoke], queue: .main
        )
        watcher.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.requestsChanged() }
        }
        watcher.setCancelHandler { close(descriptor) }
        requestsWatcher = watcher
        watcher.resume()
    }

    private func requestsChanged() {
        guard let watcher = requestsWatcher else { return }
        if !watcher.data.isDisjoint(with: [.delete, .rename, .revoke]) {
            // The folder is gone or elsewhere: make and watch a new one.
            watcher.cancel()
            requestsWatcher = nil
            tick()
            watchRequests()
            return
        }
        // Noticed the moment the file appears, so its contents may still be on the way.
        if !processRequests(leavingUnreadable: true) {
            retry?.cancel()
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.tick() }
            }
            retry = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
        }
        writeStatusIfChanged()
    }

    /// Writes the status soon after anything it is made of changes. Several changes in a row are
    /// written once.
    private func trackStatus() {
        isTracking = true
        withObservationTracking {
            _ = currentStatus()
        } onChange: { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                MainActor.assumeIsolated {
                    guard let self, self.isTracking else { return }
                    self.trackStatus()
                    self.writeStatusIfChanged()
                }
            }
        }
    }

    /// Stops polling and removes status.json, so readers can tell the app is not running.
    func stop() {
        isTracking = false
        retry?.cancel()
        requestsWatcher?.cancel()
        requestsWatcher = nil
        timer?.invalidate()
        timer = nil
        try? fileManager.removeItem(at: statusURL)
        lastWritten = nil
    }

    /// Applies pending requests, then writes the status if it changed.
    func tick() {
        if !fileManager.fileExists(atPath: requestsURL.path) { ensureFolders() }
        processRequests()
        writeStatusIfChanged()
    }

    // MARK: Requests

    /// With `leavingUnreadable`, requests that make no sense (yet) are left for the next time, and
    /// the result is false if there were any.
    @discardableResult
    func processRequests(leavingUnreadable: Bool = false) -> Bool {
        guard let names = try? fileManager.contentsOfDirectory(atPath: requestsURL.path) else { return true }
        var readAll = true
        for name in names.sorted() where name.hasSuffix(".json") && !name.hasPrefix(".") {
            let url = requestsURL.appendingPathComponent(name)
            let data = try? Data(contentsOf: url)
            if leavingUnreadable, data.flatMap(Self.parseRequest) == nil {
                readAll = false
                continue
            }
            try? fileManager.removeItem(at: url)
            guard let data, data.count <= Self.maxRequestSize,
                  let request = Self.parseRequest(data)
            else {
                logger.error("ignored malformed request \(name, privacy: .public)")
                continue
            }
            if let bundleID = request.bundleID {
                logger.notice("remote request \(bundleID, privacy: .public) -> \(request.deviceUID ?? "default", privacy: .public)")
                router.setOutput(app: bundleID, deviceUID: request.deviceUID)
            }
            if request.volume != nil || request.muted != nil {
                logger.notice("remote request volume \(request.volume.map { "\($0)" } ?? "-", privacy: .public) muted \(request.muted.map { "\($0)" } ?? "-", privacy: .public)")
                router.setSoftwareVolume(request.volume, muted: request.muted)
            }
        }
        return readAll
    }

    /// Decodes and validates a request. An empty device UID means the default output.
    /// A request must name an app or carry a volume or mute.
    nonisolated static func parseRequest(_ data: Data) -> RemoteRequest? {
        guard var request = try? JSONDecoder().decode(RemoteRequest.self, from: data) else { return nil }
        if let bundleID = request.bundleID {
            let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 255 else { return nil }
            request.bundleID = trimmed
        } else {
            guard request.volume != nil || request.muted != nil else { return nil }
            request.deviceUID = nil
        }
        if let uid = request.deviceUID, uid.isEmpty { request.deviceUID = nil }
        if let volume = request.volume { request.volume = min(max(volume, 0), 100) }
        return request
    }

    // MARK: Status

    func currentStatus() -> RemoteStatus {
        let devices = router.deviceMonitor.devices.map { RemoteStatus.Device(uid: $0.uid, name: $0.name) }
        var apps: [RemoteStatus.App] = router.processMonitor.apps.map { app in
            makeApp(bundleID: app.bundleID, name: app.name, running: true, playing: app.isPlaying)
        }
        let running = Set(apps.map(\.bundleID))
        for bundleID in router.settings.routes.keys.sorted() where !running.contains(bundleID) {
            apps.append(makeApp(bundleID: bundleID, name: bundleID, running: false, playing: false))
        }
        return RemoteStatus(
            pid: pid,
            permission: Self.permissionName(router.permissionStatus),
            defaultOutputUID: router.deviceMonitor.defaultOutputUID,
            devices: devices,
            apps: apps,
            softwareVolume: Self.describeVolume(
                volume: router.softwareVolume, muted: router.softwareMuted, state: router.softwareVolumeState
            )
        )
    }

    func writeStatusIfChanged() {
        let status = currentStatus()
        if status == lastWritten, fileManager.fileExists(atPath: statusURL.path) { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        do {
            try encoder.encode(status).write(to: statusURL, options: .atomic)
            lastWritten = status
            statusWriteCount += 1
        } catch {
            logger.error("write status: \(error)")
        }
    }

    private func makeApp(bundleID: String, name: String, running: Bool, playing: Bool) -> RemoteStatus.App {
        let (state, message) = Self.describe(router.status(for: bundleID))
        return RemoteStatus.App(
            bundleID: bundleID, name: name, running: running, playing: playing,
            deviceUID: router.selectedDeviceUID(for: bundleID), state: state, message: message
        )
    }

    nonisolated static func describe(_ status: AppRouteStatus) -> (state: String, message: String?) {
        switch status {
        case .systemDefault: return ("default", nil)
        case .routed: return ("routed", nil)
        case .deviceMissing: return ("deviceMissing", nil)
        case .displayBusy: return ("displayBusy", "ほかのディスプレイで再生中です（macOS では同時に 1 台しか鳴りません）")
        case .failed(_, let message): return ("failed", message)
        case .needsPermission: return ("needsPermission", nil)
        }
    }

    nonisolated static func describeVolume(volume: Int, muted: Bool, state: SoftwareVolumeState) -> RemoteStatus.Volume {
        let (name, message): (String, String?) = switch state {
        case .off: ("off", nil)
        case .on: ("on", nil)
        case .needsPermission: ("needsPermission", "AudioRouting に「システム音声の録音」の許可が必要です")
        case .noDevice: ("noDevice", "既定の出力デバイスがありません")
        case .failed(let message): ("failed", message)
        }
        return RemoteStatus.Volume(volume: volume, muted: muted, state: name, message: message)
    }

    nonisolated static func permissionName(_ status: AudioCapturePermissionStatus) -> String {
        switch status {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .unknown: return "unknown"
        }
    }

    private func ensureFolders() {
        // Owner only: the folder controls where this user's audio goes.
        try? fileManager.createDirectory(
            at: requestsURL, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }
}
