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

    static let currentVersion = 1

    var version = RemoteStatus.currentVersion
    var pid: Int32
    /// authorized / denied / unknown
    var permission: String
    var defaultOutputUID: String?
    var devices: [Device]
    var apps: [App]
}

/// One change asked for by another program: a JSON file `<anything>.json` in `requests/`.
/// `deviceUID` absent or null sends the app back to the default output.
struct RemoteRequest: Codable, Equatable, Sendable {
    var bundleID: String
    var deviceUID: String?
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

    /// Polls once a second. Requests are rare and tiny, so polling is simpler than FSEvents.
    func start(interval: TimeInterval = 1) {
        tick()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// Stops polling and removes status.json, so readers can tell the app is not running.
    func stop() {
        timer?.invalidate()
        timer = nil
        try? fileManager.removeItem(at: statusURL)
        lastWritten = nil
    }

    /// Applies pending requests, then writes the status if it changed.
    func tick() {
        ensureFolders()
        processRequests()
        writeStatusIfChanged()
    }

    // MARK: Requests

    func processRequests() {
        guard let names = try? fileManager.contentsOfDirectory(atPath: requestsURL.path) else { return }
        for name in names.sorted() where name.hasSuffix(".json") && !name.hasPrefix(".") {
            let url = requestsURL.appendingPathComponent(name)
            let data = try? Data(contentsOf: url)
            try? fileManager.removeItem(at: url)
            guard let data, data.count <= Self.maxRequestSize,
                  let request = Self.parseRequest(data)
            else {
                logger.error("ignored malformed request \(name, privacy: .public)")
                continue
            }
            logger.notice("remote request \(request.bundleID, privacy: .public) -> \(request.deviceUID ?? "default", privacy: .public)")
            router.setOutput(app: request.bundleID, deviceUID: request.deviceUID)
        }
    }

    /// Decodes and validates a request. An empty device UID means the default output.
    nonisolated static func parseRequest(_ data: Data) -> RemoteRequest? {
        guard var request = try? JSONDecoder().decode(RemoteRequest.self, from: data) else { return nil }
        request.bundleID = request.bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.bundleID.isEmpty, request.bundleID.count <= 255 else { return nil }
        if let uid = request.deviceUID, uid.isEmpty { request.deviceUID = nil }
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
            apps: apps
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
        case .failed(_, let message): return ("failed", message)
        case .needsPermission: return ("needsPermission", nil)
        }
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
