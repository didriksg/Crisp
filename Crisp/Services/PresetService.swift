import Foundation
import CoreGraphics
import os.log

@MainActor
final class PresetService: ObservableObject, @unchecked Sendable {
    static let shared = PresetService()
    private static let log = Logger(subsystem: "com.crisp.app", category: "preset")

    @Published var presets: [DisplayPreset] = []
    @Published var isApplying: Bool = false
    @Published var applyingPresetID: UUID? = nil

    /// Preset the user last applied; checked in the UI until a manual change invalidates it. Session-only.
    @Published var activePresetID: UUID? = nil
    /// What the last apply could not do, for the red line under the preset (3 s) and crispctl's reply.
    @Published private(set) var applyFailure: PresetApplyFailure?

    func noteManualChange() {
        guard !isApplying else { return }
        if activePresetID != nil { activePresetID = nil }
    }

    /// Only a preset that controls connection (#211) stops being active when a display is turned on or off
    /// outside a preset.
    func noteConnectionChange() {
        guard let id = activePresetID, presets.first(where: { $0.id == id })?.includesConnection == true else { return }
        noteManualChange()
    }

    /// Night Shift or True Tone switched in Crisp outside a preset: only a preset that controls it stops
    /// being the active one, so the switch does not uncheck presets it never touched.
    func noteEffectChange(_ capture: PresetCapture) {
        guard let id = activePresetID, presets.first(where: { $0.id == id })?.includes(capture) == true else { return }
        noteManualChange()
    }

    private let filename = "presets.json"

    private init() {
        loadPresets()
    }

    // MARK: - Persistence

    func loadPresets() {
        guard let data = SettingsService.shared.data(filename: filename) else { return }
        let decoded = DisplayPreset.decodeList(data)
        presets = decoded?.presets ?? []
        // The next save rewrites the file: keep a copy of what this build could not read.
        if decoded == nil || decoded?.unreadable != 0 {
            let copy = SettingsService.shared.keepCopy(of: filename)
            Self.log.error("presets.json: \(decoded?.unreadable ?? -1, privacy: .public) unreadable entries (-1 = whole file), copy kept: \(copy, privacy: .public)")
        }
    }

    func savePresets() {
        SettingsService.shared.save(presets, filename: filename)
        // Shortcuts live on presets, so any preset change may add/remove/steal one.
        HotkeyService.shared.syncRegistrations()
    }

    // MARK: - CRUD

    func addPreset(_ preset: DisplayPreset) {
        presets.append(preset)
        savePresets()
    }

