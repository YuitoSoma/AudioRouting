import Foundation

/// A pending delayed action. Cancelling is safe more than once and after it ran.
final class ScheduledTask {
    private var onCancel: (() -> Void)?

    init(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
    }

    func cancel() {
        onCancel?()
        onCancel = nil
    }
}

/// Time and delayed work on the main actor, behind a protocol so retries, debouncing and
/// back-off can be tested without waiting.
@MainActor
protocol Scheduler: AnyObject {
    /// Monotonic seconds (not wall-clock time).
    var now: TimeInterval { get }
    @discardableResult
    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor @Sendable () -> Void) -> ScheduledTask
}

/// The real scheduler: the main dispatch queue and the system uptime clock.
@MainActor
final class MainQueueScheduler: Scheduler {
    static let shared = MainQueueScheduler()

    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    @discardableResult
    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor @Sendable () -> Void) -> ScheduledTask {
        let item = DispatchWorkItem {
            MainActor.assumeIsolated { action() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: item)
        return ScheduledTask { item.cancel() }
    }
}

/// Coalesces bursts of triggers into one call of `action`, at most `delay` after the first trigger.
/// Without a scheduler, `action` runs synchronously on every trigger.
@MainActor
final class Debouncer {
    private let delay: TimeInterval
    private let scheduler: Scheduler?
    private let action: @MainActor () -> Void
    private var pending: ScheduledTask?

    init(delay: TimeInterval, scheduler: Scheduler?, action: @escaping @MainActor () -> Void) {
        self.delay = delay
        self.scheduler = scheduler
        self.action = action
    }

    var isPending: Bool { pending != nil }

    func trigger() {
        guard let scheduler else {
            action()
            return
        }
        guard pending == nil else { return }
        pending = scheduler.schedule(after: delay) { [weak self] in
            self?.pending = nil
            self?.action()
        }
    }

    /// Runs a pending action now (if any) instead of waiting for the delay.
    func flush() {
        guard pending != nil else { return }
        pending?.cancel()
        pending = nil
        action()
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }
}

/// Values read once per Core Audio object and kept while the object is listed. A read that
/// fails, or whose result `keep` turns down, is not kept, so it is tried again next time.
struct ObjectInfoCache<Info> {
    private var values: [UInt32: Info] = [:]

    var count: Int { values.count }

    mutating func value(for id: UInt32, keep: (Info) -> Bool = { _ in true }, read: () -> Info?) -> Info? {
        if let cached = values[id] { return cached }
        guard let info = read() else { return nil }
        if keep(info) { values[id] = info }
        return info
    }

    /// Forgets the objects that are no longer listed.
    mutating func retain(_ ids: [UInt32]) {
        let listed = Set(ids)
        values = values.filter { listed.contains($0.key) }
    }

    mutating func removeAll() {
        values.removeAll()
    }
}
