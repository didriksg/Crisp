import XCTest

final class SliderMagnetTests: XCTestCase {
    func testHoldsNearAStopAndFollowsBetween() {
        XCTAssertEqual(SliderMagnet.value(2.8, pull: 0.3), 3)
        XCTAssertEqual(SliderMagnet.value(3.25, pull: 0.3), 3)
        XCTAssertEqual(SliderMagnet.value(2.6, pull: 0.3), 2.6)
        XCTAssertEqual(SliderMagnet.value(2.5, pull: 0.3), 2.5)
    }
}
