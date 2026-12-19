import AppKit
import SwiftUI

/// Shows the software volume for a moment after a volume key press, as macOS does for its own.
@MainActor
final class VolumeOverlay {
    static let visibleTime: TimeInterval = 1.2

    private var panel: NSPanel?
    private var hideTask: ScheduledTask?
    private let scheduler: Scheduler

    init(scheduler: Scheduler) {
        self.scheduler = scheduler
    }

    func show(volume: Int, muted: Bool) {
        let panel = panel ?? makePanel()
        self.panel = panel
        let view = NSHostingView(rootView: VolumeOverlayView(volume: volume, muted: muted))
        panel.contentView = view
        panel.setContentSize(view.fittingSize)
        // The screen with the pointer: the one being looked at.
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main {
            let area = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.maxY - panel.frame.height - 24))
        }
        panel.orderFrontRegardless()
        hideTask?.cancel()
        hideTask = scheduler.schedule(after: Self.visibleTime) { [weak self] in self?.panel?.orderOut(nil) }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        return panel
    }
}

struct VolumeOverlayView: View {
    let volume: Int
    let muted: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: muted || volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .frame(width: 24)
            ProgressView(value: Double(muted ? 0 : volume), total: 100)
                .frame(width: 160)
            Text(muted ? "消音" : "\(volume)%")
                .monospacedDigit()
                .frame(width: 44, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: Capsule())
        .fixedSize()
    }
}
