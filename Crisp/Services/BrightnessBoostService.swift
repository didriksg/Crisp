import AppKit
import CoreGraphics

/// Policy for Extra Brightness: which displays can boost, the overlay factor above 100%, the HDR switch
/// boost needs, and the per-display toggle by displayUUID. Also the explicit per-display HDR toggle
/// (private MonitorPanel.framework, dlopen + KVC like DisplayPresetService).
@MainActor
final class BrightnessBoostService {
    static let shared = BrightnessBoostService()

    private var manager: NSObject? { MonitorPanelManager.shared }

    /// Animates DisplayInfo.maxBrightness for the slider range glide and hosts collapseAndDisable, so a rapid
    /// re-enable cancels either.
    private var maxAnimators: [CGDirectDisplayID: BrightnessAnimator] = [:]

    private func animateMaxBrightness(to target: Double, for display: DisplayInfo) {
        let animator = maxAnimators[display.displayID] ?? BrightnessAnimator()
        maxAnimators[display.displayID] = animator
        animator.animate(
            from: display.maxBrightness, to: target,
            steps: max(8, Int(0.2 / 0.008)), duration: 0.2
        ) { [weak display] value, _ in
            display?.maxBrightness = value
        }
    }

    /// Displays in the disable-collapse (collapseAndDisable); syncOverlay skips them so the poll cannot fight it.
    private var collapsingDisplays: Set<CGDirectDisplayID> = []

    /// Re-clamps the overlay factor while boosted: headroom drifts with brightness and thermals with no
    /// notification. Ends when nothing is boosted. See docs/brightness-notes.md (Extra Brightness).
    private var headroomPollTask: Task<Void, Never>?

    /// One pending reconcile: a connect or disconnect storm posts the screen-parameters notification many
    /// times, and each reapplyAll is a full DDC/gamma/overlay pass.
    private var reapplyAfterReconfigTask: Task<Void, Never>?

    /// Auto-disables only after headroom loss persists 1.5s (wall clock), riding out dips in mode-change
    /// storms (docs/brightness-notes.md, Extra Brightness).
    private var headroomLossSince: [CGDirectDisplayID: Date] = [:]

    /// While in the future the poll runs at 16ms, not 500ms, to track the EDR ramp after entering the boost
    /// region (docs/brightness-notes.md, Extra Brightness).
    private var fastPollUntil: Date?
    /// Displays whose factor is above identity; detects first entry into the boost region (arms fastPollUntil).
    private var activeBoostDisplays: Set<CGDirectDisplayID> = []

