import Foundation

/// Which display may play. On macOS 27 only one HDMI/DisplayPort output has a running audio clock
/// at a time: whichever link was set up last stops the other one (seen on 27.3 with a DisplayPort
/// monitor and an HDMI capture device). So when apps want two, one is chosen and the other is left out.
enum DisplayAudioPolicy {
    static var onlyOneDisplayPlays: Bool {
        #if arch(arm64)
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0))
        #else
        false
        #endif
    }

    /// - displays: the connected displays with audio.
    /// - defaultUID: the default output the user chose.
    /// - routeTargets: the outputs running apps are routed to.
    /// - preferred: the display the user chose last, in the menu or as the default output.
    /// Returns nil when no display is wanted.
    static func winner(displays: Set<String>, defaultUID: String?, routeTargets: Set<String>, preferred: String?) -> String? {
        let routed = routeTargets.intersection(displays)
        let wanted = routed.union(displays.intersection(Set([defaultUID].compactMap { $0 })))
        if let preferred, wanted.contains(preferred) { return preferred }
        // An app sent to a display on purpose says more than the default output does.
        if let target = routed.subtracting([defaultUID].compactMap { $0 }).min() { return target }
        return wanted.min()
    }
}
