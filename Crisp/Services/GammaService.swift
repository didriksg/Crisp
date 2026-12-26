import AppKit
import CoreGraphics
@preconcurrency import ColorSync

extension Notification.Name {
    /// Posted by GammaService.set with the display UUID as object, so an open Image Adjustment view sees outside changes.
    static let crispGammaAdjustmentDidChange = Notification.Name("crisp.gammaAdjustmentDidChange")
}

final class GammaService: @unchecked Sendable {
    static let shared = GammaService()
    private let adjustmentsLock = NSLock()

    private init() {
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            for displayID in CGHelpers.onlineDisplays() {
                let size = 256
                var r = (0..<size).map { CGGammaValue($0) / CGGammaValue(size - 1) }
                var g = r; var b = r
                CGSetDisplayTransferByTable(displayID, UInt32(size), &r, &g, &b)
            }
        }
        observeProfileChanges()
    }

    /// Reapplies on ColorSync profile changes (#25; docs/brightness-notes.md). No feedback loop: it writes tables, never profiles.
    private func observeProfileChanges() {
        let names = [
            kColorSyncDeviceProfilesNotification,
            kColorSyncDisplayDeviceProfilesNotification
        ].compactMap { $0?.takeUnretainedValue() as String? }
        for name in names {
            _ = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] _ in
                self?.reapplyAllActive()
            }
        }
        // A profile change on macOS 27.3 posts neither of those, only this one, after the table is reset.
        _ = NotificationCenter.default.addObserver(
            forName: NSScreen.colorSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.reapplyAllActive()
        }
    }

    private func reapplyAllActive() {
        let ids = adjustmentsLock.withLock { Array(activeAdjustments.keys) }
        for id in ids { reapply(for: id) }
        // The software dim is in the same table, so the profile change reset it too.
        for id in CGHelpers.onlineDisplays() where !hasActiveAdjustment(for: id) {
            BrightnessService.shared.reapplySoftwareDim(for: id)
        }
    }

    // MARK: - Active Adjustment Tracking

    private var activeAdjustments: [CGDirectDisplayID: GammaAdjustment] = [:]

    func hasActiveAdjustment(for displayID: CGDirectDisplayID) -> Bool {
        adjustmentsLock.withLock {
            guard let adj = activeAdjustments[displayID] else { return false }
            return !adj.isPaused
        }
    }

    func reapply(for displayID: CGDirectDisplayID) {
        let adj = adjustmentsLock.withLock { activeAdjustments[displayID] }
        guard let adj, !adj.isPaused else { return }
        applyInternal(adj, for: displayID)
    }

    // MARK: - Public API

    func apply(_ adj: GammaAdjustment, for displayID: CGDirectDisplayID) {
        guard !adj.isPaused else { return }
        adjustmentsLock.withLock { activeAdjustments[displayID] = adj }
        applyInternal(adj, for: displayID)
    }

    private func applyInternal(_ adj: GammaAdjustment, for displayID: CGDirectDisplayID) {
        updateSaturation(adj.isPaused ? 0 : adj.saturation, for: displayID)
        if adj.quantizationLevels < 256 {
            applyQuantizedTable(adj, for: displayID)
        } else {
            applyFormula(adj, for: displayID)
        }
    }

    private func updateSaturation(_ value: Double, for displayID: CGDirectDisplayID) {
        Task { @MainActor in SaturationOverlayService.shared.set(value, for: displayID) }
    }

    /// Identity transfer that keeps the stored parameters (pause mode).
    func applyIdentity(for displayID: CGDirectDisplayID) {
        updateSaturation(0, for: displayID)
        adjustmentsLock.withLock {
            if var adj = activeAdjustments[displayID] {
                adj.isPaused = true
                activeAdjustments[displayID] = adj
            }
        }
        // Software dimming shares the table: a dimmed display gets its ramp back (as resetSingleDisplay).
        if let factor = BrightnessService.shared.currentSoftwareBrightness(for: displayID) {
            BrightnessService.shared.setSoftwareBrightness(factor * 100, for: displayID)
            return
        }
        CGSetDisplayTransferByFormula(displayID,
            0.0, 1.0, 1.0,
            0.0, 1.0, 1.0,
            0.0, 1.0, 1.0)
    }

    /// Drops the in-memory adjustment only: display IDs are reused, and a stale entry
    /// would otherwise leak onto whatever display inherits the ID next. The UUID-keyed
    /// persisted copy is untouched; reapplyIfNeeded restores it on reconnect.
    func invalidate(for displayID: CGDirectDisplayID) {
        updateSaturation(0, for: displayID)
        _ = adjustmentsLock.withLock { activeAdjustments.removeValue(forKey: displayID) }
        fades.removeValue(forKey: displayID)?.cancel()
    }

    func restoreColorSync() {
        adjustmentsLock.withLock { activeAdjustments.removeAll() }
        for displayID in CGHelpers.onlineDisplays() {
            resetSingleDisplay(displayID)
        }
    }

    /// Back to a linear table (the vcgt of every factory profile). The user's profile stays: clearing it reverted
    /// their choice at every reset. Software dimming shares the table, so a dimmed display gets its ramp back.
    func resetSingleDisplay(_ displayID: CGDirectDisplayID) {
        updateSaturation(0, for: displayID)
        _ = adjustmentsLock.withLock { activeAdjustments.removeValue(forKey: displayID) }
        if let factor = BrightnessService.shared.currentSoftwareBrightness(for: displayID) {
            BrightnessService.shared.setSoftwareBrightness(factor * 100, for: displayID)
            return
        }
        let size = 256
        var r = (0..<size).map { CGGammaValue($0) / CGGammaValue(size - 1) }
        var g = r; var b = r
        CGSetDisplayTransferByTable(displayID, UInt32(size), &r, &g, &b)
    }

    private var fades: [CGDirectDisplayID: BrightnessAnimator] = [:]

    /// Sets, applies and saves an adjustment. Neutral values clear the saved state and reset the table; paused
    /// values are saved but show identity. With `fade` the display glides there (presets); the saved state and
    /// notification change at once. A new set stops a fade.
    @MainActor
    func set(_ adj: GammaAdjustment, for display: DisplayInfo, fade: TimeInterval = 0) {
        let displayID = display.displayID
        let shown = adjustmentsLock.withLock { activeAdjustments[displayID] }
            .flatMap { $0.isPaused ? nil : $0 } ?? GammaAdjustment()
        fades[displayID]?.cancel()
        if adj.isNeutral {
            clearSavedState(for: display)
        } else {
            saveState(adj, for: display)
        }
        if fade > 0, !adj.isPaused, shown != adj {
            let animator = fades[displayID] ?? BrightnessAnimator()
            fades[displayID] = animator
            // 60 steps a second: a table write takes about 0.06 ms.
            animator.animate(from: 0, to: 1, steps: Int(fade * 60), duration: fade) { [weak self] fraction, isLast in
                guard let self else { return }
                if isLast {
                    self.show(adj, on: displayID)
                } else {
                    self.apply(shown.interpolated(to: adj, fraction: fraction), for: displayID)
                }
            }
        } else {
            show(adj, on: displayID)
        }
        NotificationCenter.default.post(name: .crispGammaAdjustmentDidChange, object: display.displayUUID)
        PresetService.shared.noteManualChange()
    }

    private func show(_ adj: GammaAdjustment, on displayID: CGDirectDisplayID) {
        if adj.isNeutral {
            resetSingleDisplay(displayID)
        } else if adj.isPaused {
            adjustmentsLock.withLock { activeAdjustments[displayID] = adj }
            applyIdentity(for: displayID)
        } else {
            apply(adj, for: displayID)
        }
    }

    // MARK: - Persistence (displayUUID keyed, survives displayID reassignment; issue #32)

    /// Keyed by the display's UUID, not CGDirectDisplayID (#32; docs/brightness-notes.md).
    @MainActor
    func saveState(_ adj: GammaAdjustment, for display: DisplayInfo) {
        let dict: [String: Any] = [
            "saturation": adj.saturation,
            "contrast": adj.contrast,
            "gammaVal": adj.gammaVal,
            "gain": adj.gain,
            "colorTemperature": adj.colorTemperature,
            "rGamma": adj.rGamma, "gGamma": adj.gGamma, "bGamma": adj.bGamma,
            "rGain": adj.rGain, "gGain": adj.gGain, "bGain": adj.bGain,
            "quantizationLevels": adj.quantizationLevels,
            "isInverted": adj.isInverted,
            "isPaused": adj.isPaused
        ]
        UserDefaults.standard.set(dict, forKey: GammaPersistenceKey.uuidKey(for: display.displayUUID))
    }

    @MainActor
    func loadSavedState(for display: DisplayInfo) -> GammaAdjustment? {
        guard let dict = UserDefaults.standard.dictionary(forKey: GammaPersistenceKey.uuidKey(for: display.displayUUID)) else { return nil }
        var adj = GammaAdjustment()
        adj.saturation         = dict["saturation"]         as? Double ?? 0
        adj.contrast           = dict["contrast"]           as? Double ?? 0
        adj.gammaVal           = dict["gammaVal"]           as? Double ?? 0
        adj.gain               = dict["gain"]               as? Double ?? 0
        adj.colorTemperature   = dict["colorTemperature"]   as? Double ?? 0
        adj.rGamma             = dict["rGamma"]             as? Double ?? 0
        adj.gGamma             = dict["gGamma"]             as? Double ?? 0
        adj.bGamma             = dict["bGamma"]             as? Double ?? 0
        adj.rGain              = dict["rGain"]              as? Double ?? 0
        adj.gGain              = dict["gGain"]              as? Double ?? 0
        adj.bGain              = dict["bGain"]              as? Double ?? 0
        adj.quantizationLevels = dict["quantizationLevels"] as? Int    ?? 256
        adj.isInverted         = dict["isInverted"]         as? Bool   ?? false
        adj.isPaused           = dict["isPaused"]           as? Bool   ?? false
        return adj
    }

    @MainActor
    func clearSavedState(for display: DisplayInfo) {
        UserDefaults.standard.removeObject(forKey: GammaPersistenceKey.uuidKey(for: display.displayUUID))
    }

    /// Moves legacy displayID-keyed state onto the UUID key (#32). Idempotent; never overwrites a UUID entry;
    /// skips a legacy key with no live display, since guessing its owner is the bug being fixed.
    @MainActor
    func migrateLegacyStateIfNeeded(for displays: [DisplayInfo]) {
        let defaults = UserDefaults.standard
        let live = displays.map { (id: $0.displayID, uuid: $0.displayUUID) }
        let legacyIDsWithState = Set(live.map(\.id).filter {
            defaults.dictionary(forKey: GammaPersistenceKey.legacyKey(for: $0)) != nil
        })
        guard !legacyIDsWithState.isEmpty else { return }
        for target in GammaPersistenceKey.migrationTargets(liveDisplays: live, legacyDisplayIDsWithSavedState: legacyIDsWithState) {
            guard let legacyDict = defaults.dictionary(forKey: target.legacyKey) else { continue }
            if defaults.dictionary(forKey: target.uuidKey) == nil {
                defaults.set(legacyDict, forKey: target.uuidKey)
            }
            defaults.removeObject(forKey: target.legacyKey)
        }
    }

    /// After wake or reconnect. No-op with no saved state or when paused.
    @MainActor
    func reapplyIfNeeded(for display: DisplayInfo) {
        guard let adj = loadSavedState(for: display), !adj.isPaused else { return }
        let displayID = display.displayID
        adjustmentsLock.withLock { activeAdjustments[displayID] = adj }
        applyInternal(adj, for: displayID)
    }

    // MARK: - Formula mode

    private struct ChannelParams {
        var rLo, rHi, rGam: Double
        var gLo, gHi, gGam: Double
        var bLo, bHi, bGam: Double
    }

    private func applyFormula(_ adj: GammaAdjustment, for displayID: CGDirectDisplayID) {
        let p = channelParams(for: adj)
        // Include the software brightness factor so the two services do not overwrite each other's table. It
        // scales the finished value, not one end of the ramp: Invert swaps the ends, and a dim on the high end
        // alone then did nothing. Above 1 (external boost in HDR) entries rise to the boosted top.
        let brightnessFactor = max(0.05, BrightnessService.shared.currentSoftwareBrightness(for: displayID) ?? 1.0)

        // Built by hand, not via CGSetDisplayTransferByFormula (docs/brightness-notes.md, gamma and software brightness).
        let capacity = 256
        var redTable   = [CGGammaValue](repeating: 0, count: capacity)
        var greenTable = [CGGammaValue](repeating: 0, count: capacity)
        var blueTable  = [CGGammaValue](repeating: 0, count: capacity)
        for i in 0..<capacity {
            let input = Double(i) / Double(capacity - 1)
            func tableValue(lo: Double, hi: Double, gam: Double) -> CGGammaValue {
                CGGammaValue(max(0.0, min(1.0, lo + (hi - lo) * pow(input, gam))) * brightnessFactor)
            }
            redTable[i]   = tableValue(lo: p.rLo, hi: p.rHi, gam: p.rGam)
            greenTable[i] = tableValue(lo: p.gLo, hi: p.gHi, gam: p.gGam)
            blueTable[i]  = tableValue(lo: p.bLo, hi: p.bHi, gam: p.bGam)
        }
        CGSetDisplayTransferByTable(displayID, UInt32(capacity),
                                    &redTable, &greenTable, &blueTable)
    }

    private func channelParams(for adj: GammaAdjustment) -> ChannelParams {
        // Gamma exponent: slider 0 gives 1.0, +100 gives 0.5 (brighter), -100 gives 2.0.
        let globalGammaExp = pow(2.0, -adj.gammaVal / 100.0)
        let rGammaExp = globalGammaExp * pow(2.0, -adj.rGamma / 100.0)
        let gGammaExp = globalGammaExp * pow(2.0, -adj.gGamma / 100.0)
        let bGammaExp = globalGammaExp * pow(2.0, -adj.bGamma / 100.0)

        // Gain: 0 gives 1.0, +100 gives 2.0, -100 gives 0.0.
        let globalGain = max(0.0, 1.0 + adj.gain / 100.0)
        let rGain = max(0.0, globalGain * (1.0 + adj.rGain / 100.0))
        let gGain = max(0.0, globalGain * (1.0 + adj.gGain / 100.0))
        let bGain = max(0.0, globalGain * (1.0 + adj.bGain / 100.0))

        let (tempR, tempG, tempB) = colorTempFactors(adj.colorTemperature)

        let rHiBase = rGain * tempR
        let gHiBase = gGain * tempG
        let bHiBase = bGain * tempB

        // Contrast: +-100% shifts min and max by +-0.4.
        let contrastShift = adj.contrast / 250.0

        var rLo = 0.0 - contrastShift
        var gLo = 0.0 - contrastShift
        var bLo = 0.0 - contrastShift
        var rHi = rHiBase + contrastShift
        var gHi = gHiBase + contrastShift
        var bHi = bHiBase + contrastShift

        if adj.isInverted {
            swap(&rLo, &rHi)
            swap(&gLo, &gHi)
            swap(&bLo, &bHi)
        }

        // No [0,1] clamp here (docs/brightness-notes.md, gamma and software brightness).

        return ChannelParams(
            rLo: rLo, rHi: rHi, rGam: rGammaExp,
            gLo: gLo, gHi: gHi, gGam: gGammaExp,
            bLo: bLo, bHi: bHi, bGam: bGammaExp)
    }

    // MARK: - Color temperature (Tanner Helland algorithm)

    /// Per-channel gains normalised so 6500 K gives (1, 1, 1).
    private func colorTempFactors(_ sliderValue: Double) -> (r: Double, g: Double, b: Double) {
        guard sliderValue != 0.0 else { return (1.0, 1.0, 1.0) }
        // Positive slider is warmer (lower K).
        let kelvin: Double
        if sliderValue > 0 {
            kelvin = 6500.0 - sliderValue / 100.0 * 4500.0  // 6500 K → 2000 K
        } else {
            kelvin = 6500.0 - sliderValue / 100.0 * 5500.0  // 6500 K → 12000 K
        }
        let (r, g, b) = kelvinToRGB(kelvin)
        let (rN, gN, bN) = kelvinToRGB(6500.0)
        return (
            rN > 0 ? r / rN : r,
            gN > 0 ? g / gN : g,
            bN > 0 ? b / bN : b
        )
    }

    private func kelvinToRGB(_ kelvin: Double) -> (Double, Double, Double) {
        let temp = max(1000.0, min(40000.0, kelvin)) / 100.0

        let r: Double
        if temp <= 66 {
            r = 1.0
        } else {
            r = max(0, min(1, 1.292936186 * pow(temp - 60, -0.1332047592)))
        }

        let g: Double
        if temp <= 66 {
            g = max(0, min(1, 0.390081579 * log(temp) - 0.631841444))
        } else {
            g = max(0, min(1, 1.129890861 * pow(temp - 60, -0.0755148492)))
        }

        let b: Double
        if temp >= 66 {
            b = 1.0
        } else if temp <= 19 {
            b = 0.0
        } else {
            b = max(0, min(1, 0.543206789 * log(temp - 10) - 1.196254089))
        }

        return (r, g, b)
    }

    // MARK: - Quantization (table mode)

    private func applyQuantizedTable(_ adj: GammaAdjustment, for displayID: CGDirectDisplayID) {
        let levels = max(2, min(255, adj.quantizationLevels))
        let capacity = 256

        var redTable   = [CGGammaValue](repeating: 0, count: capacity)
        var greenTable = [CGGammaValue](repeating: 0, count: capacity)
        var blueTable  = [CGGammaValue](repeating: 0, count: capacity)

        let p = channelParams(for: adj)
        let brightnessFactor = max(0.05, BrightnessService.shared.currentSoftwareBrightness(for: displayID) ?? 1.0)

        for i in 0..<capacity {
            let input = Double(i) / Double(capacity - 1)

            func tableValue(lo: Double, hi: Double, gam: Double) -> CGGammaValue {
                let raw = lo + (hi - lo) * pow(input, gam)
                let clamped = max(0.0, min(1.0, raw))
                let stepped = floor(clamped * Double(levels)) / Double(levels)
                return CGGammaValue(stepped * brightnessFactor)
            }

            redTable[i]   = tableValue(lo: p.rLo, hi: p.rHi, gam: p.rGam)
            greenTable[i] = tableValue(lo: p.gLo, hi: p.gHi, gam: p.gGam)
            blueTable[i]  = tableValue(lo: p.bLo, hi: p.bHi, gam: p.bGam)
        }

        CGSetDisplayTransferByTable(displayID, UInt32(capacity),
                                    &redTable, &greenTable, &blueTable)
    }
}