    func deletePreset(id: UUID) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        presets.remove(at: index)
        if activePresetID == id { activePresetID = nil }
        savePresets()
    }

    // MARK: - Shortcuts (issue #61)

    /// Sets a preset's shortcut, stealing the combo from every other holder: last save wins.
    func commitShortcut(_ shortcut: KeyboardShortcut?, forPresetID id: UUID) {
        guard SettingsService.shared.assignPresetShortcut(shortcut, forPresetID: id, presets: &presets) else { return }
        savePresets()
    }

    func updatePreset(id: UUID) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        let existing = presets[index]
        let captured = captureCurrentState(
            name: existing.name, icon: existing.icon,
            includeResolution: existing.includesResolution,
            includeBrightness: existing.includesBrightness,
            includeArrangement: existing.includesArrangement,
            includeImageAdjustment: existing.includesImageAdjustment,
            includeHDR: existing.includesHDR,
            includeConnection: existing.includesConnection,
            includeColor: existing.includesColor,
            includeNightShift: existing.includes(.nightShift),
            includeTrueTone: existing.includes(.trueTone)
        )
        presets[index].displays = DisplayPreset.updatedEntries(old: existing.displays, captured: captured.displays)
        presets[index].nightShift = captured.nightShift
        presets[index].trueTone = captured.trueTone ?? existing.trueTone
        savePresets()
        activePresetID = id
    }

    /// Identity updates directly; a capture is dropped or re-captured only when its inclusion changed, so a
    /// rename keeps stored values.
    func editPreset(id: UUID, name: String, icon: String, colorName: String?,
                    captures: Set<PresetCapture>) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        presets[index].name = name
        presets[index].icon = icon
        presets[index].colorName = colorName
        savePresets()
        for capture in PresetCapture.allCases
        where presets[index].includes(capture) != captures.contains(capture) {
            setCapture(id: id, capture, included: captures.contains(capture))
        }
    }

    /// Off drops the stored value (nil, so apply skips it); on re-captures the live value, impossible for
    /// an offline display.
    func setCapture(id: UUID, _ capture: PresetCapture, included: Bool) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        if capture == .nightShift || capture == .trueTone {
            let effects = CoreBrightnessService.shared
            if capture == .nightShift {
                presets[index].nightShift = included ? effects.nightShiftEnabled : nil
            } else {
                presets[index].trueTone = included ? effects.trueToneSetting : nil
            }
            savePresets()
            if activePresetID == id { activePresetID = nil }
            return
        }
        let displays = DisplayManagerAccessor.shared.displays
        presets[index].displays = presets[index].displays.map { entry in
            var e = entry
            guard included else {
                e.clear(capture)
                return e
            }
            if capture == .connection, PhysicalDisplayToggleService.shared.isDisconnected(uuid: entry.displayUUID) {
                e.connected = false
                return e
            }
            if capture == .connection,
               let config = VirtualDisplayService.shared.configs.first(where: { entry.matchesDisplay(uuid: $0.displayUUID) }),
               !VirtualDisplayService.shared.isActive(config.id) {
                e.connected = false
                return e
            }
            guard let live = displays.first(where: { entry.matchesDisplay(uuid: $0.presetUUID) && $0.isOnline }) else {
                return e
            }
            recapture(capture, from: live, in: displays, into: &e)
            return e
        }
        if capture == .connection, included {
            presets[index].displays += offEntries(excluding: presets[index].displays)
        }
        savePresets()
        if activePresetID == id { activePresetID = nil }
    }

    private func recapture(_ capture: PresetCapture, from live: DisplayInfo, in displays: [DisplayInfo],
                           into e: inout DisplayPresetEntry) {
        switch capture {
        case .resolution:
            let mode = live.currentDisplayMode
            e.width = mode?.width ?? live.pixelWidth
            e.height = mode?.height ?? live.pixelHeight
            e.isHiDPI = mode?.isHiDPI ?? false
            e.refreshRate = mode?.refreshRate
        case .brightness:
            e.brightness = live.brightness / 100.0
        case .arrangement:
            e.arrangementX = live.bounds.origin.x
            e.arrangementY = live.bounds.origin.y
            e.mirrorSourceUUID = mirrorSourceUUID(of: live, in: displays)
        case .imageAdjustment:
            e.imageAdjustment = imageAdjustment(of: live)
        case .hdr:
            e.hdr = hdr(of: live)
        case .connection:
            e.connected = true
        case .color:
            e.color = color(of: live)
        case .nightShift, .trueTone:
            break  // setCapture stores it on the preset
        }
    }

    // MARK: - Apply

    func applyPreset(_ preset: DisplayPreset) async {
        guard !isApplying else { return }
        isApplying = true
        applyingPresetID = preset.id
        defer {
            isApplying = false
            applyingPresetID = nil
        }

        applyFailure = nil
        var refused: [PresetApplyFailure.Refusal] = []
        defer {
            if let failure = applyFailure {
                clearErrorLater { [self] in if applyFailure == failure { applyFailure = nil } }
            }
        }

        await unmirrorBeforeReconfigure(of: preset)

        guard let displays = await applyConnection(of: preset, refused: &refused) else {
            activePresetID = nil
            applyFailure = .init(presetID: preset.id, refusals: [])
            return
        }

        let onlineUUIDs = Set(displays.filter(\.isOnline).map {
            CrispVirtualDisplayIdentity.canonicalUUID($0.presetUUID)
        })

        for entry in preset.displays {
            guard let display = displays.first(where: { entry.matchesDisplay(uuid: $0.presetUUID) }),
                  display.isOnline else { continue }
            let displayID = display.displayID
            let mirrorsAnother = entry.stableMirrorSourceUUID.map {
                !$0.isEmpty && $0 != entry.stableDisplayUUID && onlineUUIDs.contains($0)
            } ?? false

            // Resolution applies only when included, and not for a display that will mirror another
            // (mirroring adopts the master's).
            if !mirrorsAnother, let w = entry.width, let h = entry.height,
               await !applyResolution(of: entry, width: w, height: h, to: display) {
                refused.append(.size(display: display.name, width: w, height: h))
            }

            // Before brightness: a reference preset fixes the panel's brightness.
            applyColor(entry.color, to: display)

            // After the mode, as the disconnect restore does, and before brightness:
            // the switch moves brightness between DDC and software dimming.
            if let hdr = entry.hdr, BrightnessBoostService.shared.isHDREnabled(for: display) != hdr {
                await BrightnessBoostService.shared.setHDRPreference(hdr, for: display)
            }

            if let brightness = entry.brightness {
                BrightnessService.shared.setBrightnessSmooth(
                    brightness * 100.0,
                    for: display,
                    isAutoAdjust: false,
                    duration: 0.5
                )
            }

            // Int(exactly:) is nil for NaN, infinity and out-of-range values, where Int() traps.
            // Skip positioning displays that will mirror another so WindowServer keeps them mirrored.
            if !mirrorsAnother,
               let x = entry.arrangementX.flatMap({ Int(exactly: $0.rounded()) }),
               let y = entry.arrangementY.flatMap({ Int(exactly: $0.rounded()) }) {
                _ = await ArrangementService.shared.setPosition(
                    x: x, y: y, for: displayID
                )
            }

            if let adjustment = entry.imageAdjustment {
                GammaService.shared.set(adjustment, for: display, fade: 0.5)
            }
        }

        await applyVirtualRefreshRates(of: preset, displays: displays)
        await applyMirroring(of: preset, displays: displays)
        applyNightShift(preset.nightShift)
        applyTrueTone(preset.trueTone)
        // A display that is not connected is skipped and is no failure; a size a display did not take is,
        // and so is a display that stayed on.
        if refused.isEmpty {
            activePresetID = preset.id
        } else {
            activePresetID = nil
            applyFailure = .init(presetID: preset.id, refusals: refused)
        }
    }

    /// False when the display did not take the size: no such mode, a failed mode set, or a mirror that failed.
    private func applyResolution(of entry: DisplayPresetEntry, width w: Int, height h: Int, to display: DisplayInfo) async -> Bool {
        let displayID = display.displayID
        guard let route = entry.resolutionRoute(
            modes: display.availableModes.map { ($0.width, $0.height, $0.isHiDPI) },
            mirrorStops: MirroredModeService.beyondCapStops(for: display)
        ) else { return true }
        Self.log.info("display \(displayID): \(w)x\(h) hiDPI \(entry.isHiDPI ?? false), route \(String(describing: route), privacy: .public)")
        switch route {
        case .mode(let index):
            MirroredModeService.shared.forgetSaved(for: display)
            let candidate = display.availableModes[index]
            // The rate the preset saved, else the current one: the first mode of a size
            // can have another rate, and a monitor goes dark while it changes rate.
            let preferredRate = VirtualDisplayService.shared.configuredRefreshRate(for: displayID)
                ?? entry.refreshRate ?? display.currentDisplayMode?.refreshRate
            let mode = display.availableModes.first(where: { mode in
                mode.width == candidate.width && mode.height == candidate.height
                    && mode.isHiDPI == candidate.isHiDPI
                    && preferredRate.map { abs($0 - mode.refreshRate) < 0.5 } == true
            }) ?? candidate
            let currentMode = preferredRate == nil
                ? display.currentDisplayMode : DisplayMode.currentMode(for: displayID)
            let alreadyActive = currentMode?.width == mode.width
                && currentMode?.height == mode.height
                && currentMode?.isHiDPI == mode.isHiDPI
                && (preferredRate == nil || abs((currentMode?.refreshRate ?? 0) - mode.refreshRate) < 0.5)
            if alreadyActive { return true }
            // Unmirror first (#65) or WindowServer redirects the change to the
            // virtual source; a failed unmirror leaves the resolution alone.
            if MirroredModeService.shared.isActive(for: displayID),
               await !MirroredModeService.shared.restore(display: display) { return false }
            guard await ResolutionService.shared.setDisplayMode(mode, for: displayID) else { return false }
            // refreshDisplays() does not re-read the mode of present displays: write it
            // back (as the manual switch does) or the panel shows the old one.
            display.currentDisplayMode = mode
            return true
        case .mirror:
            // A beyond-cap size (#65) never enumerates on the physical panel;
            // mirror mode is the only route there.
            return await MirroredModeService.shared.apply(display: display, width: w, height: h)
        case .unavailable:
            return false
        }
    }

    /// Breaks hardware mirrors that would block a disconnect or mode change; skips Crisp's #65 beyond-cap
    /// mirrors (MirroredModeService).
    private func unmirrorBeforeReconfigure(of preset: DisplayPreset) async {
        let displays = DisplayManagerAccessor.shared.displays
        let virtual = VirtualDisplayService.shared
        let toggle = PhysicalDisplayToggleService.shared
        let inactiveVirtual = virtual.configs.filter { !virtual.isActive($0.id) }.map(\.displayUUID)
        let connPlan = preset.connectionPlan(
            online: Set(displays.filter(\.isOnline).map(\.presetUUID)),
            disconnected: Set(toggle.disconnected.map(\.uuid) + inactiveVirtual)
        )
        let disconnecting = Set(connPlan.disconnect)
        let currentMirrors = currentHardwareMirrors(in: displays)

        for display in displays where display.isOnline {
            let uuid = CrispVirtualDisplayIdentity.canonicalUUID(display.presetUUID)
            guard let sourceUUID = currentMirrors[uuid] else { continue }
            let entry = preset.displays.first { $0.matchesDisplay(uuid: uuid) }
            let desired = entry?.stableMirrorSourceUUID
            let shouldBreak = disconnecting.contains(uuid)
                || disconnecting.contains(sourceUUID)
                || (desired != nil && desired != sourceUUID)
            if shouldBreak {
                _ = await MirrorService.shared.disableMirror(displayID: display.displayID)
            }
        }
    }

    private func applyMirroring(of preset: DisplayPreset, displays: [DisplayInfo]) async {
        let onlineDisplays = displays.filter(\.isOnline)
        let onlineUUIDs = Set(onlineDisplays.map(\.presetUUID))
        let plan = preset.mirrorPlan(
            online: onlineUUIDs,
            currentMirrors: currentHardwareMirrors(in: onlineDisplays)
        )
        let byUUID = Dictionary(
            onlineDisplays.map { (CrispVirtualDisplayIdentity.canonicalUUID($0.presetUUID), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for uuid in plan.unmirror {
            guard let display = byUUID[uuid] else { continue }
            if await MirrorService.shared.disableMirror(displayID: display.displayID) {
                display.currentDisplayMode = DisplayMode.currentMode(for: display.displayID)
            }
        }
        for link in plan.mirror {
            guard let target = byUUID[link.targetUUID],
                  let source = byUUID[link.sourceUUID] else { continue }
            if await MirrorService.shared.enableMirror(source: source.displayID, target: target.displayID) {
                target.currentDisplayMode = DisplayMode.currentMode(for: target.displayID)
            }
        }
    }

    /// The hardware mirror master's preset UUID, or empty when unmirrored or mirrored only by Crisp's #65
    /// helper.
    private func mirrorSourceUUID(of display: DisplayInfo, in displays: [DisplayInfo]) -> String {
        if MirroredModeService.shared.isActive(for: display.displayID) { return "" }
        guard let sourceID = MirrorService.shared.mirrorSource(for: display.displayID),
              let source = displays.first(where: { $0.displayID == sourceID }) else { return "" }
        return CrispVirtualDisplayIdentity.canonicalUUID(source.presetUUID)
    }

    private func currentHardwareMirrors(in displays: [DisplayInfo]) -> [String: String] {
        var result: [String: String] = [:]
        for display in displays where display.isOnline {
            let source = mirrorSourceUUID(of: display, in: displays)
            if !source.isEmpty {
                result[CrispVirtualDisplayIdentity.canonicalUUID(display.presetUUID)] = source
            }
        }
        return result
    }

    private func applyNightShift(_ nightShift: Bool?) {
        let effects = CoreBrightnessService.shared
        if let nightShift, effects.nightShiftAvailable, effects.nightShiftEnabled != nightShift {
            effects.setNightShift(nightShift)
        }
    }

    /// Compared with a live read: macOS does not tell Crisp when True Tone changes elsewhere.
    private func applyTrueTone(_ trueTone: Bool?) {
        let effects = CoreBrightnessService.shared
        if let trueTone, let current = effects.trueToneSetting, current != trueTone {
            effects.setTrueTone(trueTone)
        }
    }

    private func applyVirtualRefreshRates(of preset: DisplayPreset, displays: [DisplayInfo]) async {
        for display in displays where display.isOnline {
            guard VirtualDisplayService.shared.isVirtualDisplay(display.displayID),
                  preset.displays.contains(where: {
                      $0.matchesDisplay(uuid: display.presetUUID) && ($0.width != nil || $0.connected == true)
                  }) else { continue }
            await VirtualDisplayService.shared.applyConfiguredRefreshRate(for: display.displayID)
            display.currentDisplayMode = DisplayMode.currentMode(for: display.displayID)
        }
    }

    /// Turns displays on and off first (#211), so the other settings land on the saved display set; returns
    /// the display list after.
    private func applyConnection(
        of preset: DisplayPreset, refused: inout [PresetApplyFailure.Refusal]
    ) async -> [DisplayInfo]? {
        let toggle = PhysicalDisplayToggleService.shared
        let virtual = VirtualDisplayService.shared
        let virtualConfigs = Dictionary(uniqueKeysWithValues: virtual.configs.map { ($0.displayUUID, $0) })
        let displays = DisplayManagerAccessor.shared.displays
        let inactiveVirtual = virtual.configs.filter { !virtual.isActive($0.id) }.map(\.displayUUID)
        let plan = preset.connectionPlan(
            online: Set(displays.filter(\.isOnline).map(\.presetUUID)),
            disconnected: Set(toggle.disconnected.map(\.uuid) + inactiveVirtual)
        )
        // Reconnects first, so a swap never trips the last-screen guard.
        for uuid in plan.reconnect {
            if let config = virtualConfigs[uuid] {
                guard await virtual.setActive(true, configID: config.id) else { return nil }
            } else {
                _ = await InputSwitchService.shared.reconnect(uuid: uuid)
            }
        }
        for uuid in plan.disconnect {
            if let config = virtualConfigs[uuid] {
                guard await virtual.setActive(false, configID: config.id) else { return nil }
                continue
            }
            guard let display = displays.first(where: { $0.displayUUID == uuid }) else { continue }
            // The other settings still apply.
            if case .failure(let error) = await toggle.disconnect(display, fromPreset: true) {
                var lastScreen = false
                if case .wouldLeaveNoActiveDisplay = error { lastScreen = true }
                refused.append(.stayedOn(display: display.name, lastScreen: lastScreen))
            }
        }
        toggle.displayManager?.refreshDisplays()
        let refreshed = DisplayManagerAccessor.shared.displays
        // refreshDisplays loads a returning display's modes in the background; the
        // resolution below needs them now.
        for display in refreshed where plan.reconnect.contains(display.displayUUID)
            || virtual.isVirtualDisplay(display.displayID) {
            await display.loadDetails()
        }
        return refreshed
    }

    // MARK: - Capture

    /// Snapshots the online displays into a new preset; an excluded attribute is stored nil and left alone
    /// on apply.
    func captureCurrentState(name: String, icon: String,
                             includeResolution: Bool = true,
                             includeBrightness: Bool = true,
                             includeArrangement: Bool = true,
                             includeImageAdjustment: Bool = false,
                             includeHDR: Bool = false,
                             includeConnection: Bool = false,
                             includeColor: Bool = false,
                             includeNightShift: Bool = false,
                             includeTrueTone: Bool = false) -> DisplayPreset {
        let displays = DisplayManagerAccessor.shared.displays
        var entries: [DisplayPresetEntry] = displays.compactMap { display in
            guard display.isOnline else { return nil }
            let mode = display.currentDisplayMode
            return DisplayPresetEntry(
                displayUUID: display.presetUUID,
                width: includeResolution ? (mode?.width ?? display.pixelWidth) : nil,
                height: includeResolution ? (mode?.height ?? display.pixelHeight) : nil,
                isHiDPI: includeResolution ? (mode?.isHiDPI ?? false) : nil,
                refreshRate: includeResolution ? mode?.refreshRate : nil,
                brightness: includeBrightness ? display.brightness / 100.0 : nil,
                arrangementX: includeArrangement ? display.bounds.origin.x : nil,
                arrangementY: includeArrangement ? display.bounds.origin.y : nil,
                imageAdjustment: includeImageAdjustment ? imageAdjustment(of: display) : nil,
                hdr: includeHDR ? hdr(of: display) : nil,
                connected: includeConnection ? true : nil,
                color: includeColor ? color(of: display) : nil,
                mirrorSourceUUID: includeArrangement ? mirrorSourceUUID(of: display, in: displays) : nil
            )
        }
        if includeConnection { entries += offEntries(excluding: entries) }
        var preset = DisplayPreset(name: name, icon: icon, displays: entries)
        if includeNightShift { preset.nightShift = CoreBrightnessService.shared.nightShiftEnabled }
        if includeTrueTone { preset.trueTone = CoreBrightnessService.shared.trueToneSetting }
        return preset
    }

    private func offEntries(excluding entries: [DisplayPresetEntry]) -> [DisplayPresetEntry] {
        var result = PhysicalDisplayToggleService.shared.disconnected
            .filter { record in !entries.contains { $0.matchesDisplay(uuid: record.uuid) } }
            .map { DisplayPresetEntry(displayUUID: $0.uuid, connected: false) }
        let virtual = VirtualDisplayService.shared
        let recorded = Set((entries + result).map(\.stableDisplayUUID))
        result += virtual.configs
            .filter { !virtual.isActive($0.id) && !recorded.contains($0.displayUUID) }
            .map { DisplayPresetEntry(displayUUID: $0.displayUUID, connected: false) }
        return result
    }

    private func imageAdjustment(of display: DisplayInfo) -> GammaAdjustment {
        var adjustment = GammaService.shared.loadSavedState(for: display) ?? GammaAdjustment()
        adjustment.isPaused = false
        return adjustment
    }

    private func hdr(of display: DisplayInfo) -> Bool? {
        let boost = BrightnessBoostService.shared
        return boost.isEligibleForHDRToggle(display) ? boost.isHDREnabled(for: display) : nil
    }

    /// A display's color as the card shows it (#226): the active reference preset, else the ICC profile.
    private func color(of display: DisplayInfo) -> PresetColor? {
        let presets = DisplayPresetService.shared.presets(for: display.displayID)
        guard presets.isEmpty else {
            let active = DisplayPresetService.shared.activePresetIndex(for: display.displayID)
            return presets.first { $0.index == active }.map { .referencePreset(index: $0.index, name: $0.name) }
        }
        return ColorProfileService.shared.currentProfileURL(for: display.displayID)
            .map { .profile(path: $0.path) }
    }

    private func applyColor(_ color: PresetColor?, to display: DisplayInfo) {
        guard let color else { return }
        let displayID = display.displayID
        switch color {
        case .referencePreset(let index, let name):
            let service = DisplayPresetService.shared
            guard let target = PresetColor.referencePresetIndex(
                index: index, name: name,
                in: service.presets(for: displayID).map { ($0.index, $0.name) }
            ) else {
                Self.log.info("display \(displayID): reference preset \(index) \(name, privacy: .public) is gone")
                return
            }
            if service.activePresetIndex(for: displayID) != target {
                service.setActivePreset(index: target, for: displayID)
            }
        case .profile(let path):
            guard ColorProfileService.shared.currentProfileURL(for: displayID)?.path != path else { return }
            guard let profile = ICCProfile(url: URL(fileURLWithPath: path)) else {
                Self.log.info("display \(displayID): color profile \(path, privacy: .public) is gone")
                return
            }
            ColorProfileService.shared.setProfile(profile, for: displayID)
        }
    }

    /// Whether any online display has the HDR row: the save form shows the HDR capture only then.
    var anyHDRDisplay: Bool {
        DisplayManagerAccessor.shared.displays.contains { $0.isOnline && hdr(of: $0) != nil }
    }

    var anyImageAdjustment: Bool {
        DisplayManagerAccessor.shared.displays.contains { $0.isOnline && !imageAdjustment(of: $0).isNeutral }
    }

}

/// A preset apply that was not complete. No `refusals` means the display connections failed, and nothing
/// after them was applied.
struct PresetApplyFailure: Equatable {
    enum Refusal: Equatable {
        case size(display: String, width: Int, height: Int)
        case stayedOn(display: String, lastScreen: Bool)

        var panelText: String {
            switch self {
            case .size(let display, let width, let height):
                // The size as text: a number in a localized string gets a thousands separator.
                return String(localized: "\(display) did not take \("\(width) × \(height)").")
            // Not "the only active display": one of Crisp's virtual displays can be on beside it.
            case .stayedOn(let display, true):
                return String(localized: "\(display) stays on, because no other screen is on.")
            case .stayedOn(let display, false):
                return String(localized: "\(display) could not be turned off.")
            }
        }

        var controlText: String {
            switch self {
            case .size(let display, let width, let height): return "\(display) did not take \(width)x\(height)"
            case .stayedOn(let display, true): return "\(display) stays on, because no other screen is on"
            case .stayedOn(let display, false): return "\(display) could not be turned off"
            }
        }
    }
    let presetID: UUID
    let refusals: [Refusal]

    var panelText: String {
        guard !refusals.isEmpty else { return String(localized: "A display could not be turned on or off. The preset is not applied.") }
        return (refusals.map(\.panelText) + [String(localized: "The rest is applied.")]).joined(separator: " ")
    }

    /// crispctl's errors are English.
    var controlText: String {
        guard !refusals.isEmpty else { return "could not apply the preset's display connections" }
        return refusals.map(\.controlText).joined(separator: "; ") + "; the rest of the preset is applied"
    }
}
