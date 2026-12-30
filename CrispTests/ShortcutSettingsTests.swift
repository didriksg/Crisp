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

    /// Shortcuts saved by earlier versions keep loading from their keys.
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

    /// A static shortcut takes its keys from every other holder, and the removal is saved.
    func testStaticAssignmentTakesTheKeysFromOtherHolders() throws {
        let defaults = try isolatedDefaults()
        var settings = ShortcutSettings(defaults: defaults)
        let keys = try shortcut()
        let other = try shortcut(keyCode: 18, label: "1")
        var presets = (0..<2).map { DisplayPreset(name: "Preset \($0)", icon: "display", displays: []) }
        presets[0].shortcut = keys
        presets[1].shortcut = other
        _ = settings.assign(keys, to: .mute, presets: &presets)

        XCTAssertFalse(settings.assign(try shortcut(label: "И"), to: .builtinDisplay, presets: &presets))

        XCTAssertNil(ShortcutSettings(defaults: defaults)[.mute])
        XCTAssertNotNil(ShortcutSettings(defaults: defaults)[.builtinDisplay])
        XCTAssertEqual(presets[1].shortcut, other)
    }

    /// A preset takes its keys from every static shortcut, not only Toggle HiDPI, and
    /// from other presets: macOS refuses a second registration of the same keys.
    func testPresetAssignmentClearsEveryOtherHolder() throws {
        let defaults = try isolatedDefaults()
        let keys = try shortcut()
        for action in ShortcutSettings.Action.allCases {
            defaults.set(try JSONEncoder().encode(keys), forKey: action.defaultsKey)
        }
        var settings = ShortcutSettings(defaults: defaults)
        var presets = [DisplayPreset(name: "Old", icon: "display", displays: []),
                       DisplayPreset(name: "New", icon: "display", displays: [])]
        presets[0].shortcut = keys

        XCTAssertTrue(settings.assign(keys, toPresetID: presets[1].id, presets: &presets))

        for action in ShortcutSettings.Action.allCases { XCTAssertNil(settings[action], "\(action)") }
        XCTAssertNil(presets[0].shortcut)
        XCTAssertEqual(presets[1].shortcut, keys)
    }

    func testDeletedPresetTakesNothing() throws {
        var settings = ShortcutSettings(defaults: try isolatedDefaults())
        let keys = try shortcut()
        var presets: [DisplayPreset] = []
        _ = settings.assign(keys, to: .builtinDisplay, presets: &presets)

        XCTAssertFalse(settings.assign(keys, toPresetID: UUID(), presets: &presets))

        XCTAssertEqual(settings[.builtinDisplay], keys)
    }

    func testInputBindingsPersistAndShareKeysWithStaticActionsAndPresets() throws {
        let defaults = try isolatedDefaults()
        var settings = ShortcutSettings(defaults: defaults)
        let key = try shortcut()
        let direct = InputShortcut(uuid: "A", input: 15, returnInput: nil)
        let toggle = InputShortcut(uuid: "B", input: 15, returnInput: 17)
        var presets = [DisplayPreset(name: "Work", icon: "display", displays: [])]
        presets[0].shortcut = key
        XCTAssertTrue(settings.assign(key, toInput: direct, name: "A", presets: &presets))
        XCTAssertNil(presets[0].shortcut)
        _ = settings.assign(key, toInput: toggle, name: "B", presets: &presets)
        let saved = ShortcutSettings(defaults: defaults)
        XCTAssertEqual(saved.inputs.map { $0.id }, [toggle])
        XCTAssertEqual(saved.inputs.first?.shortcut, key)
        _ = settings.assign(key, to: .mute, presets: &presets)
        XCTAssertTrue(ShortcutSettings(defaults: defaults).inputs.isEmpty)
        _ = settings.assign(key, toInput: direct, name: "A", presets: &presets)
        XCTAssertNil(settings[.mute])
        let presetID = presets[0].id
        _ = settings.assign(key, toPresetID: presetID, presets: &presets)
        XCTAssertTrue(ShortcutSettings(defaults: defaults).inputs.isEmpty)
    }

    func testDirectAndToggleOnSameDisplayCanBeRemovedIndependently() throws {
        let defaults = try isolatedDefaults()
        var settings = ShortcutSettings(defaults: defaults)
        var presets: [DisplayPreset] = []
        let direct = InputShortcut(uuid: "A", input: 15, returnInput: nil)
        let toggle = InputShortcut(uuid: "A", input: 15, returnInput: 17)
        _ = settings.assign(try shortcut(), toInput: direct, name: "A", presets: &presets)
        _ = settings.assign(try shortcut(keyCode: 18), toInput: toggle, name: "A", presets: &presets)
        XCTAssertEqual(settings.inputs.count, 2)
        _ = settings.assign(nil, toInput: toggle, name: "A", presets: &presets)
        XCTAssertEqual(ShortcutSettings(defaults: defaults).inputs.map { $0.id }, [direct])
    }

    func testInputDestinationsAndReconnect() {
        let toggle = InputShortcut(uuid: "A", input: 15, returnInput: 17)
        XCTAssertEqual(toggle.destination(current: 17), 15)
        XCTAssertEqual(toggle.destination(current: 15), 17)
        XCTAssertEqual(toggle.destination(current: nil), 15)
        XCTAssertTrue(toggle.canReconnect(to: 17))
        XCTAssertFalse(toggle.canReconnect(to: 18))
        let direct = InputShortcut(uuid: "A", input: 15, returnInput: nil)
        XCTAssertEqual(direct.destination(current: 15), 15)
        XCTAssertFalse(direct.canReconnect(to: 17))
        XCTAssertTrue(direct.canReconnect(to: 15))
    }
}
