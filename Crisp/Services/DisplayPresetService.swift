import Foundation
import CoreGraphics

/// Reads and switches the XDR reference-mode presets (System Settings > Preset), through the private
/// MonitorPanel framework via dlopen and the ObjC runtime.
@MainActor
final class DisplayPresetService: ObservableObject, @unchecked Sendable {
    static let shared = DisplayPresetService()

    struct Preset: Identifiable, Equatable {
        let index: Int
        let name: String
        var id: Int { index }
    }

    private var manager: NSObject? { MonitorPanelManager.shared }

    private init() {}

    private func mpDisplay(for displayID: CGDirectDisplayID) -> NSObject? {
        guard let displays = manager?.value(forKey: "displays") as? [NSObject] else { return nil }
        return displays.first { ($0.value(forKey: "displayID") as? UInt32) == displayID }
    }

    /// Valid presets in system order; empty without presets (externals, older built-ins).
    func presets(for displayID: CGDirectDisplayID) -> [Preset] {
        guard let d = mpDisplay(for: displayID),
              d.value(forKey: "hasPresets") as? Bool == true,
              let list = d.value(forKey: "presets") as? [NSObject] else { return [] }
        return list.compactMap { p in
            guard p.value(forKey: "isValid") as? Bool == true,
                  let name = p.value(forKey: "presetName") as? String,
                  let index = p.value(forKey: "presetIndex") as? Int else { return nil }
            return Preset(index: index, name: name)
        }
    }

    func activePresetIndex(for displayID: CGDirectDisplayID) -> Int? {
        guard let d = mpDisplay(for: displayID) else { return nil }
        return (d.value(forKey: "activePreset") as? NSObject)?.value(forKey: "presetIndex") as? Int
    }

    @discardableResult
    func setActivePreset(index: Int, for displayID: CGDirectDisplayID) -> Bool {
        guard let d = mpDisplay(for: displayID),
              let list = d.value(forKey: "presets") as? [NSObject],
              let preset = list.first(where: { ($0.value(forKey: "presetIndex") as? Int) == index })
        else { return false }
        _ = d.perform(NSSelectorFromString("setActivePreset:"), with: preset)
        return true
    }
}
