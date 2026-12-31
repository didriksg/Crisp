import XCTest

/// Headless tests for the preset True Tone capture (#461).
final class DisplayPresetTrueToneTests: XCTestCase {

    /// Presets saved before the capture existed, Night Shift ones too, must not start switching True Tone.
    func testLegacyPresetJSONDoesNotIncludeTrueTone() throws {
        let legacy = Data("""
        {"id":"11111111-2222-3333-4444-555555555555","name":"Work","icon":"display","nightShift":true,
         "displays":[{"id":"99999999-8888-7777-6666-555555555555",
         "displayUUID":"ABC","brightness":0.65}]}
        """.utf8)
        let preset = try JSONDecoder().decode(DisplayPreset.self, from: legacy)
        XCTAssertFalse(preset.includes(.trueTone))
    }

    /// True Tone off is a stored value, so applying the preset turns True Tone off.
    func testTrueToneOffRoundTripsAsIncluded() throws {
        var preset = DisplayPreset(name: "Edit", icon: "photo", displays: [DisplayPresetEntry(displayUUID: "ABC")])
        preset.trueTone = false
        let decoded = try JSONDecoder().decode(DisplayPreset.self, from: JSONEncoder().encode(preset))
        XCTAssertTrue(decoded.includes(.trueTone))
        XCTAssertFalse(decoded.includes(.nightShift))
        XCTAssertEqual(decoded.trueTone, false)
    }
}
