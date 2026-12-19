import Foundation

/// The Mac-wide software volume. Outputs such as HDMI (a TV, a capture device) have no volume
/// control, so the Mac's own volume does nothing there. When this volume is below 100 or muted,
/// AudioRouting taps every other process's audio (the original output muted), scales it and plays
/// it on the default output. At 100 and not muted no tap exists, so nothing is added to the audio path.
///
/// Apps with their own route (another device, or their own volume) are left out of this tap, but
/// their route applies the same gain, so the volume covers every app wherever it plays.
enum SoftwareVolume {
    /// Route name in logs and the tap/aggregate names.
    static let routeName = "mac-volume"

    static func isNeeded(volume: Int, muted: Bool) -> Bool {
        muted || volume < 100
    }

    /// Linear gain for a 0...100 volume. Squared, so the lower half of the scale is usable
    /// (50 is about -12 dB) like a hardware volume control.
    static func gain(volume: Int, muted: Bool) -> Float32 {
        if muted { return 0 }
        let level = Float32(min(max(volume, 0), 100)) / 100
        return level * level
    }
}

/// What the menu and status.json say about the software volume.
enum SoftwareVolumeState: Equatable, Sendable {
    /// Volume 100, not muted: no tap.
    case off
    case on(deviceUID: String)
    case needsPermission
    /// No default output device.
    case noDevice
    case failed(message: String)
}
