import XCTest

/// Headless tests for hardware mirror capture and restore in DisplayPreset.
final class DisplayPresetMirrorTests: XCTestCase {

    /// Presets saved before mirror capture existed must leave mirroring untouched.
    func testLegacyPresetJSONDoesNotControlMirroring() throws {
        let legacy = Data("""
        {"id":"11111111-2222-3333-4444-555555555555","name":"Work","icon":"display",
         "displays":[{"id":"99999999-8888-7777-6666-555555555555",
         "displayUUID":"BUILTIN","arrangementX":0,"arrangementY":0}]}
        """.utf8)
        let preset = try JSONDecoder().decode(DisplayPreset.self, from: legacy)
        XCTAssertNil(preset.displays.first?.mirrorSourceUUID)
        XCTAssertEqual(
            preset.mirrorPlan(online: ["BUILTIN", "EXT"], currentMirrors: ["BUILTIN": "EXT"]),
            .init()
        )
    }

    func testMirrorStateRoundTripsThroughJSON() throws {
        let virtualUUID = "0000EEEE-4096-B1CF-245C-4B6900000000"
        let preset = DisplayPreset(name: "Remote 16:9", icon: "display", displays: [
            DisplayPresetEntry(displayUUID: virtualUUID, connected: true, mirrorSourceUUID: ""),
            DisplayPresetEntry(displayUUID: "BUILTIN", connected: true, mirrorSourceUUID: virtualUUID)
        ])
        let decoded = try JSONDecoder().decode(DisplayPreset.self, from: JSONEncoder().encode(preset))
        XCTAssertTrue(decoded.includes(.arrangement))
        XCTAssertEqual(decoded.displays.map(\.stableMirrorSourceUUID), ["", virtualUUID])
    }

    func testClearArrangementDropsMirrorState() {
        var entry = DisplayPresetEntry(
            displayUUID: "BUILTIN",
            arrangementX: 0,
            arrangementY: 0,
            mirrorSourceUUID: "0000EEEE-4096-B1CF-245C-4B6900000000"
        )
        entry.clear(.arrangement)
        XCTAssertNil(entry.arrangementX)
        XCTAssertNil(entry.arrangementY)
        XCTAssertNil(entry.mirrorSourceUUID)
    }

    func testMirrorPlanEnablesMirrorAndIsIdempotent() {
        let virtualUUID = "0000EEEE-4096-B1CF-245C-4B6900000000"
        let preset = DisplayPreset(name: "Remote 16:9", icon: "display", displays: [
            DisplayPresetEntry(displayUUID: virtualUUID, connected: true, mirrorSourceUUID: ""),
            DisplayPresetEntry(displayUUID: "BUILTIN", connected: true, mirrorSourceUUID: virtualUUID)
        ])
        let enablePlan = preset.mirrorPlan(online: ["BUILTIN", virtualUUID], currentMirrors: [:])
        XCTAssertEqual(enablePlan.unmirror, [])
        XCTAssertEqual(enablePlan.mirror, [.init(targetUUID: "BUILTIN", sourceUUID: virtualUUID)])

        let repeatPlan = preset.mirrorPlan(
            online: ["BUILTIN", virtualUUID],
            currentMirrors: ["BUILTIN": virtualUUID]
        )
        XCTAssertEqual(repeatPlan, .init())
    }

    func testMirrorPlanUnmirrorsAndSwapsMaster() {
        let virtualA = "0000EEEE-1111-2222-3333-444400000000"
        let virtualB = "0000EEEE-5555-6666-7777-888800000000"

        let unmirrorPreset = DisplayPreset(name: "Built-in", icon: "laptopcomputer", displays: [
            DisplayPresetEntry(displayUUID: "BUILTIN", connected: true, mirrorSourceUUID: "")
        ])
        let unmirrorPlan = unmirrorPreset.mirrorPlan(
            online: ["BUILTIN"],
            currentMirrors: ["BUILTIN": virtualA]
        )
        XCTAssertEqual(unmirrorPlan.unmirror, ["BUILTIN"])
        XCTAssertEqual(unmirrorPlan.mirror, [])

        let swapPreset = DisplayPreset(name: "iPad", icon: "ipad", displays: [
            DisplayPresetEntry(displayUUID: virtualB, connected: true, mirrorSourceUUID: ""),
            DisplayPresetEntry(displayUUID: "BUILTIN", connected: true, mirrorSourceUUID: virtualB)
        ])
        let swapPlan = swapPreset.mirrorPlan(
            online: ["BUILTIN", virtualA, virtualB],
            currentMirrors: ["BUILTIN": virtualA]
        )
        XCTAssertEqual(swapPlan.unmirror, ["BUILTIN"])
        XCTAssertEqual(swapPlan.mirror, [.init(targetUUID: "BUILTIN", sourceUUID: virtualB)])
    }

    func testMirrorPlanCanonicalizesLegacyVirtualUUIDSuffixesAndIgnoresOfflineOrSelf() {
        let canonical = "0000EEEE-1111-2222-3333-444400000000"
        let legacySuffix = "0000EEEE-1111-2222-3333-4444003F0041"
        let preset = DisplayPreset(name: "Virtual", icon: "display", displays: [
            DisplayPresetEntry(displayUUID: "BUILTIN", connected: true, mirrorSourceUUID: legacySuffix),
            DisplayPresetEntry(displayUUID: "SELF", connected: true, mirrorSourceUUID: "SELF"),
            DisplayPresetEntry(displayUUID: "OFFLINE_SLAVE", connected: true, mirrorSourceUUID: canonical)
        ])
        let plan = preset.mirrorPlan(online: ["BUILTIN", "SELF", canonical], currentMirrors: [:])
        XCTAssertEqual(plan.mirror, [.init(targetUUID: "BUILTIN", sourceUUID: canonical)])
        XCTAssertEqual(plan.unmirror, [])

        let offlineMasterPlan = preset.mirrorPlan(online: ["BUILTIN"], currentMirrors: [:])
        XCTAssertEqual(offlineMasterPlan, .init())
    }
}
