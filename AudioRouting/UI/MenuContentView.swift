import SwiftUI

struct MenuContentView: View {
    let router: RoutingManager
    let loginItem: LoginItemController
    let volumeKeys: VolumeKeyController

    private static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!
    private static let audioCaptureSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"
    )!

    var body: some View {
        if router.permissionStatus != .authorized {
            permissionSection
            Divider()
        }

        let apps = listedApps
        Section("音を出しているアプリ") {
            if apps.isEmpty {
                Text("音を出しているアプリはありません")
            } else {
                ForEach(apps) { app in
                    appMenu(app)
                }
            }
        }

        Divider()

        softwareVolumeMenu

        volumeKeySection

        savedSettingsMenu

        loginItemSection

        Divider()

        Button("AudioRouting を終了") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    /// Apps playing now, plus running apps that have a saved route or volume.
    private var listedApps: [AudioApp] {
        router.processMonitor.apps.filter {
            $0.isPlaying || router.selectedDeviceUID(for: $0.bundleID) != nil || router.appVolume(for: $0.bundleID).isNeeded
        }
    }

    /// Device menu labels, with same-named devices told apart.
    private var deviceLabels: [String: String] {
        AudioOutputDevice.displayNames(router.deviceMonitor.devices)
    }

    @ViewBuilder
    private var permissionSection: some View {
        Text("アプリ別の出力切り替えには「システム音声の録音」の許可が必要です")
        if router.permissionStatus == .denied {
            Button("システム設定で許可する…") {
                NSWorkspace.shared.open(Self.audioCaptureSettingsURL)
            }
        } else {
            Button("アクセスを許可…") {
                router.requestPermission()
            }
        }
    }

    /// Mac-wide software volume, for outputs without a volume control (HDMI, capture devices).
    @ViewBuilder
    private var softwareVolumeMenu: some View {
        let level = Binding<Int>(
            get: { router.softwareVolume },
            set: { router.setSoftwareVolume($0, muted: false) }
        )
        let title = router.softwareMuted ? "Mac 全体の音量（ソフトウェア）: 消音" : "Mac 全体の音量（ソフトウェア）: \(router.softwareVolume)%"
        Menu(title) {
            switch router.softwareVolumeState {
            case .failed(let message):
                Text("音量を変えられませんでした: \(message)")
                Divider()
            case .needsPermission:
                Text("「システム音声の録音」の許可が必要です")
                Divider()
            case .noDevice:
                Text("既定の出力デバイスがありません")
                Divider()
            case .off, .on:
                EmptyView()
            }
            Text("HDMI など音量を変えられない出力用。100% のときは何もしません")
            Toggle("消音", isOn: Binding(
                get: { router.softwareMuted },
                set: { router.setSoftwareVolume(muted: $0) }
            ))
            Picker("音量", selection: level) {
                ForEach(Self.volumeSteps(including: router.softwareVolume), id: \.self) { step in
                    Text("\(step)%").tag(step)
                }
            }
            .pickerStyle(.inline)
        }
    }

    /// The keyboard's volume keys, for a default output whose volume macOS cannot change.
    @ViewBuilder
    private var volumeKeySection: some View {
        Toggle("音量キーで Mac 全体の音量を変える", isOn: Binding(
            get: { volumeKeys.isEnabled },
            set: { volumeKeys.setEnabled($0) }
        ))
        if volumeKeys.needsPermission {
            Button("音量キーに必要な「アクセシビリティ」を許可する…") {
                NSWorkspace.shared.open(Self.accessibilitySettingsURL)
            }
        }
    }

    /// 100, 90, ... 0, plus the current value when it is set to something in between (remotely).
    static func volumeSteps(including current: Int) -> [Int] {
        Array(Set(Array(stride(from: 100, through: 0, by: -10)) + [current])).sorted(by: >)
    }

    /// Every saved route, including apps that are not running, with a way to delete each.
    @ViewBuilder
    private var savedSettingsMenu: some View {
        let saved = SavedRouteList.entries(
            settings: router.settings, appName: { Self.appName(bundleID: $0) }, deviceName: { router.deviceName(uid: $0) }
        )
        Menu("保存済みの設定（\(saved.count)）") {
            if saved.isEmpty {
                Text("保存済みの設定はありません")
            } else {
                ForEach(saved) { entry in
                    Menu(entry.title) {
                        Button("この設定を削除（既定の出力・音量 100% に戻す）") {
                            router.removeSettings(app: entry.bundleID)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var loginItemSection: some View {
        Toggle("ログイン時に起動", isOn: Binding(
            get: { loginItem.isOn },
            set: { loginItem.setEnabled($0) }
        ))
        if loginItem.status == .requiresApproval {
            Button("ログイン項目をシステム設定で許可…") {
                loginItem.openSystemSettings()
            }
        }
        if let error = loginItem.lastError {
            Text("ログイン時の起動を変更できませんでした: \(error)")
        }
    }

    private func appMenu(_ app: AudioApp) -> some View {
        let selection = Binding<String?>(
            get: { router.selectedDeviceUID(for: app.bundleID) },
            set: { router.setOutput(app: app.bundleID, deviceUID: $0) }
        )
        let labels = deviceLabels
        return Menu(menuTitle(app)) {
            if let failure = router.failure(for: app.bundleID) {
                // A route to a device other than the chosen one exists only for the volume.
                let isVolumeOnly = failure.route.deviceUID != selection.wrappedValue
                Text("\(isVolumeOnly ? "音量を変えられませんでした" : "切り替えに失敗しました"): \(failure.message)")
                Text(failure.willRetry ? "しばらくして自動で再試行します" : "出力先か音量を選び直すと再試行します")
                Divider()
            }
            Picker("出力先", selection: selection) {
                Text("既定の出力").tag(String?.none)
                ForEach(router.deviceMonitor.devices) { device in
                    Text(labels[device.uid] ?? device.name).tag(String?.some(device.uid))
                }
                if let uid = selection.wrappedValue, router.deviceMonitor.device(uid: uid) == nil {
                    Text("\(router.deviceName(uid: uid))（未接続）").tag(String?.some(uid))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            appVolumeMenu(app)
        }
    }

    private func appVolumeMenu(_ app: AudioApp) -> some View {
        let current = router.appVolume(for: app.bundleID)
        return Menu(current.label) {
            switch router.appVolumeProblem(for: app.bundleID) {
            case .needsPermission:
                Text("「システム音声の録音」の許可が必要です")
                Divider()
            case .noDevice:
                Text("既定の出力デバイスがありません")
                Divider()
            case .failed, nil:
                // A failure is shown in the app's own menu.
                EmptyView()
            }
            Toggle("消音", isOn: Binding(
                get: { router.appVolume(for: app.bundleID).muted },
                set: { router.setAppVolume(app: app.bundleID, muted: $0) }
            ))
            Picker("音量", selection: Binding<Int>(
                get: { router.appVolume(for: app.bundleID).volume },
                set: { router.setAppVolume(app: app.bundleID, $0, muted: false) }
            )) {
                ForEach(Self.volumeSteps(including: current.volume), id: \.self) { step in
                    Text("\(step)%").tag(step)
                }
            }
            .pickerStyle(.inline)
        }
    }

    private func menuTitle(_ app: AudioApp) -> String {
        let volume = router.appVolume(for: app.bundleID)
        guard volume.isNeeded else { return routeTitle(app) }
        let problem = router.appVolumeProblem(for: app.bundleID) == nil ? "" : "（未適用）"
        return "\(routeTitle(app)) · \(volume.label)\(problem)"
    }

    private func routeTitle(_ app: AudioApp) -> String {
        switch router.status(for: app.bundleID) {
        case .systemDefault:
            return app.name
        case .routed(let uid):
            return "\(app.name) → \(deviceLabel(uid))"
        case .deviceMissing(let uid):
            return "\(app.name) → \(deviceLabel(uid))（未接続・既定の出力で再生中）"
        case .displayBusy(let uid, let playing):
            return "\(app.name) → \(deviceLabel(uid))（同時に鳴らせないため \(deviceLabel(playing)) を優先中）"
        case .failed(let uid, _):
            let retrying = router.failure(for: app.bundleID)?.willRetry == true
            return "\(app.name) → \(deviceLabel(uid))（\(retrying ? "切り替えに失敗・再試行待ち" : "切り替えに失敗")）"
        case .needsPermission(let uid):
            return "\(app.name) → \(deviceLabel(uid))（許可待ち）"
        }
    }

    private func deviceLabel(_ uid: String) -> String {
        deviceLabels[uid] ?? router.deviceName(uid: uid)
    }

    /// The app's display name from its bundle, for apps that may not be running.
    private static func appName(bundleID: String) -> String {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           let name = running.localizedName {
            return name
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }
}

extension AppVolume {
    /// "音量 50%" or "消音".
    var label: String { muted ? "消音" : "音量 \(volume)%" }
}

/// The "saved settings" submenu's rows, sorted by app name.
enum SavedRouteList {
    struct Entry: Identifiable, Equatable {
        let bundleID: String
        let appName: String
        /// Nil when only a volume is saved (the app plays on the default output).
        let deviceName: String?
        var volume: AppVolume?
        var id: String { bundleID }

        var title: String {
            [deviceName.map { "\(appName) → \($0)" } ?? appName, volume?.label]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }

    @MainActor
    static func entries(
        settings: AppRoutingSettings,
        appName: (String) -> String,
        deviceName: (String) -> String
    ) -> [Entry] {
        Set(settings.routes.keys).union(settings.appVolumes.keys)
            .map {
                Entry(bundleID: $0, appName: appName($0), deviceName: settings.routes[$0].map(deviceName),
                      volume: settings.appVolumes[$0])
            }
            .sorted { $0.appName.localizedStandardCompare($1.appName) == .orderedAscending }
    }
}
