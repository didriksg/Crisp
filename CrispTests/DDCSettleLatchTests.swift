import XCTest

final class DDCSettleLatchTests: XCTestCase {
    private let wake = DispatchTime(uptimeNanoseconds: 1_000_000_000_000)

    func testFallbackRightAfterAWakeOrConnectionMayRetry() {
        var latch = DDCSettleLatch()
        latch.woke(5, at: wake)
        latch.writeFailed(5, latched: true, timedOut: false, at: wake + 1.4)
        latch.connected(6, at: wake)
        latch.writeFailed(6, latched: true, timedOut: false, at: wake + 1.4)

        XCTAssertTrue(latch.mayRetry(5))
        XCTAssertTrue(latch.mayRetry(6))
        XCTAssertFalse(latch.mayRetry(7))
    }

    func testFallbackMidSessionStaysLatched() {
        var latch = DDCSettleLatch()
        latch.writeFailed(5, latched: true, timedOut: false, at: wake)
        XCTAssertFalse(latch.mayRetry(5), "no wake or connection seen")

        latch.woke(5, at: wake)
        latch.writeFailed(5, latched: true, timedOut: false, at: wake + DDCSettleLatch.window)
        XCTAssertFalse(latch.mayRetry(5))
    }

    func testFallbackFromBeforeTheWakeStaysLatched() {
        var latch = DDCSettleLatch()
        latch.woke(5, at: wake)
        latch.writeFailed(5, latched: true, timedOut: false, at: wake + 1)
        latch.woke(5, at: wake + 3600)
        XCTAssertFalse(latch.mayRetry(5))
    }

    /// The first pass can still fail while the link trains; the next one must get its turn.
    func testFailedRetryLeavesTheNextPassItsTurn() {
        var latch = DDCSettleLatch()
        latch.woke(5, at: wake)
        latch.writeFailed(5, latched: true, timedOut: false, at: wake + 0.6)
        latch.writeFailed(5, latched: false, timedOut: false, at: wake + 2.8)
        XCTAssertTrue(latch.mayRetry(5))
    }

    func testOneTimeoutEndsTheRetries() {
        var latch = DDCSettleLatch()
        latch.woke(5, at: wake)
        latch.writeFailed(5, latched: true, timedOut: false, at: wake + 0.6)
        latch.writeFailed(5, latched: false, timedOut: true, at: wake + 9)
        XCTAssertFalse(latch.mayRetry(5))

        latch.woke(5, at: wake)
        latch.writeFailed(5, latched: true, timedOut: true, at: wake + 4)
        XCTAssertFalse(latch.mayRetry(5), "a deaf channel that latched inside the window")
    }

    /// The refresh 2 s after a wake can find the channel moved, which clears the fallback itself.
    func testChannelChangeDuringTheWakeKeepsTheRetry() {
        var latch = DDCSettleLatch()
        latch.woke(5, at: wake)
        latch.writeFailed(5, latched: true, timedOut: false, at: wake + 0.6)
        latch.connected(5, at: wake + 2)
        XCTAssertTrue(latch.mayRetry(5))

        latch.removed(5)
        XCTAssertFalse(latch.mayRetry(5), "the ID may front another monitor next")
    }

    /// Brightness Control: Hardware clears the fallback, so the same session can latch again.
    func testLaterFallbackReplacesTheWakesOwn() {
        var latch = DDCSettleLatch()
        latch.woke(5, at: wake)
        latch.writeFailed(5, latched: true, timedOut: false, at: wake + 0.6)
        latch.writeFailed(5, latched: true, timedOut: false, at: wake + 600)
        XCTAssertFalse(latch.mayRetry(5))
    }
}
