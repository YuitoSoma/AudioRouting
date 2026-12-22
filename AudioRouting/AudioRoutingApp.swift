import CoreAudio
import AppKit
import SwiftUI

@main
struct AudioRoutingApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            if let routingManager = model.routingManager, let volumeKeys = model.volumeKeys {
                MenuContentView(router: routingManager, loginItem: model.loginItem, volumeKeys: volumeKeys)
            } else {
                Text(model.inactiveReason)
                Button("AudioRouting を終了") { NSApplication.shared.terminate(nil) }
            }
        } label: {
            Image(systemName: MenuBarIcon.symbol(for: model.routingManager?.overallState ?? .idle))
        }
        .menuBarExtraStyle(.menu)
    }
}

enum MenuBarIcon {
    static func symbol(for state: RoutingOverallState) -> String {
        switch state {
        case .idle: "speaker.wave.2"
        case .routing: "speaker.wave.2.fill"
        case .needsAttention: "exclamationmark.triangle"
        }
    }
}

/// Owns the long-lived monitors and the routing manager for the app's lifetime.
@MainActor
final class AppModel {
    /// Nil while running the self-test or hosting unit tests: then no routes are created from
    /// the saved settings and nothing is monitored.
    let routingManager: RoutingManager?
    let volumeKeys: VolumeKeyController?
    let loginItem = LoginItemController(service: MainAppLoginItemService())
    /// Lets MacRemoteViewer (over SSH) read and change the routes; see RemoteControl.
    private var remoteControl: RemoteControl?
    private var displayKeeper: DisplayAudioKeeper?
    private(set) var inactiveReason = ""
    private var restartObservation: AudioObservation?
    private var permissionTimer: Timer?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    /// How often the permission is re-read while it is missing (macOS sends no notification).
    static let permissionPollInterval: TimeInterval = 3

    static var isHostingUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    init() {
        if let reportPath = SelfTest.requestedReportPath {
            routingManager = nil
            volumeKeys = nil
            inactiveReason = "セルフテスト実行中…"
            SelfTest.runAndQuit(reportPath: reportPath)
            return
        }
        if Self.isHostingUnitTests {
            routingManager = nil
            volumeKeys = nil
            inactiveReason = "テスト実行中"
            return
        }

        let scheduler = MainQueueScheduler.shared
        let system = CoreAudioSystem(scheduler: scheduler)
        let routingManager = RoutingManager(
            deviceMonitor: AudioDeviceMonitor(system: system, scheduler: scheduler),
            processMonitor: AudioProcessMonitor(system: system, scheduler: scheduler),
            factory: ProcessRouterFactory(),
            permission: TCCAudioCapturePermission(),
            store: UserDefaultsSettingsStore(),
            scheduler: scheduler,
            onlyOneDisplayPlays: DisplayAudioPolicy.onlyOneDisplayPlays
        )
        self.routingManager = routingManager
        let overlay = VolumeOverlay(scheduler: scheduler)
        let volumeKeys = VolumeKeyController(
            router: routingManager, tap: VolumeKeyEventTap(), scheduler: scheduler,
            showVolume: { overlay.show(volume: $0, muted: $1) }
        )
        self.volumeKeys = volumeKeys
        routingManager.onPermissionStatusChange = { [weak self] status in
            self?.updatePermissionPolling(status)
        }
        let displayKeeper = DisplayAudioKeeper(
            displays: { [routingManager] in routingManager.displaysInUse },
            competing: { [routingManager] in routingManager.competingDisplays },
            hardware: DCPDisplayAudioHardware(), scheduler: scheduler,
            observeRunning: { device, handler in
                CoreAudioProperty.listen(device.objectID, kAudioDevicePropertyDeviceIsRunningSomewhere, handler: handler)
            },
            onRestart: { [routingManager] in routingManager.displayRestarting(uid: $0) },
            onRestarted: { [routingManager] in routingManager.displayRestarted(uid: $0) },
            onRecovered: { [routingManager] in routingManager.displayRecovered(uid: $0) }
        )
        // Before the first reconcile, which may start sound on a display that is idle now.
        displayKeeper.devicesChanged()
        displayKeeper.start()
        self.displayKeeper = displayKeeper
        routingManager.onDeviceSetChange = { [weak displayKeeper] in displayKeeper?.devicesChanged() }
        routingManager.prepareDisplay = { [weak displayKeeper] in displayKeeper?.prepare($0, takesOver: $1) }
        routingManager.waitUntilIdle = { [weak displayKeeper] in displayKeeper?.waitUntilIdle($0) }

        routingManager.reconcile()
        updatePermissionPolling(routingManager.permissionStatus)

        let remote = RemoteControl(router: routingManager)
        remote.start()
        remoteControl = remote

        restartObservation = system.observeServiceRestart { [routingManager] in
            routingManager.audioServiceRestarted()
        }
        observe(NotificationCenter.default, NSApplication.willTerminateNotification) { [routingManager, remote, volumeKeys, displayKeeper] in
            displayKeeper.stop()
            volumeKeys.stop()
            remote.stop()
            routingManager.restoreDefaultOutput()
            routingManager.stopAll()
            ProcessRouter.waitForTeardowns(timeout: 2)
        }
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification) { [routingManager] in
            routingManager.systemDidWake()
        }
        // The menu is about to open: show fresh login item and permission state.
        observe(NotificationCenter.default, NSMenu.didBeginTrackingNotification) { [weak self, routingManager, volumeKeys] in
            self?.loginItem.refresh()
            volumeKeys.refresh()
            routingManager.refreshPermission()
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ handler: @escaping @MainActor () -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { handler() }
        }
        observers.append((center, token))
    }

    /// Polls only while the permission is missing; once granted, a revocation is picked up when
    /// the menu opens or routes are reconciled.
    private func updatePermissionPolling(_ status: AudioCapturePermissionStatus) {
        if status == .authorized {
            permissionTimer?.invalidate()
            permissionTimer = nil
        } else if permissionTimer == nil {
            permissionTimer = Timer.scheduledTimer(withTimeInterval: Self.permissionPollInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.routingManager?.refreshPermission() }
            }
        }
    }
}
