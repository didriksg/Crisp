import XCTest

@MainActor
final class ShortcutSettingsTests: XCTestCase {
    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "com.crisp.tests.shortcuts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func shortcut(keyCode: UInt16 = 4, label: String = "H") throws -> KeyboardShortcut {
        try XCTUnwrap(KeyboardShortcut(keyCode: keyCode, nsModifierFlags: 1 << 20, keyLabel: label))
    }

    func testBuiltinShortcutIsUnassignedOnAnExistingInstallWithoutTheNewKey() throws {
        let defaults = try isolatedDefaults()
        let existing = try shortcut()
        defaults.set(try JSONEncoder().encode(existing), forKey: "crisp.hidpiShortcut")

        let settings = ShortcutSettings(defaults: defaults)

        XCTAssertNil(settings[.builtinDisplay])
        XCTAssertEqual(settings[.hidpi], existing)
        XCTAssertNil(defaults.object(forKey: "crisp.builtinDisplayShortcut"))
    }

    func testBuiltinAssignmentPersistsUnderTheReleasedKeyAndSurvivesReload() throws {
        let defaults = try isolatedDefaults()
        var settings = ShortcutSettings(defaults: defaults)
        let recorded = try shortcut()
        var presets: [DisplayPreset] = []

        XCTAssertFalse(settings.assign(recorded, to: .builtinDisplay, presets: &presets))

        let data = try XCTUnwrap(defaults.data(forKey: "crisp.builtinDisplayShortcut"))
        XCTAssertEqual(try JSONDecoder().decode(KeyboardShortcut.self, from: data), recorded)
        XCTAssertEqual(ShortcutSettings(defaults: defaults)[.builtinDisplay], recorded)
    }

    func testExistingShortcutKeysRemainCompatible() throws {
        let defaults = try isolatedDefaults()
        let existing = try shortcut()
        let data = try JSONEncoder().encode(existing)
        let keys: [ShortcutSettings.Action: String] = [
            .hidpi: "crisp.hidpiShortcut", .builtinDisplay: "crisp.builtinDisplayShortcut",
            .brightnessUp: "crisp.brightnessUpShortcut", .brightnessDown: "crisp.brightnessDownShortcut",
            .volumeUp: "crisp.volumeUpShortcut", .volumeDown: "crisp.volumeDownShortcut", .mute: "crisp.muteShortcut"
        ]
        for key in keys.values { defaults.set(data, forKey: key) }

        let settings = ShortcutSettings(defaults: defaults)

        for action in keys.keys { XCTAssertEqual(settings[action], existing, "\(action)") }
    }

    func testMalformedBuiltinShortcutDoesNotDiscardOtherAssignments() throws {
        let defaults = try isolatedDefaults()
        let existing = try shortcut()
        defaults.set(Data("not JSON".utf8), forKey: "crisp.builtinDisplayShortcut")
        defaults.set(try JSONEncoder().encode(existing), forKey: "crisp.muteShortcut")

        let settings = ShortcutSettings(defaults: defaults)

        XCTAssertNil(settings[.builtinDisplay])
        XCTAssertEqual(settings[.mute], existing)
    }

    func testBuiltinCanTakeACombinationFromEveryOtherStaticAction() throws {
        let original = try shortcut()
        let differentLayout = try shortcut(label: "И")
        for action in ShortcutSettings.Action.allCases where action != .builtinDisplay {
            let defaults = try isolatedDefaults()
            var settings = ShortcutSettings(defaults: defaults)
            var presets: [DisplayPreset] = []
            _ = settings.assign(original, to: action, presets: &presets)

            _ = settings.assign(differentLayout, to: .builtinDisplay, presets: &presets)

            XCTAssertNil(settings[action], "\(action)")
            XCTAssertEqual(settings[.builtinDisplay], differentLayout)
            XCTAssertNil(ShortcutSettings(defaults: defaults)[action], "\(action)")
        }
    }

    func testEveryOtherStaticActionCanTakeTheBuiltinCombination() throws {
        let original = try shortcut()
        let differentLayout = try shortcut(label: "И")
        for action in ShortcutSettings.Action.allCases where action != .builtinDisplay {
            let defaults = try isolatedDefaults()
            var settings = ShortcutSettings(defaults: defaults)
            var presets: [DisplayPreset] = []
            _ = settings.assign(original, to: .builtinDisplay, presets: &presets)

            _ = settings.assign(differentLayout, to: action, presets: &presets)

            XCTAssertNil(settings[.builtinDisplay])
            XCTAssertEqual(settings[action], differentLayout, "\(action)")
            XCTAssertNil(defaults.object(forKey: "crisp.builtinDisplayShortcut"))
        }
    }

    func testBuiltinAssignmentTakesMatchingPresetShortcutsOnly() throws {
        var settings = ShortcutSettings(defaults: try isolatedDefaults())
        let matching = try shortcut(label: "И")
        let other = try shortcut(keyCode: 18, label: "1")
        var presets = (0..<3).map { DisplayPreset(name: "Preset \($0)", icon: "display", displays: []) }
        presets[0].shortcut = matching
        presets[1].shortcut = matching
        presets[2].shortcut = other

        XCTAssertTrue(settings.assign(try shortcut(), to: .builtinDisplay, presets: &presets))

        XCTAssertNil(presets[0].shortcut)
        XCTAssertNil(presets[1].shortcut)
        XCTAssertEqual(presets[2].shortcut, other)
    }

    func testPresetAssignmentTakesBuiltinShortcutAndPersistsItsRemoval() throws {
        let defaults = try isolatedDefaults()
        var settings = ShortcutSettings(defaults: defaults)
        var presets = [DisplayPreset(name: "Work", icon: "display", displays: [])]
        _ = settings.assign(try shortcut(), to: .builtinDisplay, presets: &presets)
        let differentLayout = try shortcut(label: "И")

        XCTAssertTrue(settings.assign(differentLayout, toPresetID: presets[0].id, presets: &presets))

        XCTAssertNil(settings[.builtinDisplay])
        XCTAssertNil(ShortcutSettings(defaults: defaults)[.builtinDisplay])
        XCTAssertEqual(presets[0].shortcut, differentLayout)
    }

    func testPresetAssignmentAlsoClearsOtherStaticAndPresetConflicts() throws {
        let defaults = try isolatedDefaults()
        let recorded = try shortcut()
        // Old versions could leave several holders of the same combination.
        for action in ShortcutSettings.Action.allCases {
            defaults.set(try JSONEncoder().encode(recorded), forKey: action.defaultsKey)
        }
        var settings = ShortcutSettings(defaults: defaults)
        var presets = [DisplayPreset(name: "Old", icon: "display", displays: []),
                       DisplayPreset(name: "New", icon: "display", displays: [])]
        presets[0].shortcut = recorded

        XCTAssertTrue(settings.assign(recorded, toPresetID: presets[1].id, presets: &presets))

        for action in ShortcutSettings.Action.allCases { XCTAssertNil(settings[action], "\(action)") }
        XCTAssertNil(presets[0].shortcut)
        XCTAssertEqual(presets[1].shortcut, recorded)
    }

    func testRemovingBuiltinShortcutPreservesUnrelatedAssignments() throws {
        let defaults = try isolatedDefaults()
        var settings = ShortcutSettings(defaults: defaults)
        let other = try shortcut(keyCode: 18, label: "1")
        var presets = [DisplayPreset(name: "Work", icon: "display", displays: [])]
        _ = settings.assign(try shortcut(), to: .builtinDisplay, presets: &presets)
        _ = settings.assign(other, to: .hidpi, presets: &presets)
        presets[0].shortcut = try shortcut(keyCode: 19, label: "2")
        let originalPresets = presets

        XCTAssertFalse(settings.assign(nil, to: .builtinDisplay, presets: &presets))

        let reloaded = ShortcutSettings(defaults: defaults)
        XCTAssertNil(reloaded[.builtinDisplay])
        XCTAssertNil(defaults.object(forKey: "crisp.builtinDisplayShortcut"))
        XCTAssertEqual(reloaded[.hidpi], other)
        XCTAssertEqual(presets[0].shortcut, originalPresets[0].shortcut)
    }

    func testDeletedPresetCannotStealBuiltinShortcut() throws {
        var settings = ShortcutSettings(defaults: try isolatedDefaults())
        let recorded = try shortcut()
        var presets: [DisplayPreset] = []
        _ = settings.assign(recorded, to: .builtinDisplay, presets: &presets)

        XCTAssertFalse(settings.assign(recorded, toPresetID: UUID(), presets: &presets))

        XCTAssertEqual(settings[.builtinDisplay], recorded)
        XCTAssertTrue(presets.isEmpty)
    }

    func testRemovingPresetShortcutDoesNotStealBuiltinShortcut() throws {
        var settings = ShortcutSettings(defaults: try isolatedDefaults())
        let recorded = try shortcut()
        var presets = [DisplayPreset(name: "Work", icon: "display", displays: [])]
        _ = settings.assign(recorded, to: .builtinDisplay, presets: &presets)

        XCTAssertTrue(settings.assign(nil, toPresetID: presets[0].id, presets: &presets))

        XCTAssertEqual(settings[.builtinDisplay], recorded)
        XCTAssertNil(presets[0].shortcut)
    }
}
