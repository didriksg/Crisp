import Foundation

/// A toggle pairs the Mac's port with one alternate input. A direct selection has no return port.
struct InputShortcut: Codable, Hashable {
    let uuid: String
    let input: UInt16
    let returnInput: UInt16?

    func destination(current: UInt16?) -> UInt16 {
        if let returnInput, current == input { return returnInput }
        return input
    }

    func canReconnect(to port: UInt16) -> Bool {
        (returnInput ?? input) == port
    }
}

struct InputBinding: Codable, Identifiable {
    let id: InputShortcut
    let name: String
    let shortcut: KeyboardShortcut
}

/// Persists shortcut assignments; each key combination belongs to one action.
@MainActor
struct ShortcutSettings {
    enum Action: String, CaseIterable {
        case hidpi, builtinDisplay, brightnessUp, brightnessDown, volumeUp, volumeDown, mute

        var defaultsKey: String { "crisp.\(rawValue)Shortcut" }
    }

    private let defaults: UserDefaults
    private var shortcuts: [Action: KeyboardShortcut] = [:]

    private static let inputKey = "crisp.inputShortcuts"
    private(set) var inputs: [InputBinding]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        inputs = defaults.data(forKey: Self.inputKey)
            .flatMap { try? JSONDecoder().decode([InputBinding].self, from: $0) } ?? []
        for action in Action.allCases {
            shortcuts[action] = defaults.data(forKey: action.defaultsKey)
                .flatMap { try? JSONDecoder().decode(KeyboardShortcut.self, from: $0) }
        }
    }

    subscript(action: Action) -> KeyboardShortcut? { shortcuts[action] }

    /// Last assignment wins across static actions and presets. Returns whether presets changed,
    /// so the caller saves them before rebuilding registrations.
    mutating func assign(_ shortcut: KeyboardShortcut?, to action: Action, presets: inout [DisplayPreset]) -> Bool {
        var changedPresets = false
        if let shortcut {
            clearActionConflicts(with: shortcut)
            for index in presets.indices where presets[index].shortcut?.sameKeys(as: shortcut) == true {
                presets[index].shortcut = nil
                changedPresets = true
            }
        }
        store(shortcut, for: action)
        return changedPresets
    }

    /// False for a deleted preset, without taking its combo from anyone.
    mutating func assign(_ shortcut: KeyboardShortcut?, toPresetID id: UUID, presets: inout [DisplayPreset]) -> Bool {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return false }
        if let shortcut {
            clearActionConflicts(with: shortcut)
            for other in presets.indices where presets[other].id != id
                && presets[other].shortcut?.sameKeys(as: shortcut) == true {
                presets[other].shortcut = nil
            }
        }
        presets[index].shortcut = shortcut
        return true
    }

    mutating func assign(_ shortcut: KeyboardShortcut?, toInput id: InputShortcut, name: String,
                         presets: inout [DisplayPreset]) -> Bool {
        inputs.removeAll { $0.id == id }
        var changed = false
        if let shortcut {
            clearActionConflicts(with: shortcut)
            for index in presets.indices where presets[index].shortcut?.sameKeys(as: shortcut) == true {
                presets[index].shortcut = nil
                changed = true
            }
            inputs.append(InputBinding(id: id, name: name, shortcut: shortcut))
        }
        saveInputs()
        return changed
    }

    private func saveInputs() {
        if let data = try? JSONEncoder().encode(inputs) {
            defaults.set(data, forKey: Self.inputKey)
        }
    }

    private mutating func clearActionConflicts(with shortcut: KeyboardShortcut) {
        if inputs.contains(where: { $0.shortcut.sameKeys(as: shortcut) }) {
            inputs.removeAll { $0.shortcut.sameKeys(as: shortcut) }
            saveInputs()
        }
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
