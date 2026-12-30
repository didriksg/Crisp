import Foundation
import CoreGraphics

struct DisplayPresetEntry: Codable, Identifiable {
    var id = UUID()
    var displayUUID: String
    // nil = not included (won't be applied). Old presets always stored these keys, so they
    // decode as "included".
    var width: Int?
    var height: Int?
    var isHiDPI: Bool?
    // Applied with the resolution as the preferred rate. nil for presets saved before it.
    var refreshRate: Double? = nil
    var brightness: Double?       // optional brightness 0.0-1.0
    var arrangementX: Double?     // optional position
    var arrangementY: Double?
    /// nil = not included (every preset saved before #188). A stored neutral value is included
    /// and resets the display to neutral on apply.
    var imageAdjustment: GammaAdjustment? = nil
    /// The HDR switch (#198). nil = not included, or a display without the HDR row.
    var hdr: Bool? = nil
    /// Whether the display is on (#211). nil = not included. Off is applied through Crisp's
    /// Disconnect, and an off display stores nothing else.
    var connected: Bool? = nil
    /// The display's color (#226). nil = not included.
    var color: PresetColor? = nil
    /// Canonical preset UUID of the hardware mirror master, or "" when explicitly unmirrored.
    /// nil = not included (saved before mirror capture, or Arrangement excluded).
    var mirrorSourceUUID: String? = nil

    var stableDisplayUUID: String {
        CrispVirtualDisplayIdentity.canonicalUUID(displayUUID)
    }

    var stableMirrorSourceUUID: String? {
        guard let mirrorSourceUUID else { return nil }
        return mirrorSourceUUID.isEmpty ? "" : CrispVirtualDisplayIdentity.canonicalUUID(mirrorSourceUUID)
    }

    func matchesDisplay(uuid: String) -> Bool {
        stableDisplayUUID == CrispVirtualDisplayIdentity.canonicalUUID(uuid)
    }

    mutating func clear(_ capture: PresetCapture) {
        switch capture {
        case .resolution: width = nil; height = nil; isHiDPI = nil; refreshRate = nil
        case .brightness: brightness = nil
        case .arrangement: arrangementX = nil; arrangementY = nil; mirrorSourceUUID = nil
        case .imageAdjustment: imageAdjustment = nil
        case .hdr: hdr = nil
        case .connection: connected = nil
        case .color: color = nil
        case .nightShift, .trueTone: break  // stored on the preset, not per display
        }
    }

    var resolutionLabel: String {
        guard let w = width, let h = height else { return "—" }
        return "\(w)×\(h)\((isHiDPI ?? false) ? " HiDPI" : "")"
    }
}

struct DisplayPreset: Codable, Identifiable {
    var id = UUID()
    var name: String
    var icon: String              // SF Symbol name
    var colorName: String? = nil  // chip color key; nil = default
    var displays: [DisplayPresetEntry]
    /// Old presets decode as nil (#61).
    var shortcut: KeyboardShortcut? = nil
    /// Night Shift on or off (#370). One setting for the whole Mac, so stored once per preset.
    /// nil = not included (every preset saved before #370).
    var nightShift: Bool? = nil
    /// True Tone on or off (#461), stored like Night Shift.
    var trueTone: Bool? = nil

    var includesResolution: Bool { displays.contains { $0.width != nil } }
    var includesBrightness: Bool { displays.contains { $0.brightness != nil } }
    var includesArrangement: Bool { displays.contains { $0.arrangementX != nil || $0.mirrorSourceUUID != nil } }
    var includesImageAdjustment: Bool { displays.contains { $0.imageAdjustment != nil } }
    var includesHDR: Bool { displays.contains { $0.hdr != nil } }
    var includesConnection: Bool { displays.contains { $0.connected != nil } }
    var includesColor: Bool { displays.contains { $0.color != nil } }

    func includes(_ capture: PresetCapture) -> Bool {
        switch capture {
        case .resolution: includesResolution
        case .brightness: includesBrightness
        case .arrangement: includesArrangement
        case .imageAdjustment: includesImageAdjustment
        case .hdr: includesHDR
        case .connection: includesConnection
        case .color: includesColor
        case .nightShift: nightShift != nil
        case .trueTone: trueTone != nil
        }
    }
}

enum PresetCapture: String, CaseIterable, Identifiable {
    case resolution, brightness, arrangement, imageAdjustment, hdr, connection, color, nightShift, trueTone
    var id: String { rawValue }
    var label: String {
        switch self {
        case .resolution: "Resolution"
        case .brightness: "Brightness"
        case .arrangement: "Arrangement"
        case .imageAdjustment: "Image Adjustment"
        case .hdr: "HDR"
        case .connection: "Connection"
        case .color: "Color Profile"
        case .nightShift: "Night Shift"
        case .trueTone: "True Tone"
        }
    }
}

/// A display's color as a preset stores it (#226): the reference preset where a display has
/// them (XDR panels, Studio Display), else the ICC profile.
enum PresetColor: Codable, Equatable {
    case referencePreset(index: Int, name: String)
    case profile(path: String)

