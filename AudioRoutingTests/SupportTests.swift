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

    // MARK: AppModel

    func testAppModelDoesNotRouteWhileHostingTests() {
        XCTAssertTrue(AppModel.isHostingUnitTests)
        let model = AppModel()
        XCTAssertNil(model.routingManager, "no routes from saved settings, no monitors in the test host or self-test")
    }
}
