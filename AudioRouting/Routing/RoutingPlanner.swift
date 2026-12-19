import CoreAudio
import Foundation

/// One app's audio sent to one output device.
struct DesiredRoute: Hashable, Sendable {
    let bundleID: String
    let deviceUID: String
    /// Core Audio process objects of the app, sorted. A change here updates the existing tap.
    let processObjectIDs: [AudioObjectID]
}

struct RoutingPlan: Equatable, Sendable {
    /// Routes to start. When the app already has a route (to another device), the new one is
    /// started before the old one is stopped, so the audio never falls back to the default output.
    var create: [DesiredRoute] = []
    /// Routes to stop that are not replaced by a route in `create`.
    var destroy: [DesiredRoute] = []
    /// Running routes whose device is unchanged but whose processes changed: the tap is updated
    /// in place instead of being rebuilt.
    var update: [DesiredRoute] = []

    var isEmpty: Bool { create.isEmpty && destroy.isEmpty && update.isEmpty }
}

/// Pure routing computation, kept free of Core Audio so it can be unit-tested directly.
enum RoutingPlanner {
    /// Routes that should exist now. A running app is routed when its saved device is connected and
    /// is not already the system default. An app with its own volume is also routed when it plays
    /// on the default output, because its route is what scales its audio.
    static func desiredRoutes(
        settings: AppRoutingSettings,
        apps: [AudioApp],
        connectedDeviceUIDs: Set<String>,
        defaultOutputUID: String?
    ) -> [String: DesiredRoute] {
        var result: [String: DesiredRoute] = [:]
        for app in apps {
            guard !app.processes.isEmpty else { continue }
            let saved = settings.routes[app.bundleID].flatMap { connectedDeviceUIDs.contains($0) ? $0 : nil }
            guard let deviceUID = saved ?? defaultOutputUID, connectedDeviceUIDs.contains(deviceUID) else { continue }
            let hasVolume = settings.appVolumes[app.bundleID]?.isNeeded ?? false
            guard deviceUID != defaultOutputUID || hasVolume else { continue }
            result[app.bundleID] = DesiredRoute(
                bundleID: app.bundleID,
                deviceUID: deviceUID,
                processObjectIDs: app.processes.map(\.objectID).sorted()
            )
        }
        return result
    }

    /// The difference between what is running and what should be.
    static func plan(desired: [String: DesiredRoute], active: [String: DesiredRoute]) -> RoutingPlan {
        var plan = RoutingPlan()
        for (bundleID, route) in active where desired[bundleID] == nil {
            plan.destroy.append(route)
        }
        for (bundleID, route) in desired {
            guard let current = active[bundleID] else {
                plan.create.append(route)
                continue
            }
            if current.deviceUID != route.deviceUID {
                plan.create.append(route)
            } else if current.processObjectIDs != route.processObjectIDs {
                plan.update.append(route)
            }
        }
        plan.destroy.sort { $0.bundleID < $1.bundleID }
        plan.create.sort { $0.bundleID < $1.bundleID }
        plan.update.sort { $0.bundleID < $1.bundleID }
        return plan
    }
}