    /// The saved number while it still carries the saved name, else the preset with that name
    /// (custom presets can be deleted and their numbers reused). nil when neither is there.
    static func referencePresetIndex(index: Int, name: String,
                                     in presets: [(index: Int, name: String)]) -> Int? {
        if presets.contains(where: { $0.index == index && $0.name == name }) { return index }
        return presets.first { $0.name == name }?.index
    }
}

/// The displays a preset's Connection capture turns on and off: only those that differ from
/// now, never one that is not attached.
struct PresetConnectionPlan: Equatable {
    var reconnect: [String] = []
    var disconnect: [String] = []
}

extension DisplayPreset {
    func connectionPlan(online: Set<String>, disconnected: Set<String>) -> PresetConnectionPlan {
        var plan = PresetConnectionPlan()
        let online = Set(online.map(CrispVirtualDisplayIdentity.canonicalUUID))
        let disconnected = Set(disconnected.map(CrispVirtualDisplayIdentity.canonicalUUID))
        for entry in displays {
            if entry.connected == true, disconnected.contains(entry.stableDisplayUUID) {
                plan.reconnect.append(entry.stableDisplayUUID)
            } else if entry.connected == false, online.contains(entry.stableDisplayUUID) {
                plan.disconnect.append(entry.stableDisplayUUID)
            }
        }
        return plan
    }
}

/// Hardware mirror changes a preset's Arrangement capture applies: only displays whose mirror
/// state differs from now, ignoring offline or self-referential targets.
struct PresetMirrorPlan: Equatable {
    struct Link: Equatable {
        let targetUUID: String
        let sourceUUID: String
    }

    var unmirror: [String] = []
    var mirror: [Link] = []
}

extension DisplayPreset {
    /// `online`: lit displays' canonical UUIDs; `currentMirrors`: each mirrored display's UUID to
    /// its master's.
    func mirrorPlan(online: Set<String>, currentMirrors: [String: String]) -> PresetMirrorPlan {
        var plan = PresetMirrorPlan()
        let online = Set(online.map(CrispVirtualDisplayIdentity.canonicalUUID))
        var normalizedMirrors: [String: String] = [:]
        for (target, source) in currentMirrors {
            normalizedMirrors[CrispVirtualDisplayIdentity.canonicalUUID(target)] =
                CrispVirtualDisplayIdentity.canonicalUUID(source)
        }
        for entry in displays {
            guard entry.connected != false,
                  let desired = entry.stableMirrorSourceUUID,
                  online.contains(entry.stableDisplayUUID) else { continue }
            let target = entry.stableDisplayUUID
            let current = normalizedMirrors[target]
            if desired.isEmpty {
                if current != nil {
                    plan.unmirror.append(target)
                }
            } else if desired != target, online.contains(desired) {
                if current != desired {
                    if current != nil {
                        plan.unmirror.append(target)
                    }
                    plan.mirror.append(.init(targetUUID: target, sourceUUID: desired))
                }
            }
        }
        return plan
    }
}

enum PresetResolutionRoute: Equatable {
    case mode(Int)
    /// A HiDPI size past the backing cap (#65): only the mirror virtual renders it.
    case mirror
    case unavailable
}

extension DisplayPresetEntry {
    /// The saved kind first, then the #65 mirror for a HiDPI size past the cap, then the same
    /// size in the other kind: a 1x twin is not the mode the preset saved (#232). nil when the
    /// preset has no resolution.
    func resolutionRoute(modes: [(width: Int, height: Int, isHiDPI: Bool)],
                         mirrorStops: [(width: Int, height: Int)]) -> PresetResolutionRoute? {
        guard let w = width, let h = height else { return nil }
        let hiDPI = isHiDPI ?? false
        if let i = modes.firstIndex(where: { $0.width == w && $0.height == h && $0.isHiDPI == hiDPI }) {
            return .mode(i)
        }
        if hiDPI, mirrorStops.contains(where: { $0.width == w && $0.height == h }) { return .mirror }
        if let i = modes.firstIndex(where: { $0.width == w && $0.height == h }) { return .mode(i) }
        return .unavailable
    }
}

extension DisplayPreset {
    /// Decodes a presets file entry by entry, so one entry this build cannot read does not hide the rest.
    /// nil when the data is not a JSON array.
    static func decodeList(_ data: Data) -> (presets: [DisplayPreset], unreadable: Int)? {
        struct Lossy: Decodable {
            let preset: DisplayPreset?
            init(from decoder: Decoder) throws { preset = try? DisplayPreset(from: decoder) }
        }
        guard let items = try? JSONDecoder().decode([Lossy].self, from: data) else { return nil }
        let presets = items.compactMap(\.preset)
        return (presets, items.count - presets.count)
    }

    /// The entries after "Update to Current Settings": the new capture, plus the old entries of displays
    /// that were not captured (unplugged), so an update away from the desk keeps them.
    static func updatedEntries(old: [DisplayPresetEntry], captured: [DisplayPresetEntry]) -> [DisplayPresetEntry] {
        let capturedUUIDs = Set(captured.map(\.stableDisplayUUID))
        return captured + old.filter { !capturedUUIDs.contains($0.stableDisplayUUID) }
    }
}
