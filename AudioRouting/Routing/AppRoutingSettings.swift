import Foundation

/// Saved routing: app bundle ID -> output device UID. Apps not listed use the system default output.
struct AppRoutingSettings: Codable, Equatable, Sendable {
    var routes: [String: String] = [:]
    /// Last known name of each device UID, so a disconnected device is shown by name, not UID.
    var deviceNames: [String: String] = [:]
    /// Mac-wide software volume, 0...100 (see SoftwareVolume).
    var softwareVolume: Int = 100
    var softwareMuted: Bool = false

    init(routes: [String: String] = [:], deviceNames: [String: String] = [:],
         softwareVolume: Int = 100, softwareMuted: Bool = false) {
        self.routes = routes
        self.deviceNames = deviceNames
        self.softwareVolume = softwareVolume
        self.softwareMuted = softwareMuted
    }

    /// Older settings lack `deviceNames` and the software volume.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        routes = try container.decodeIfPresent([String: String].self, forKey: .routes) ?? [:]
        deviceNames = try container.decodeIfPresent([String: String].self, forKey: .deviceNames) ?? [:]
        softwareVolume = min(max(try container.decodeIfPresent(Int.self, forKey: .softwareVolume) ?? 100, 0), 100)
        softwareMuted = try container.decodeIfPresent(Bool.self, forKey: .softwareMuted) ?? false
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
