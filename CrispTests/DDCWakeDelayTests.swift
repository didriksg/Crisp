import XCTest

final class DDCWakeDelayTests: XCTestCase {
    func testDisabledByDefaultAndForInvalidValues() {
        for seconds in [0.0, -1, .infinity, .nan] {
            var delay = DDCWakeDelay(seconds: seconds)
            delay.willSleep()
            XCTAssertNil(delay.didWake())
            XCTAssertFalse(delay.isDeferring)
            XCTAssertFalse(delay.deferInput(.current, for: "A"))
            XCTAssertEqual(delay.generation, 0)
        }
        XCTAssertEqual(DDCWakeDelay(seconds: 0.5).seconds, 0.5)
        XCTAssertEqual(DDCWakeDelay(seconds: 500).seconds, 60)
    }

    func testOnlyLastWakeCanReleaseTheProbes() throws {
        var delay = DDCWakeDelay(seconds: 5)
        XCTAssertFalse(delay.isDeferring)
        delay.willSleep()
        XCTAssertTrue(delay.isDeferring)
        // A display comes back before the pair of notifications, then the panel opens.
        XCTAssertTrue(delay.deferInput(.current, for: "A"))
        let system = try XCTUnwrap(delay.didWake())
        XCTAssertTrue(delay.deferInput(.current, for: "A"))
        let screens = try XCTUnwrap(delay.didWake())
        XCTAssertTrue(delay.deferInput(.capabilities, for: "B"))
        XCTAssertFalse(delay.beginRecovery(system, displays: ["A"]))
        XCTAssertTrue(delay.isDeferring)
        XCTAssertTrue(delay.beginRecovery(screens, displays: ["A", "B"]))
        XCTAssertFalse(delay.beginRecovery(screens, displays: ["A", "B"]))
        XCTAssertFalse(delay.isDeferring)
        XCTAssertEqual(delay.finish(screens, for: "A"), [.current])
        XCTAssertNil(delay.finish(screens, for: "A"))
        XCTAssertFalse(delay.holdsReads(for: "A"))
        XCTAssertTrue(delay.holdsReads(for: "B"))
        XCTAssertTrue(delay.deferInput(.current, for: "B"))
        XCTAssertEqual(delay.finish(screens, for: "B"), [.capabilities, .current])
        XCTAssertFalse(delay.deferInput(.current, for: "B"))
    }

    func testResleepCancelsOldWakeAndForgetsOldInputRequests() throws {
        var delay = DDCWakeDelay(seconds: 5)
        let beforeSleep = delay.generation
        let first = try XCTUnwrap(delay.didWake())
        XCTAssertNotEqual(first, beforeSleep)
        XCTAssertTrue(delay.deferInput(.current, for: "old"))
        delay.willSleep()
        XCTAssertFalse(delay.beginRecovery(first, displays: ["old"]))
        XCTAssertTrue(delay.isDeferring)
        let next = try XCTUnwrap(delay.didWake())
        XCTAssertTrue(delay.beginRecovery(next, displays: ["old"]))
        XCTAssertNil(delay.finish(first, for: "old"))
        XCTAssertEqual(delay.finish(next, for: "old"), [])
        XCTAssertFalse(delay.isDeferring)
    }

    func testRecoveryUsesDisplaysPresentAtTheDeadline() throws {
        var delay = DDCWakeDelay(seconds: 5)
        let wake = try XCTUnwrap(delay.didWake())
        XCTAssertTrue(delay.deferInput(.current, for: "unplugged"))
        XCTAssertTrue(delay.beginRecovery(wake, displays: ["late"]))
        XCTAssertFalse(delay.holdsReads(for: "unplugged"))
        XCTAssertNil(delay.finish(wake, for: "unplugged"))
        XCTAssertTrue(delay.holdsReads(for: "late"))
        XCTAssertEqual(delay.finish(wake, for: "late"), [])
    }

    func testOnlyFailedControlsAreRetried() {
        var recovery = DDCWakeDelay.Recovery()
        recovery.record(.failed, for: .brightness)
        recovery.record(.answered, for: .volume)
        XCTAssertEqual(recovery.pending, [.brightness])
        recovery.record(.answered, for: .brightness)
        XCTAssertTrue(recovery.pending.isEmpty)
        XCTAssertTrue(recovery.canReadInput)
    }

    func testTwoSilentControlsExhaustSixAttemptsOnlyOnLastPass() {
        var recovery = DDCWakeDelay.Recovery()
        var attempts: [Int] = []
        for offset in DDCWakeDelay.Recovery.offsets {
            for control in recovery.pending {
                attempts.append(offset)
                recovery.record(.failed, for: control)
            }
            XCTAssertFalse(recovery.canReadInput)
        }
        XCTAssertEqual(attempts, [0, 0, 3, 3, 9, 9])
    }

    func testInputStillWorksWhenBothSliderProbesAreDisabled() {
        var recovery = DDCWakeDelay.Recovery()
        recovery.record(.skipped, for: .volume)
        recovery.record(.skipped, for: .brightness)
        XCTAssertTrue(recovery.pending.isEmpty)
        XCTAssertTrue(recovery.canReadInput)
    }
}
