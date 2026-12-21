import XCTest

/// Headless tests for reading the presets file and for "Update to Current Settings".
final class DisplayPresetFileTests: XCTestCase {
    private let good = """
    {"id":"11111111-2222-3333-4444-555555555555","name":"Work","icon":"display",
     "displays":[{"id":"99999999-8888-7777-6666-555555555555","displayUUID":"ABC","brightness":0.65}]}
    """

    /// One entry this build cannot read must not hide the other presets.
    func testUnreadableEntryKeepsTheOthers() throws {
        let data = Data("[\(good),{\"name\":42},\(good)]".utf8)
        let decoded = try XCTUnwrap(DisplayPreset.decodeList(data))
        XCTAssertEqual(decoded.presets.map(\.name), ["Work", "Work"])
        XCTAssertEqual(decoded.unreadable, 1)
    }

    /// A file that is not a list is reported as such, so the caller keeps a copy before it saves.
    func testNotAListIsNil() {
        XCTAssertNil(DisplayPreset.decodeList(Data("{\"presets\":[]}".utf8)))
    }

    /// An update with the external unplugged keeps the external's entry and replaces the built-in's.
    func testUpdateKeepsEntriesOfDisplaysNotCaptured() {
        var oldBuiltin = DisplayPresetEntry(displayUUID: "BUILTIN")
        oldBuiltin.brightness = 0.2
        var external = DisplayPresetEntry(displayUUID: "EXTERNAL")
        external.brightness = 0.9
        var newBuiltin = DisplayPresetEntry(displayUUID: "BUILTIN")
        newBuiltin.brightness = 0.5

        let updated = DisplayPreset.updatedEntries(old: [oldBuiltin, external], captured: [newBuiltin])

        XCTAssertEqual(updated.map(\.displayUUID), ["BUILTIN", "EXTERNAL"])
        XCTAssertEqual(updated.map(\.brightness), [0.5, 0.9])
    }
}
