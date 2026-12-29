import XCTest

/// Headless tests for what the Brightness Control row shows. `BrightnessControlRoute`
/// compiles directly into this test target, so no `@testable import Crisp` is needed.
final class BrightnessControlRouteTests: XCTestCase {
    private func row(
        choseSoftware: Bool = false, ddcOff: Bool = false, hdr: Bool = false, ddcAvailable: Bool?,
        ddcReachable: Bool = false
    ) -> BrightnessControlRoute.Row {
        BrightnessControlRoute.row(
            choseSoftware: choseSoftware, ddcOff: ddcOff, hdr: hdr, ddcAvailable: ddcAvailable,
            ddcReachable: ddcReachable
        )
    }

    /// Right after launch: the channel is known, no write has settled DDC yet.
    func testMonitorWithChannelShowsHardwareBeforeTheFirstWrite() {
        XCTAssertEqual(row(ddcAvailable: nil, ddcReachable: true),
                       .init(visible: true, shown: .hardware, hardwareSelectable: true, fallback: false))
    }

    func testWorkingMonitorShowsHardware() {
        XCTAssertEqual(row(ddcAvailable: true, ddcReachable: true),
                       .init(visible: true, shown: .hardware, hardwareSelectable: true, fallback: false))
    }

    func testUserChoiceShowsSoftwareAlsoBeforeDDCIsKnown() {
        XCTAssertEqual(row(choseSoftware: true, ddcAvailable: nil),
                       .init(visible: true, shown: .software, hardwareSelectable: true, fallback: false))
    }

    /// Three failed writes after DDC worked: the row stays, so Hardware can be tried again.
    func testMonitorThatLostDDCShowsSoftware() {
        XCTAssertEqual(row(ddcAvailable: false, ddcReachable: true),
                       .init(visible: true, shown: .software, hardwareSelectable: true, fallback: true))
    }

    /// The panel's line is only for a monitor that took a write and then stopped answering.
    func testOnlyAMonitorThatAnsweredHasLostHardware() {
        func lost(choseSoftware: Bool = false, hdr: Bool = false, ddcAvailable: Bool?, answered: Bool) -> Bool {
            BrightnessControlRoute.row(choseSoftware: choseSoftware, hdr: hdr, ddcAvailable: ddcAvailable,
                                       ddcReachable: true, ddcAnswered: answered).lostHardware
        }
        XCTAssertTrue(lost(ddcAvailable: false, answered: true))
        XCTAssertFalse(lost(ddcAvailable: false, answered: false), "a channel that never took a write")
        XCTAssertFalse(lost(ddcAvailable: nil, answered: true), "Hardware chosen again, no failure yet")
        XCTAssertFalse(lost(choseSoftware: true, ddcAvailable: false, answered: true), "kept in software by choice")
        XCTAssertFalse(lost(hdr: true, ddcAvailable: false, answered: true))
    }

    /// Saved by a click on Software during a fallback: no longer a fallback.
    func testSavedChoiceIsNotAFallback() {
        XCTAssertFalse(row(choseSoftware: true, ddcAvailable: false, ddcReachable: true).fallback)
    }

    func testMonitorWithoutDDCGetsNoRow() {
        XCTAssertFalse(row(ddcAvailable: false).visible)
        XCTAssertFalse(row(ddcAvailable: nil).visible)
    }

    func testHDRShowsSoftwareAndLocksHardware() {
        XCTAssertEqual(row(hdr: true, ddcAvailable: true, ddcReachable: true),
                       .init(visible: true, shown: .software, hardwareSelectable: false, fallback: false))
    }

    /// DDC turned off for the display (#346): software is the only route, so no row,
    /// even on a monitor that answered DDC before.
    func testDDCOffHidesRowOnSoftware() {
        XCTAssertEqual(row(ddcOff: true, ddcAvailable: true, ddcReachable: true),
                       .init(visible: false, shown: .software, hardwareSelectable: false, fallback: false))
    }

    // MARK: - Wake / connect DDC recovery

    private func shouldRetry(
        brightness: Double = 70,
        forcedSoftware: Bool = false,
        hdr: Bool = false,
        ddcAvailable: Bool? = false,
        latchedWhileSettling: Bool = true,
        softwareFactor: Double? = nil
    ) -> Bool {
        BrightnessControlRoute.shouldRetryDDC(
            brightness: brightness,
            gammaBlendThreshold: CombinedBrightnessMath.externalGammaBlendThreshold,
            forcedSoftware: forcedSoftware,
            hdr: hdr,
            ddcAvailable: ddcAvailable,
            latchedWhileSettling: latchedWhileSettling,
            softwareFactor: softwareFactor
        )
    }

    func testFallbackLatchRetriesDDC() {
        XCTAssertTrue(shouldRetry(brightness: 70, ddcAvailable: false, softwareFactor: 0.7))
        XCTAssertTrue(shouldRetry(brightness: 10, ddcAvailable: false, softwareFactor: 0.1))
    }

    /// A channel that died mid-session: a write to it can hang for seconds during a wake.
    func testMidSessionFallbackDoesNotRetryDDC() {
        XCTAssertFalse(shouldRetry(ddcAvailable: false, latchedWhileSettling: false, softwareFactor: 0.7))
        XCTAssertFalse(shouldRetry(ddcAvailable: nil, latchedWhileSettling: false, softwareFactor: 0.7))
    }

    func testLeftoverSoftwareDimAboveBlendThresholdRetriesDDC() {
        XCTAssertTrue(shouldRetry(brightness: 66, ddcAvailable: true, latchedWhileSettling: false, softwareFactor: 0.83))
        XCTAssertTrue(shouldRetry(brightness: 66, ddcAvailable: nil, softwareFactor: 0.83),
                      "the wake's refresh cleared the fallback, its dim is still there")
    }

    func testHealthyDDCAndLowBrightnessBlendDoNotRetry() {
        XCTAssertFalse(shouldRetry(brightness: 66, ddcAvailable: true, softwareFactor: 1.0))
        XCTAssertFalse(shouldRetry(brightness: 66, ddcAvailable: true, softwareFactor: nil))
        XCTAssertFalse(shouldRetry(brightness: 10, ddcAvailable: true, softwareFactor: 0.66))
    }

    func testForcedSoftwareHDRAndBoostNeverRetryDDC() {
        XCTAssertFalse(shouldRetry(brightness: 70, forcedSoftware: true, ddcAvailable: false, softwareFactor: 0.7))
        XCTAssertFalse(shouldRetry(brightness: 70, hdr: true, ddcAvailable: false, softwareFactor: 0.7))
        XCTAssertFalse(shouldRetry(brightness: 130, ddcAvailable: false, softwareFactor: 0.8))
    }
}
