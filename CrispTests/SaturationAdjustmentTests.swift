import XCTest

final class SaturationAdjustmentTests: XCTestCase {
    func testOldAdjustmentWithoutSaturationRetainsItsValues() throws {
        let data = Data(#"{"contrast":25,"gammaVal":-10,"isPaused":true}"#.utf8)
        let adjustment = try JSONDecoder().decode(GammaAdjustment.self, from: data)
        XCTAssertEqual(adjustment.saturation, 0)
        XCTAssertEqual(adjustment.contrast, 25)
        XCTAssertEqual(adjustment.gammaVal, -10)
        XCTAssertTrue(adjustment.isPaused)
        XCTAssertEqual(adjustment.quantizationLevels, 256)
    }

    func testSaturationRoundTripAndNeutralReset() throws {
        let adjustment = GammaAdjustment(saturation: 35)
        XCTAssertFalse(adjustment.isNeutral)
        let decoded = try JSONDecoder().decode(GammaAdjustment.self, from: JSONEncoder().encode(adjustment))
        XCTAssertEqual(decoded, adjustment)
        XCTAssertTrue(GammaAdjustment().isNeutral)
    }

    func testPresetSaturationInterpolation() {
        let target = GammaAdjustment(saturation: -100)
        XCTAssertEqual(GammaAdjustment().interpolated(to: target, fraction: 0.5).saturation, -50)
        XCTAssertEqual(GammaAdjustment().interpolated(to: target, fraction: 1), target)
    }
}
