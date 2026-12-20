import Foundation
import CoreGraphics
import os.log

/// Manages display configuration presets: save, load, and one-click apply.
@MainActor
final class PresetService: ObservableObject, @unchecked Sendable {
    static let shared = PresetService()
    private static let log = Logger(subsystem: "com.crisp.app", category: "preset")

    @Published var presets: [DisplayPreset] = []
    @Published var isApplying: Bool = false
    @Published var applyingPresetID: UUID? = nil

    /// Preset the user last applied. Shown as checked in the UI until any manual
    /// brightness/resolution/arrangement change invalidates it. Session-only.
    @Published var activePresetID: UUID? = nil

    /// Called by services when the user manually changes something a preset controls.
    func noteManualChange() {
        guard !isApplying else { return }
        if activePresetID != nil { activePresetID = nil }
    }

    /// A display turned on or off outside a preset: only a preset that controls
    /// connection (#211) stops being the active one.
    func noteConnectionChange() {
        guard let id = activePresetID, presets.first(where: { $0.id == id })?.includesConnection == true else { return }
        noteManualChange()
    }

    /// Night Shift switched in Crisp outside a preset: only a preset that controls it stops
    /// being the active one, so the switch does not uncheck presets it never touched.
    func noteNightShiftChange() {
        guard let id = activePresetID, presets.first(where: { $0.id == id })?.nightShift != nil else { return }
        noteManualChange()
    }

    private let filename = "presets.json"

    private init() {
        loadPresets()
    }

    // MARK: - Persistence

    func loadPresets() {
        presets = SettingsService.shared.load([DisplayPreset].self, filename: filename) ?? []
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

    /// Sets a preset's shortcut, stealing the combo from every other holder
    /// (other presets and the static Toggle HiDPI action): last save wins.
    func commitShortcut(_ shortcut: KeyboardShortcut?, forPresetID id: UUID) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        if let shortcut {
            for i in presets.indices where presets[i].id != id
                && presets[i].shortcut?.sameKeys(as: shortcut) == true {
                presets[i].shortcut = nil
            }
            if SettingsService.shared.hidpiShortcut?.sameKeys(as: shortcut) == true {
                SettingsService.shared.hidpiShortcut = nil
            }
        }
        presets[index].shortcut = shortcut
        savePresets()
    }

    /// The static Toggle HiDPI action recorded a combo: steal it from any preset
    /// holding it, then re-register. Call after storing the new static combo.
    func stealShortcutFromPresets(_ shortcut: KeyboardShortcut) {
        var changed = false
        for i in presets.indices where presets[i].shortcut?.sameKeys(as: shortcut) == true {
            presets[i].shortcut = nil
            changed = true
        }
        if changed {
            savePresets()  // persists and syncs
        } else {
            HotkeyService.shared.syncRegistrations()  // still need the new static hotkey
        }
    }

