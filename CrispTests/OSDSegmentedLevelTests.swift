import XCTest

/// Cases measured on the macOS 27.2 HUD, see docs/osd-notes.md (macOS 27.2 capsule shape and content).
final class OSDSegmentedLevelTests: XCTestCase {
    func testSixteenSegmentsSpanTheBarWithOnePointGaps() {
        let last = OSDSegmentedLevel.segmentStart(15) + OSDSegmentedLevel.segmentWidth
        XCTAssertEqual(last, OSDSegmentedLevel.barLength, accuracy: 0.001)
        XCTAssertEqual(OSDSegmentedLevel.segmentWidth, 12.4375, accuracy: 0.001)
    }

    /// At 15.25 of 16 the HUD's last segment held 2.42 pt of fill: the level runs
    /// over the whole bar, not a quarter of the segment (3.11 pt).
    func testFillRunsOverTheWholeBar() {
        let intoLast = OSDSegmentedLevel.fillLength(level: 15.25 / 16) - OSDSegmentedLevel.segmentStart(15)
        XCTAssertEqual(intoLast, 2.41, accuracy: 0.02)
    }

    func testSunSwitchesAtAThird() {
        XCTAssertEqual(OSDSegmentedLevel.symbolName(.brightness, level: 5.25 / 16), "sun.min.fill")
        XCTAssertEqual(OSDSegmentedLevel.symbolName(.brightness, level: 5.5 / 16), "sun.max.fill")
    }

    func testSpeakerWavesFollowTheLevel() {
        XCTAssertEqual(OSDSegmentedLevel.symbolName(.volume, level: 0), "speaker.slash.fill")
        XCTAssertEqual(OSDSegmentedLevel.symbolName(.volume, level: 3 / 16), "speaker.wave.1.fill")
        XCTAssertEqual(OSDSegmentedLevel.symbolName(.volume, level: 6 / 16), "speaker.wave.2.fill")
        XCTAssertEqual(OSDSegmentedLevel.symbolName(.volume, level: 11 / 16), "speaker.wave.3.fill")
        XCTAssertEqual(OSDSegmentedLevel.symbolName(.mute, level: 0.8), "speaker.slash.fill")
    }
}
