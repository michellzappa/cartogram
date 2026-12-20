import XCTest

/// The pacing engine of `iOS/RatingPrompt.swift`. The tests use an injected clock and a fake OS request.
final class RatingPromptTests: XCTestCase {
    private let day: TimeInterval = 86_400
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    private func makeController(
        store: InMemoryRatingPromptStore = InMemoryRatingPromptStore(),
        config: RatingPromptConfig = RatingPromptConfig(settleDelay: 0),
        suppressed: Bool = false,
        counter: Counter
    ) -> RatingPromptController {
        RatingPromptController(
            store: store,
            config: config,
            isSuppressed: { suppressed },
            requestHandler: { counter.increment() }
        )
    }

    /// Four events on two days. The fifth event, three days after launch, passes pacing.
    private func warmUp(_ controller: RatingPromptController) {
        controller.noteLaunch(now: start)
        for offset in [0.1, 0.2, 1.1, 1.2] {
            controller.recordSatisfaction(now: start.addingTimeInterval(offset * day))
        }
    }

    func testFirstOpenNeverAsks() {
        let counter = Counter()
        let controller = makeController(counter: counter)
        controller.noteLaunch(now: start)
        XCTAssertFalse(controller.recordSatisfaction(now: start))
        XCTAssertEqual(counter.count, 0)
    }

    func testAsksAfterInstallDaysEventsAndActiveDays() {
        let counter = Counter()
        let controller = makeController(counter: counter)
        warmUp(controller)
        XCTAssertEqual(counter.count, 0)
        XCTAssertTrue(controller.recordSatisfaction(now: start.addingTimeInterval(3.1 * day)))
        XCTAssertEqual(counter.count, 1)
    }

    func testTooFewEventsNeverAsks() {
        let counter = Counter()
        let controller = makeController(counter: counter)
        controller.noteLaunch(now: start)
        controller.recordSatisfaction(now: start.addingTimeInterval(1 * day))
        XCTAssertFalse(controller.recordSatisfaction(now: start.addingTimeInterval(4 * day)))
        XCTAssertEqual(counter.count, 0)
    }

    func testOneActiveDayNeverAsks() {
        let counter = Counter()
        let controller = makeController(
            config: RatingPromptConfig(minInstallDays: 0, minEvents: 2, minActiveDays: 2, settleDelay: 0),
            counter: counter
        )
        controller.noteLaunch(now: start)
        controller.recordSatisfaction(now: start)
        XCTAssertFalse(controller.recordSatisfaction(now: start.addingTimeInterval(60)))
        XCTAssertEqual(counter.count, 0)
    }

    func testCooldownBlocksSecondAsk() {
        let counter = Counter()
        let controller = makeController(counter: counter)
        warmUp(controller)
        XCTAssertTrue(controller.recordSatisfaction(now: start.addingTimeInterval(3.1 * day)))
        XCTAssertFalse(controller.recordSatisfaction(now: start.addingTimeInterval(30 * day)))
        XCTAssertTrue(controller.recordSatisfaction(now: start.addingTimeInterval(64 * day)))
        XCTAssertEqual(counter.count, 2)
    }

    func testRecentErrorBlocksAsk() {
        let counter = Counter()
        let controller = makeController(counter: counter)
        warmUp(controller)
        let now = start.addingTimeInterval(3.1 * day)
        controller.recordError(now: now.addingTimeInterval(-3_600))
        XCTAssertFalse(controller.recordSatisfaction(now: now))
        XCTAssertTrue(controller.recordSatisfaction(now: now.addingTimeInterval(24 * 3_600)))
        XCTAssertEqual(counter.count, 1)
    }

    func testSuppressedNeverAsksButCountsEvents() {
        let counter = Counter()
        let store = InMemoryRatingPromptStore()
        let controller = makeController(store: store, suppressed: true, counter: counter)
        warmUp(controller)
        XCTAssertFalse(controller.recordSatisfaction(now: start.addingTimeInterval(3.1 * day)))
        XCTAssertEqual(counter.count, 0)
        XCTAssertEqual(store.eventCount, 5)
    }

    func testSettleDelayWaitsThenAsks() async throws {
        let counter = Counter()
        let controller = makeController(config: RatingPromptConfig(settleDelay: 0.2), counter: counter)
        warmUp(controller)
        XCTAssertTrue(controller.recordSatisfaction(now: start.addingTimeInterval(3.1 * day)))
        XCTAssertEqual(counter.count, 0)
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(counter.count, 1)
    }

    func testCancelPendingDropsTheRequest() async throws {
        let counter = Counter()
        let controller = makeController(config: RatingPromptConfig(settleDelay: 0.2), counter: counter)
        warmUp(controller)
        XCTAssertTrue(controller.recordSatisfaction(now: start.addingTimeInterval(3.1 * day)))
        controller.cancelPending()
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(counter.count, 0)
    }

    func testErrorDuringSettleDelayDropsTheRequest() async throws {
        let counter = Counter()
        let controller = makeController(config: RatingPromptConfig(settleDelay: 0.2), counter: counter)
        warmUp(controller)
        XCTAssertTrue(controller.recordSatisfaction(now: start.addingTimeInterval(3.1 * day)))
        controller.recordError(now: start.addingTimeInterval(3.1 * day))
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(counter.count, 0)
    }

    func testAppInstanceIsSuppressedUnderXCTest() {
        XCTAssertTrue(RatingPrompt.isSuppressed)
    }
}