    /// Overwrites a user preset with the current display state (name, icon, and
    /// which attributes it controls are kept).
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
            includeNightShift: existing.includes(.nightShift)
        )
        presets[index].displays = captured.displays
        presets[index].nightShift = captured.nightShift
        savePresets()
        // The preset now matches the current state by definition.
        activePresetID = id
    }

    /// Identity (name/icon/color) updates directly; a capture is only dropped or
    /// re-captured when its inclusion actually changed, so captures left alone keep
    /// their stored values across a rename.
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

    /// Turning a capture off drops its stored value (nil, so apply skips it); turning it
    /// back on re-captures the live value. An offline display can't be re-captured.
    func setCapture(id: UUID, _ capture: PresetCapture, included: Bool) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        if capture == .nightShift {
            presets[index].nightShift = included ? CoreBrightnessService.shared.nightShiftEnabled : nil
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
        // What the preset controls changed; it no longer cleanly represents the
        // last-applied state.
        if activePresetID == id { activePresetID = nil }
    }

    /// Stores a display's live value for one capture in its preset entry.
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
        case .nightShift:
            break  // setCapture stores it on the preset
        }
    }

    // MARK: - Apply

    /// Applies a preset: for each entry, finds the matching display and applies settings.
    func applyPreset(_ preset: DisplayPreset) async {
        guard !isApplying else { return }
        isApplying = true
        applyingPresetID = preset.id
        defer {
            isApplying = false
            applyingPresetID = nil
        }

        await unmirrorBeforeReconfigure(of: preset)

        guard let displays = await applyConnection(of: preset) else {
            activePresetID = nil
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

            // Resolution applies only when the preset includes it (width present); skipped
            // for displays that will mirror another because mirroring adopts the master's resolution.
            if !mirrorsAnother,
               let w = entry.width, let h = entry.height, let route = entry.resolutionRoute(
                modes: display.availableModes.map { ($0.width, $0.height, $0.isHiDPI) },
                mirrorStops: MirroredModeService.beyondCapStops(for: display)
            ) {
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
                    if !alreadyActive {
                        // Unmirror first (#65) or WindowServer redirects the change to the
                        // virtual source; a failed unmirror leaves the resolution alone.
                        var unmirrored = true
                        if MirroredModeService.shared.isActive(for: displayID) {
                            unmirrored = await MirroredModeService.shared.restore(display: display)
                        }
                        if unmirrored, await ResolutionService.shared.setDisplayMode(mode, for: displayID) {
                            // refreshDisplays() doesn't re-read the current mode for
                            // already-present displays, so write it back here (as the manual
                            // switch does) or the panel keeps showing the old resolution.
                            display.currentDisplayMode = mode
                        }
                    }
                case .mirror:
                    // A beyond-cap size (#65) never enumerates on the physical panel;
                    // mirror mode is the only route there.
                    await MirroredModeService.shared.apply(display: display, width: w, height: h)
                case .unavailable:
                    break
                }
            }

            // Before brightness: a reference preset fixes the panel's brightness.
            applyColor(entry.color, to: display)

            // After the mode, as the disconnect restore does, and before brightness:
            // the switch moves brightness between DDC and software dimming.
            if let hdr = entry.hdr, BrightnessBoostService.shared.isHDREnabled(for: display) != hdr {
                await BrightnessBoostService.shared.setHDRPreference(hdr, for: display)
            }

            // Convert 0.0-1.0 to the 0-100 range BrightnessService uses; fades over 0.5s
            // instead of snapping.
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
        activePresetID = preset.id
        // DisplayManager is not a singleton; callers with a DisplayManager ref can call refreshDisplays().
    }

    /// Breaks hardware mirrors that would block disconnecting a master or changing a display's
    /// mode/master. Skips Crisp's internal #65 beyond-cap mirrors (handled by MirroredModeService).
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

    /// Returns the hardware mirror master's canonical preset UUID, or "" when unmirrored (or when
    /// mirrored only by Crisp's internal #65 beyond-cap HiDPI helper).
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

    /// Night Shift is one setting for the whole Mac, so it is applied once per preset.
    private func applyNightShift(_ nightShift: Bool?) {
        let effects = CoreBrightnessService.shared
        if let nightShift, effects.nightShiftAvailable, effects.nightShiftEnabled != nightShift {
            effects.setNightShift(nightShift)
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

    /// Turns displays on and off before the other settings (#211), so those land on the
    /// display set the preset was saved with. Returns the display list after the change.
    private func applyConnection(of preset: DisplayPreset) async -> [DisplayInfo]? {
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
            // A refusal (last active display) leaves it on; the other settings still apply.
            _ = await toggle.disconnect(display, fromPreset: true)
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

    /// Snapshots all current online displays into a new preset. The include
    /// flags decide which attributes the preset controls; an excluded attribute
    /// is stored as nil and won't be touched on apply.
    func captureCurrentState(name: String, icon: String,
                             includeResolution: Bool = true,
                             includeBrightness: Bool = true,
                             includeArrangement: Bool = true,
                             includeImageAdjustment: Bool = false,
                             includeHDR: Bool = false,
                             includeConnection: Bool = false,
                             includeColor: Bool = false,
                             includeNightShift: Bool = false) -> DisplayPreset {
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
        return preset
    }

    /// A display Crisp disconnected, not already in `entries`, stores only that it is off.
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

    /// A display's Image Adjustment as a preset stores it: the saved values without
    /// pause, neutral when it has none.
    private func imageAdjustment(of display: DisplayInfo) -> GammaAdjustment {
        var adjustment = GammaService.shared.loadSavedState(for: display) ?? GammaAdjustment()
        adjustment.isPaused = false
        return adjustment
    }

    /// The HDR switch as a preset stores it; nil for a display without the HDR row.
    private func hdr(of display: DisplayInfo) -> Bool? {
        let boost = BrightnessBoostService.shared
        return boost.isEligibleForHDRToggle(display) ? boost.isHDREnabled(for: display) : nil
    }

    /// A display's color as the card shows it (#226): the active reference preset on a display
    /// that has them, else the ICC profile; nil when neither reads.
    private func color(of display: DisplayInfo) -> PresetColor? {
        let presets = DisplayPresetService.shared.presets(for: display.displayID)
        guard presets.isEmpty else {
            let active = DisplayPresetService.shared.activePresetIndex(for: display.displayID)
            return presets.first { $0.index == active }.map { .referencePreset(index: $0.index, name: $0.name) }
        }
        return ColorProfileService.shared.currentProfileURL(for: display.displayID)
            .map { .profile(path: $0.path) }
    }

    /// Sets a saved color, skipping a reference preset or profile file that is gone.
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

    /// Whether any online display has an Image Adjustment: the save form's default
    /// for including it, so a preset only controls it when there is something to keep.
    var anyImageAdjustment: Bool {
        DisplayManagerAccessor.shared.displays.contains { $0.isOnline && !imageAdjustment(of: $0).isNeutral }
    }

    /// Returns the preset ID that matches the current display state, if any.
    func currentPresetMatch() -> UUID? {
        let displays = DisplayManagerAccessor.shared.displays
        let virtual = VirtualDisplayService.shared
        let disconnected = Set((PhysicalDisplayToggleService.shared.disconnected.map(\.uuid)
            + virtual.configs.filter { !virtual.isActive($0.id) }.map(\.displayUUID))
            .map(CrispVirtualDisplayIdentity.canonicalUUID))
        let currentMirrors = currentHardwareMirrors(in: displays)
        for preset in presets {
            // Match is resolution-defined; brightness/arrangement-only presets don't participate.
            guard preset.includesResolution else { continue }
            let matches = preset.displays.allSatisfy { entry in
                if entry.connected == false { return disconnected.contains(entry.stableDisplayUUID) }
                guard let display = displays.first(where: { entry.matchesDisplay(uuid: $0.presetUUID) }),
                      display.isOnline else { return false }
                if let desiredMirror = entry.stableMirrorSourceUUID {
                    let actualMirror = currentMirrors[entry.stableDisplayUUID] ?? ""
                    guard actualMirror == desiredMirror else { return false }
                    if !desiredMirror.isEmpty { return true }
                }
                // Entry without a resolution doesn't gate on it
                guard let w = entry.width, let h = entry.height else { return true }
                let mode = display.currentDisplayMode
                return mode?.width == w && mode?.height == h
            }
            if matches && !preset.displays.isEmpty { return preset.id }
        }
        return nil
    }

}
