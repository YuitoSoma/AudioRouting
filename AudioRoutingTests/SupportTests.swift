import CoreAudio
import XCTest
@testable import AudioRouting

@MainActor
final class SupportTests: XCTestCase {
    // MARK: Debouncer

    func testDebouncerWithoutSchedulerRunsEveryTime() {
        var runs = 0
        let debouncer = Debouncer(delay: 1, scheduler: nil) { runs += 1 }
        debouncer.trigger(); debouncer.trigger()
        XCTAssertEqual(runs, 2)
    }

    func testDebouncerRunsOnceAtMostDelayAfterFirstTrigger() {
        let scheduler = ManualScheduler()
        var runs = 0
        let debouncer = Debouncer(delay: 0.5, scheduler: scheduler) { runs += 1 }

        debouncer.trigger()
        scheduler.advance(by: 0.25)
        debouncer.trigger()
        scheduler.advance(by: 0.25)
        XCTAssertEqual(runs, 1)

        debouncer.trigger()
        debouncer.cancel()
        scheduler.advance(by: 1)
        XCTAssertEqual(runs, 1)
    }

    // MARK: RetryingObservation (listener registration)

    func testListenerRegistrationIsRetriedUntilItSucceeds() {
        let scheduler = ManualScheduler()
        var attempts = 0
        var removed = 0
        let observation = RetryingObservation.start(scheduler: scheduler, delays: [1, 2, 5]) {
            attempts += 1
            return attempts < 3 ? nil : AudioObservation { removed += 1 }
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(scheduler.pendingDelays, [1])

        scheduler.advance(by: 1)
        XCTAssertEqual(attempts, 2)
        scheduler.advance(by: 2)
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(scheduler.pendingCount, 0)

        observation.invalidate()
        XCTAssertEqual(removed, 1)
    }

    func testListenerRegistrationGivesUpAndCanBeCancelled() {
        let scheduler = ManualScheduler()
        var attempts = 0
        var gaveUp = false
        let observation = RetryingObservation.start(scheduler: scheduler, delays: [1], onGiveUp: { gaveUp = true }) {
            attempts += 1
            return nil
        }
        scheduler.advance(by: 10)
        withExtendedLifetime(observation) {}
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(gaveUp)

        var later = 0
        let cancelled = RetryingObservation.start(scheduler: scheduler, delays: [1]) { later += 1; return nil }
        cancelled.invalidate()
        scheduler.advance(by: 10)
        XCTAssertEqual(later, 1, "no retry after invalidate")
    }

    // MARK: CoreAudioError

    func testStatusIsShownAsFourCharacterCode() {
        let error = CoreAudioError(status: kAudioDevicePermissionsError, operation: "AudioDeviceStart")
        XCTAssertEqual(error.description, "AudioDeviceStart failed (OSStatus 560492391 '!hog')")
        XCTAssertEqual(error.userMessage, "他のアプリがデバイスを独占しています（OSStatus 560492391 '!hog'）")
    }

    func testUnknownStatusKeepsNumberAndOperation() {
        let error = CoreAudioError(status: -50, operation: "AudioHardwareCreateProcessTap")
        XCTAssertEqual(error.description, "AudioHardwareCreateProcessTap failed (OSStatus -50)")
        XCTAssertEqual(error.userMessage, "Core Audio のエラー（AudioHardwareCreateProcessTap: OSStatus -50）")
        XCTAssertEqual(CoreAudioError(status: kAudioHardwareBadDeviceError, operation: "x").userMessage,
                       "デバイスが見つかりません（外れた可能性があります）（OSStatus 560227702 '!dev'）")
    }

    // MARK: ObjectInfoCache

    func testObjectInfoIsReadOncePerObject() {
        var cache = ObjectInfoCache<String>()
        var reads = 0
        let read = { (id: UInt32) -> String? in reads += 1; return "object \(id)" }
        XCTAssertEqual(cache.value(for: 7) { read(7) }, "object 7")
        XCTAssertEqual(cache.value(for: 7) { read(7) }, "object 7")
        XCTAssertEqual(reads, 1, "the second time comes from the cache")
    }

    func testFailedReadIsTriedAgain() {
        var cache = ObjectInfoCache<String>()
        XCTAssertNil(cache.value(for: 3) { nil })
        XCTAssertEqual(cache.value(for: 3) { "late" }, "late", "an object that could not be read yet is asked again")
        XCTAssertEqual(cache.value(for: 4, keep: { !$0.isEmpty }) { "" }, "")
        XCTAssertEqual(cache.value(for: 4, keep: { !$0.isEmpty }) { "known" }, "known", "a value turned down is not kept")
        XCTAssertEqual(cache.value(for: 4) { "other" }, "known")
    }

    func testObjectsNoLongerListedAreForgotten() {
        var cache = ObjectInfoCache<String>()
        _ = cache.value(for: 1) { "a" }
        _ = cache.value(for: 2) { "b" }
        cache.retain([2, 5])
        XCTAssertEqual(cache.count, 1)
        XCTAssertEqual(cache.value(for: 1) { "new" }, "new", "a forgotten object is read again")
        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
    }

    // MARK: AppModel

    func testAppModelDoesNotRouteWhileHostingTests() {
        XCTAssertTrue(AppModel.isHostingUnitTests)
        let model = AppModel()
        XCTAssertNil(model.routingManager, "no routes from saved settings, no monitors in the test host or self-test")
    }
}
