import XCTest

/// Headless tests for the preset Night Shift capture (#370).
final class DisplayPresetNightShiftTests: XCTestCase {

    /// Presets saved before the capture existed must not start switching Night Shift.
    func testLegacyPresetJSONDoesNotIncludeNightShift() throws {
        let legacy = Data("""
        {"id":"11111111-2222-3333-4444-555555555555","name":"Work","icon":"display",
         "displays":[{"id":"99999999-8888-7777-6666-555555555555",
         "displayUUID":"ABC","brightness":0.65}]}
        """.utf8)
        let preset = try JSONDecoder().decode(DisplayPreset.self, from: legacy)
        XCTAssertFalse(preset.includes(.nightShift))
    }

    /// Night Shift off is a stored value, so applying the preset turns Night Shift off.
    func testNightShiftOffRoundTripsAsIncluded() throws {
        var preset = DisplayPreset(name: "Day", icon: "sun.max", displays: [DisplayPresetEntry(displayUUID: "ABC")])
        preset.nightShift = false
        let decoded = try JSONDecoder().decode(DisplayPreset.self, from: JSONEncoder().encode(preset))
        XCTAssertTrue(decoded.includes(.nightShift))
        XCTAssertEqual(decoded.nightShift, false)
    }
}