    private func startHeadroomPollIfNeeded() {
        guard headroomPollTask == nil else { return }
        headroomPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let fast = self.flatMap { s in s.fastPollUntil.map { Date() < $0 } } ?? false
                try? await Task.sleep(nanoseconds: fast ? 16_000_000 : 500_000_000)
                guard let self else { return }
                var anyBoosted = false
                // Also visits enabled displays with no capability now, so the debounced auto-disable can resolve them.
                for display in DisplayManagerAccessor.shared.displays
                where display.maxBrightness > 100 || self.isEnabled(for: display) {
                    anyBoosted = true
                    self.syncOverlay(for: display)
                    guard !display.isBuiltin else { continue }
                    guard self.isEnabled(for: display), self.potentialHeadroom(for: display.displayID) <= 1.05 else {
                        self.headroomLossSince.removeValue(forKey: display.displayID)
                        continue
                    }
                    let since = self.headroomLossSince[display.displayID] ?? Date()
                    self.headroomLossSince[display.displayID] = since
                    if Date().timeIntervalSince(since) >= 1.5 {
                        self.headroomLossSince.removeValue(forKey: display.displayID)
                        await self.setEnabled(false, for: display)
                    }
                }
                if !anyBoosted {
                    self.headroomPollTask = nil
                    return
                }
            }
        }
    }

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    // MARK: - Persistence (displayUUID keyed, survives displayID reassignment)

    private func enabledKey(_ uuid: String) -> String { "crisp.BoostEnabled.\(uuid)" }
    /// Set when boost itself switched an external into HDR, so disabling reverts it; untouched if the user had HDR on.
    private func switchedHDRKey(_ uuid: String) -> String { "crisp.BoostSwitchedHDR.\(uuid)" }

    func isEnabled(for display: DisplayInfo) -> Bool {
        UserDefaults.standard.bool(forKey: enabledKey(display.displayUUID))
    }

    // MARK: - Screen and headroom helpers

    private func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screen(for: displayID)
    }

    /// What the display could do: eligibility and the slider ceiling. 1.0 on SDR-only displays.
    private func potentialHeadroom(for displayID: CGDirectDisplayID) -> Double {
        guard let s = screen(for: displayID) else { return 1.0 }
        return Double(s.maximumPotentialExtendedDynamicRangeColorComponentValue)
    }

    /// What the display can do now (macOS moves it with brightness and thermals): clamps the overlay factor.
    private func currentHeadroom(for displayID: CGDirectDisplayID) -> Double {
        guard let s = screen(for: displayID) else { return 1.0 }
        return Double(s.maximumExtendedDynamicRangeColorComponentValue)
    }

    // MARK: - Eligibility

    /// Boostable: usable EDR headroom (built-in XDR, or an external in HDR), or an external we can switch to HDR.
    func isEligible(_ display: DisplayInfo) -> Bool {
        guard display.isOnline, !VirtualDisplayService.shared.isVirtualDisplay(display.displayID) else { return false }
        if potentialHeadroom(for: display.displayID) > 1.05 { return true }
        if !display.isBuiltin, supportsHDRMode(display.displayID) { return true }
        return false
    }

    /// Live ceiling for automation; unlike DisplayInfo.maxBrightness it is not lowered mid range animation.
    func maximumBrightness(for display: DisplayInfo) -> Double {
        guard isEnabled(for: display), isEligible(display) else { return 100 }
        return BrightnessBoostMath.sliderMax(potentialHeadroom: potentialHeadroom(for: display.displayID))
    }

    /// An accepted CLI set must not be clamped by the remaining range animation.
    func settleMaximumBrightness(_ maximum: Double, for display: DisplayInfo) {
        maxAnimators[display.displayID]?.cancel()
        display.maxBrightness = maximum
    }

    // MARK: - Toggle

    /// Async: switching an external into HDR needs time to settle. False when enabling failed. `revertOwnHDR`
    /// false skips the HDR revert on disable (the explicit HDR-off path switches modes itself).
    @discardableResult
    func setEnabled(_ enabled: Bool, for display: DisplayInfo, revertOwnHDR: Bool = true) async -> Bool {
        let uuid = display.displayUUID
        let request = UUID()
        toggleRequests[display.displayID] = (request, enabled)
        if enabled {
            // Cancel a disable-collapse from a rapid off/on flip and clear its marker.
            BrightnessService.shared.cancelAnimation(for: display.displayID)
            maxAnimators[display.displayID]?.cancel()
            collapsingDisplays.remove(display.displayID)
            var switchedHDRForThisAttempt: (uuid: String, token: UUID)?
            if !display.isBuiltin, potentialHeadroom(for: display.displayID) <= 1.05 {
                guard let targetUUID = uniqueDisplayUUID(for: display),
                      supportsHDRMode(display.displayID) else { return false }
                let requestToken = UUID()
                hdrRequestTokens[display.displayID] = requestToken
                guard setHDRMode(
                    true, for: display, expectedUUID: targetUUID,
                    requestToken: requestToken
                ) else { return false }
                switchedHDRForThisAttempt = (targetUUID, requestToken)
                // Let WindowServer re-sync the display in HDR mode.
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                // Switched again during the settle: this attempt is stale. An off undoes its HDR switch,
                // unless a newer HDR request owns the mode (setHDRMode checks the token).
                if let latest = toggleRequests[display.displayID], latest.id != request {
                    if !latest.enabled {
                        _ = setHDRMode(false, for: display, expectedUUID: targetUUID, requestToken: requestToken)
                    }
                    return latest.enabled
                }
            }
            let potential = potentialHeadroom(for: display.displayID)
            let newMax = BrightnessBoostMath.sliderMax(potentialHeadroom: potential)
            guard newMax > 100 else {
                // No usable headroom: fail quietly and roll back an HDR switch made by THIS attempt (a half-engaged switch
                // leaves HDR rendering into an SDR link). A user-set HDR mode stays.
                if let request = switchedHDRForThisAttempt {
                    _ = setHDRMode(
                        false, for: display, expectedUUID: request.uuid,
                        requestToken: request.token
                    )
                }
                return false
            }
            UserDefaults.standard.set(true, forKey: enabledKey(uuid))
            if switchedHDRForThisAttempt != nil {
                UserDefaults.standard.set(true, forKey: switchedHDRKey(uuid))
            }
            animateMaxBrightness(to: newMax, for: display)
            syncOverlay(for: display)
            return true
        } else {
            let switchedHDR = UserDefaults.standard.bool(forKey: switchedHDRKey(uuid))
            UserDefaults.standard.removeObject(forKey: switchedHDRKey(uuid))
            UserDefaults.standard.set(false, forKey: enabledKey(uuid))
            collapseAndDisable(for: display)
            if revertOwnHDR, switchedHDR, !display.isBuiltin, isHDREnabled(for: display) {
                _ = await setHDRPreference(false, for: display)
            }
            return true
        }
    }

    /// Brightness and maxBrightness glide to 100 from one progress animator (two phases made the thumb drop
    /// then rise; docs/brightness-notes.md). The overlay factor uses the frozen starting max (max0) so it
    /// tracks the thumb.
    private func collapseAndDisable(for display: DisplayInfo) {
        let displayID = display.displayID
        let v0 = display.brightness
        let max0 = display.maxBrightness
        guard abs(v0 - 100) > 0.001 || abs(max0 - 100) > 0.001 else {
            finishDisable(for: display)
            return
        }
        collapsingDisplays.insert(displayID)
        let animator = maxAnimators[displayID] ?? BrightnessAnimator()
        maxAnimators[displayID] = animator
        animator.animate(
            from: 1.0, to: 0.0,
            steps: max(8, Int(0.35 / 0.008)), duration: 0.35
        ) { [weak self, weak display] p, isLast in
            guard let self else { return }
            guard let display else {
                // Deallocated mid-collapse (disconnect): drop the marker so a reused ID is not stuck muted.
                self.collapsingDisplays.remove(displayID)
                self.maxAnimators[displayID]?.cancel()
                return
            }
            // At or below 100 is native range and stays put; only the excess collapses.
            let vEnd = min(v0, 100)
            display.brightness = vEnd + p * (v0 - vEnd)
            display.maxBrightness = 100 + p * (max0 - 100)
            if display.isBuiltin {
                let factor = BrightnessBoostMath.overlayFactor(
                    brightness: display.brightness, sliderMax: max0,
                    currentEDR: self.currentHeadroom(for: displayID),
                    potentialHeadroom: self.potentialHeadroom(for: displayID)
                )
                EDROverlayManager.shared.setFactor(factor, for: displayID)
            } else {
                let factor = BrightnessBoostMath.externalBoostFactor(
                    brightness: display.brightness, sliderMax: max0)
                BrightnessService.shared.setBoostFactor(factor, for: displayID)
            }
            if isLast {
                self.collapsingDisplays.remove(displayID)
                self.finishDisable(for: display)
            }
        }
    }

    private func finishDisable(for display: DisplayInfo) {
        // Close the EDR surface only when everything is static: closing exits EDR mode, and doing it mid-motion flashed.
        let displayID = display.displayID
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !self.isEnabled(for: display) else { return }
            EDROverlayManager.shared.removeOverlay(for: displayID)
        }
    }

    // MARK: - Overlay sync (called on every brightness change)

    /// Applies the overlay factor for the current brightness, clamped to live headroom (BrightnessBoostMath.overlayFactor,
    /// docs/brightness-notes.md).
    func syncOverlay(for display: DisplayInfo) {
        guard display.maxBrightness > 100 else { return }
        // The collapse drives the factor itself; running alongside it (the poll) would fight it.
        guard !collapsingDisplays.contains(display.displayID) else { return }
        if display.isBuiltin {
            let factor = BrightnessBoostMath.overlayFactor(
                brightness: display.brightness,
                sliderMax: display.maxBrightness,
                currentEDR: currentHeadroom(for: display.displayID),
                potentialHeadroom: potentialHeadroom(for: display.displayID)
            )
            EDROverlayManager.shared.setFactor(factor, for: display.displayID)
            // First entry into the boost region arms the fast-poll window for the EDR ramp.
            if factor > 1.001 {
                if activeBoostDisplays.insert(display.displayID).inserted {
                    fastPollUntil = Date().addingTimeInterval(3.0)
                }
            } else {
                activeBoostDisplays.remove(display.displayID)
            }
        } else {
            // Externals boost through the transfer table, not an EDR overlay (BrightnessBoostMath.externalBoostCeiling).
            // Written unconditionally so the poll re-heals the table after an ICC-restore clobber.
            let factor = BrightnessBoostMath.externalBoostFactor(
                brightness: display.brightness, sliderMax: display.maxBrightness)
            BrightnessService.shared.setBoostFactor(factor, for: display.displayID)
        }
        startHeadroomPollIfNeeded()
    }

    // MARK: - Lifecycle

    /// Runs at launch, after wake and on reconfiguration.
    func reapplyAll() {
        syncHDRRouting()
        var anyEnabled = false
        for display in DisplayManagerAccessor.shared.displays where isEnabled(for: display) {
            anyEnabled = true
            guard isEligible(display) else { continue }
            let potential = potentialHeadroom(for: display.displayID)
            let newMax = BrightnessBoostMath.sliderMax(potentialHeadroom: potential)
            // No usable headroom: leave it to the poll's debounced auto-disable; wake and reconfig reads are
            // unreliable single samples.
            guard newMax > 100 else { continue }
            display.maxBrightness = newMax
            syncOverlay(for: display)
        }
        if anyEnabled { startHeadroomPollIfNeeded() }
        EDROverlayManager.shared.rerenderAll()
    }

    /// Quit: HDR mode stays as the user set it (an explicit toggle, see HDRToggleView).
    func prepareForTermination() {
        EDROverlayManager.shared.removeAll()
    }

    /// Drops per-display state so a reused ID cannot inherit it (as BrightnessService.invalidateDDCState;
    /// DisplayManager calls both).
    func invalidate(for displayID: CGDirectDisplayID) {
        maxAnimators[displayID]?.cancel()
        maxAnimators.removeValue(forKey: displayID)
        lastHDRState.removeValue(forKey: displayID)
        headroomLossSince.removeValue(forKey: displayID)
        hdrRequestTokens.removeValue(forKey: displayID)
        toggleRequests.removeValue(forKey: displayID)
        collapsingDisplays.remove(displayID)
        hdrSupportCache.removeValue(forKey: displayID)
        activeBoostDisplays.remove(displayID)
    }

    @objc private func screenParametersChanged() {
        // IDs can be reassigned across a reconfiguration.
        hdrSupportCache.removeAll()
        // Reconcile once after connect/disconnect storms settle (mid-reconfig geometry and headroom reads are
        // garbage); cancel any earlier scheduled one.
        reapplyAfterReconfigTask?.cancel()
        reapplyAfterReconfigTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self.reapplyAll()
        }
    }

    // MARK: - HDR toggle (explicit, per-display)

    /// Externals only (the built-in never shows the HDR row, as in System Settings) that MonitorPanel reports HDR-capable.
    func isEligibleForHDRToggle(_ display: DisplayInfo) -> Bool {
        let displayID = display.displayID
        return CGDisplayIsOnline(displayID) != 0
            && CGDisplayIsBuiltin(displayID) == 0
            && supportsHDRMode(displayID)
    }

    /// Read live from MPDisplay; not persisted, the OS remembers it.
    func isHDREnabled(for display: DisplayInfo) -> Bool {
        guard let d = mpDisplay(for: display.displayID) else { return false }
        return (d.value(forKey: "preferHDRModes") as? Bool) == true
    }

    func hdrState(for display: DisplayInfo, expectedUUID: String) -> Bool? {
        guard display.displayUUID.caseInsensitiveCompare(expectedUUID) == .orderedSame,
              isEligibleForHDRToggle(display),
              let d = mpDisplay(for: display.displayID) else { return nil }
        return d.value(forKey: "preferHDRModes") as? Bool
    }

    func mutationHDRState(for display: DisplayInfo, expectedUUID: String) -> Bool? {
        guard uniqueDisplayUUID(for: display)?.caseInsensitiveCompare(expectedUUID) == .orderedSame,
              isEligibleForHDRToggle(display),
              let d = mpDisplay(for: display.displayID) else { return nil }
        return d.value(forKey: "preferHDRModes") as? Bool
    }

    func uniqueDisplayUUID(for display: DisplayInfo) -> String? {
        let displayID = display.displayID
        guard CGDisplayIsOnline(displayID) != 0 else { return nil }
        return CGHelpers.uuidString(for: displayID)
    }

    /// Guards a stale mode switch from firing after a newer request supersedes it mid-wait.
    private var hdrRequestTokens: [CGDirectDisplayID: UUID] = [:]
    /// The latest setEnabled call per display, so an enable that slept through the HDR settle can tell it is stale.
    private var toggleRequests: [CGDirectDisplayID: (id: UUID, enabled: Bool)] = [:]

    /// Turning off while boost is on first runs the disable-collapse to completion, so brightness is at 100
    /// before the mode switch.
    @discardableResult
    func setHDRPreference(
        _ on: Bool, for display: DisplayInfo, expectedUUID: String? = nil
    ) async -> Bool {
        let displayID = display.displayID
        guard let targetUUID = expectedUUID ?? uniqueDisplayUUID(for: display),
              mutationHDRState(for: display, expectedUUID: targetUUID) != nil else { return false }
        let requestToken = UUID()
        hdrRequestTokens[displayID] = requestToken
        if on {
            return setHDRMode(
                true, for: display, expectedUUID: targetUUID,
                requestToken: requestToken
            )
        }
        if isEnabled(for: display) {
            _ = await setEnabled(false, for: display, revertOwnHDR: false)
        }
        // Wait on the live collapse set, not isEnabled (a collapse may run with the flag cleared). Capped at 2s.
        var waited = 0
        while collapsingDisplays.contains(displayID), waited < 40 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            waited += 1
        }
        // Let the collapse's last brightness write land before the mode switch.
        try? await Task.sleep(nanoseconds: 200_000_000)
        return setHDRMode(
            false, for: display, expectedUUID: targetUUID,
            requestToken: requestToken
        )
    }

    // MARK: - MonitorPanel HDR mode (private API)

    private func mpDisplay(for displayID: CGDirectDisplayID) -> NSObject? {
        guard let displays = manager?.value(forKey: "displays") as? [NSObject] else { return nil }
        return displays.first { ($0.value(forKey: "displayID") as? UInt32) == displayID }
    }

    /// Cached per displayID: MPDisplay's read is a synchronous WindowServer round trip hit on every HDR-toggle
    /// render. Cleared on reconfiguration (docs/brightness-notes.md, Extra Brightness).
    private var hdrSupportCache: [CGDirectDisplayID: Bool] = [:]
    /// HDR state at the last sync, to see a flip: an HDR flip fires no setModeFlag, so DisplayManager's Color
    /// Mode restore never sees it (#384).
    private var lastHDRState: [CGDirectDisplayID: Bool] = [:]

    private func supportsHDRMode(_ displayID: CGDirectDisplayID) -> Bool {
        if let cached = hdrSupportCache[displayID] { return cached }
        guard let d = mpDisplay(for: displayID) else { return false }
        let supported = (d.value(forKey: "hasHDRModes") as? Bool) == true
        hdrSupportCache[displayID] = supported
        return supported
    }

    @discardableResult
    private func setHDRMode(
        _ on: Bool,
        for display: DisplayInfo,
        expectedUUID: String,
        requestToken: UUID
    ) -> Bool {
        let displayID = display.displayID
        guard isEligibleForHDRToggle(display) else { return false }
        guard let d = mpDisplay(for: displayID) else { return false }
        let sel = NSSelectorFromString("setPreferHDRModes:")
        guard d.responds(to: sel) else { return false }
        typealias Fn = @convention(c) (NSObject, Selector, Bool) -> Void
        guard hdrRequestTokens[displayID] == requestToken,
              uniqueDisplayUUID(for: display)?.caseInsensitiveCompare(expectedUUID) == .orderedSame else {
            return false
        }
        unsafeBitCast(d.method(for: sel), to: Fn.self)(d, sel, on)
        BrightnessService.shared.setHDRSoftwareDimming(on, for: displayID)
        return true
    }

    /// Keeps BrightnessService.hdrDimmedDisplays in step with live HDR, including flips outside Crisp
    /// (every HDR change fires a reconfiguration, which lands here via reapplyAll).
    private func syncHDRRouting() {
        // Every external gets an explicit answer, so a reused ID does not inherit a disconnected display's HDR routing.
        for display in DisplayManagerAccessor.shared.displays where !display.isBuiltin {
            let dimmed = isEligibleForHDRToggle(display) && isHDREnabled(for: display)
            BrightnessService.shared.setHDRSoftwareDimming(dimmed, for: display.displayID)
            if let was = lastHDRState.updateValue(dimmed, forKey: display.displayID), was != dimmed {
                DisplayColorModeService.shared.restoreAfterDisplayChangeIfNeeded(for: display)
            }
        }
    }
}
