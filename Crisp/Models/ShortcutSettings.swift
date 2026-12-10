import Foundation

/// Shortcut assignments and their existing UserDefaults keys, independent of Carbon and
/// the app's singletons so saving and stealing a combination can be tested headlessly.
@MainActor
struct ShortcutSettings {
    enum Action: String, CaseIterable {
        case hidpi, builtinDisplay, brightnessUp, brightnessDown, volumeUp, volumeDown, mute

        var defaultsKey: String { "crisp.\(rawValue)Shortcut" }
    }

    private let defaults: UserDefaults
    private var shortcuts: [Action: KeyboardShortcut] = [:]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        for action in Action.allCases {
            shortcuts[action] = defaults.data(forKey: action.defaultsKey)
                .flatMap { try? JSONDecoder().decode(KeyboardShortcut.self, from: $0) }
        }
    }

    subscript(action: Action) -> KeyboardShortcut? { shortcuts[action] }

    /// Last assignment wins across static actions and presets. Returns whether presets
    /// changed, so the caller knows whether to save them before rebuilding registrations.
    mutating func assign(_ shortcut: KeyboardShortcut?, to action: Action, presets: inout [DisplayPreset]) -> Bool {
        var changedPresets = false
        if let shortcut {
            clearStaticConflicts(with: shortcut)
            for index in presets.indices where presets[index].shortcut?.sameKeys(as: shortcut) == true {
                presets[index].shortcut = nil
                changedPresets = true
            }
        }
        store(shortcut, for: action)
        return changedPresets
    }

    /// Returns false for a deleted preset without taking its proposed combo from anyone.
    mutating func assign(_ shortcut: KeyboardShortcut?, toPresetID id: UUID, presets: inout [DisplayPreset]) -> Bool {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return false }
        if let shortcut {
            clearStaticConflicts(with: shortcut)
            for other in presets.indices where presets[other].id != id
                && presets[other].shortcut?.sameKeys(as: shortcut) == true {
                presets[other].shortcut = nil
            }
        }
        presets[index].shortcut = shortcut
        return true
    }

    private mutating func clearStaticConflicts(with shortcut: KeyboardShortcut) {
        for action in Action.allCases where shortcuts[action]?.sameKeys(as: shortcut) == true {
            store(nil, for: action)
        }
    }

    private mutating func store(_ shortcut: KeyboardShortcut?, for action: Action) {
        shortcuts[action] = shortcut
        if let shortcut, let data = try? JSONEncoder().encode(shortcut) {
            defaults.set(data, forKey: action.defaultsKey)
        } else {
            defaults.removeObject(forKey: action.defaultsKey)
        }
    }
}
