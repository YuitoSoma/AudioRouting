import Foundation

/// One app's own volume, on top of the Mac-wide software volume.
struct AppVolume: Codable, Equatable, Sendable {
    static let full = AppVolume()

    /// 0...100
    private(set) var volume: Int
    var muted: Bool

    init(volume: Int = 100, muted: Bool = false) {
        self.volume = min(max(volume, 0), 100)
        self.muted = muted
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(volume: try container.decodeIfPresent(Int.self, forKey: .volume) ?? 100,
                  muted: try container.decodeIfPresent(Bool.self, forKey: .muted) ?? false)
    }

    /// Below 100 or muted: the app's audio must go through a route that scales it.
    var isNeeded: Bool { SoftwareVolume.isNeeded(volume: volume, muted: muted) }
    var gain: Float32 { SoftwareVolume.gain(volume: volume, muted: muted) }
}

/// Saved routing: app bundle ID -> output device UID. Apps not listed use the system default output.
struct AppRoutingSettings: Codable, Equatable, Sendable {
    var routes: [String: String] = [:]
    /// Last known name of each device UID, so a disconnected device is shown by name, not UID.
    var deviceNames: [String: String] = [:]
    /// Mac-wide software volume, 0...100 (see SoftwareVolume).
    var softwareVolume: Int = 100
    var softwareMuted: Bool = false
    /// App bundle ID -> its own volume. Apps at 100 and not muted are not listed.
    var appVolumes: [String: AppVolume] = [:]
    /// The HDMI/DisplayPort output the user chose last (see DisplayAudioPolicy).
    var preferredDisplayUID: String?
    /// The user's default output while another display stands in for it.
    var displacedDefaultUID: String?
    /// The same for the output of system sounds.
    var displacedSystemSoundUID: String?

    init(routes: [String: String] = [:], deviceNames: [String: String] = [:],
         softwareVolume: Int = 100, softwareMuted: Bool = false, appVolumes: [String: AppVolume] = [:]) {
        self.routes = routes
        self.deviceNames = deviceNames
        self.softwareVolume = softwareVolume
        self.softwareMuted = softwareMuted
        self.appVolumes = appVolumes
    }

    /// Older settings lack `deviceNames`, the software volume and the app volumes.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        routes = try container.decodeIfPresent([String: String].self, forKey: .routes) ?? [:]
        deviceNames = try container.decodeIfPresent([String: String].self, forKey: .deviceNames) ?? [:]
        softwareVolume = min(max(try container.decodeIfPresent(Int.self, forKey: .softwareVolume) ?? 100, 0), 100)
        softwareMuted = try container.decodeIfPresent(Bool.self, forKey: .softwareMuted) ?? false
        appVolumes = try container.decodeIfPresent([String: AppVolume].self, forKey: .appVolumes) ?? [:]
        preferredDisplayUID = try container.decodeIfPresent(String.self, forKey: .preferredDisplayUID)
        displacedDefaultUID = try container.decodeIfPresent(String.self, forKey: .displacedDefaultUID)
        displacedSystemSoundUID = try container.decodeIfPresent(String.self, forKey: .displacedSystemSoundUID)
    }

    /// Keeps names only for devices some route still uses.
    mutating func pruneDeviceNames() {
        let used = Set(routes.values)
        deviceNames = deviceNames.filter { used.contains($0.key) }
    }
}

protocol SettingsStore {
    func load() -> AppRoutingSettings
    func save(_ settings: AppRoutingSettings)
}

/// Stores settings as JSON under one UserDefaults key. Missing or corrupt data loads as empty settings.
final class UserDefaultsSettingsStore: SettingsStore {
    static let defaultKey = "AppRoutingSettings"

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = UserDefaultsSettingsStore.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    func load() -> AppRoutingSettings {
        guard let data = defaults.data(forKey: key),
              let settings = try? JSONDecoder().decode(AppRoutingSettings.self, from: data)
        else { return AppRoutingSettings() }
        return settings
    }

    func save(_ settings: AppRoutingSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: key)
    }
}
