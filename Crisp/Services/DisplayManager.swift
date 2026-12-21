import Foundation
import CoreGraphics
import AppKit
import os.log

// Must be a top-level function, not a closure, to be used as a C function pointer.
private func displayReconfigCallback(
    displayID: CGDirectDisplayID,
    flags: CGDisplayChangeSummaryFlags,
    userInfo: UnsafeMutableRawPointer?
) {
    guard let ptr = userInfo else { return }
    let manager = Unmanaged<DisplayManager>.fromOpaque(ptr).takeUnretainedValue()

    // .movedFlag: without it the arranger keeps rendering stale bounds after a rearrange.
    let relevant: CGDisplayChangeSummaryFlags = [.addFlag, .removeFlag, .setMainFlag, .setModeFlag, .movedFlag]
    guard !flags.isDisjoint(with: relevant) else { return }
    guard !flags.contains(.beginConfigurationFlag) else { return }

    Task { @MainActor in
        ReconfigEvents.shared.resolve(displayID: displayID, flags: flags)
        if flags.isDisjoint(with: [.addFlag, .removeFlag, .movedFlag]) {
            manager.refreshExistingDisplayModes()
            if flags.contains(.setModeFlag),
               let display = manager.displays.first(where: { $0.displayID == displayID }) {
                DisplayColorModeService.shared.restoreAfterDisplayChangeIfNeeded(for: display)
            }
        } else {
            // refreshExistingDisplayModes doesn't re-read bounds, so add/remove/move needs a rebuild.
            manager.refreshDisplays()
            if flags.contains(.addFlag),
               let display = manager.displays.first(where: { $0.displayID == displayID }) {
                DisplayColorModeService.shared.restoreAfterDisplayChangeIfNeeded(for: display)
                DitherService.shared.reapply(after: 1)
            }
        }
    }
}

/// Awaitable bridge over the CG reconfiguration callback: waits until `displayID` posts a completed event
/// matching `flags`, or the timeout. Events are not replayed, so check the condition right before awaiting;
/// a MainActor caller is race-free with the callback, others lose at most `timeout`.
@MainActor
final class ReconfigEvents {
    static let shared = ReconfigEvents()
    private init() {}

    private struct Waiter {
        let displayID: CGDirectDisplayID
        let flags: CGDisplayChangeSummaryFlags
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var waiters: [UUID: Waiter] = [:]

    func resolve(displayID: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        for (token, waiter) in waiters
        where waiter.displayID == displayID && !flags.isDisjoint(with: waiter.flags) {
            waiters.removeValue(forKey: token)
            waiter.continuation.resume(returning: true)
        }
    }

    @discardableResult
    func next(
        for displayID: CGDirectDisplayID,
        matching flags: CGDisplayChangeSummaryFlags,
        timeout: TimeInterval
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let token = UUID()
            waiters[token] = Waiter(displayID: displayID, flags: flags, continuation: continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                guard let waiter = self?.waiters.removeValue(forKey: token) else { return }
                waiter.continuation.resume(returning: false)
            }
        }
    }
}

@MainActor
class DisplayManager: ObservableObject {
    private static let log = Logger(subsystem: "com.crisp.app", category: "display")

    @Published var displays: [DisplayInfo] = []
    @Published var activePanelDisplayID: CGDirectDisplayID?

    /// A smooth-scaling toggle soft-reconnects the display, re-adding it as a fresh DisplayInfo and wiping
    /// its row's expansion @State. The enable flow sets this to the display's UUID so the menu re-expands
    /// its Resolution section. Cleared once applied.
    @Published var pendingResolutionExpandUUID: String?

    /// What each external ID named at the last refresh: only IDs whose fingerprint changed invalidate their
    /// DDC transport.
    private var externalChannelFingerprints: [CGDirectDisplayID: String] = [:]
    private var ddcWakeTask: Task<Void, Never>?

    init() {
        PhysicalDisplayToggleService.shared.displayManager = self
        refreshDisplays()
        setupReconfigCallback()
        // The CG callback fires before NSScreen.screens has a new display, so DisplayInfo.init can miss its
        // name; this notification is the first moment the screen list is current.
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshDisplayNames() }
        }
    }

    /// Replaces a "Display N" fallback left by the connect-time race (see init), and
    /// tracks renames macOS applies to its own list.
    private func refreshDisplayNames() {
        for display in displays where !display.isBuiltin {
            if let real = NSScreen.screen(for: display.displayID)?.localizedName,
               real != display.name {
                display.name = real
            }
        }
    }

    /// Invalidates DDC only for externals whose physical channel changed, so plugging in one monitor cannot
    /// cancel a write or fade on another.
    private func invalidateDDCTopologyForChangedChannels(online newIDSet: Set<CGDirectDisplayID>) {
        var fingerprints: [CGDirectDisplayID: String] = [:]
        for id in newIDSet where CGDisplayIsBuiltin(id) == 0 && !MirroredModeService.isMirrorVirtual(id) {
            fingerprints[id] = externalChannelFingerprint(for: id)
        }

        let changed = DDCTopologyChange.changedChannels(
            previous: externalChannelFingerprints,
            current: fingerprints
        )
        externalChannelFingerprints = fingerprints

        guard !changed.isEmpty else { return }
        // A panel that moved to another ID must not read the old one's cached values or quarantine.
        changed.forEach { DDCService.shared.clearCache(for: $0) }
        BrightnessService.shared.invalidateDDCTopology(for: changed)
    }

    /// Identity plus location: two identical monitors share vendor/product/serial, so
    /// location is what tells them apart when macOS swaps their IDs.
    private func externalChannelFingerprint(for displayID: CGDirectDisplayID) -> String {
        let location = DDCService.shared.channelLocation(for: displayID) ?? ""
        return "\(CGDisplayVendorNumber(displayID))/\(CGDisplayModelNumber(displayID))"
            + "/\(CGDisplaySerialNumber(displayID))/\(location)"
    }

    /// Separate from the color and gamma wake passes. A sleep during the delay invalidates
    /// this pass, and a second wake notification starts the delay over.
    func scheduleDDCRefreshAfterWake() {
        guard let wake = DDCWakeDelay.shared.didWake() else { return }
        let delay = DDCWakeDelay.shared.seconds
        ddcWakeTask?.cancel()
        ddcWakeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            // Use the list at expiry, including monitors that never left it and late arrivals.
            let uuids = Set(self.displays.filter { !$0.isBuiltin && !$0.ddcOff }.map(\.displayUUID))
            guard DDCWakeDelay.shared.beginRecovery(wake, displays: uuids) else { return }
            for uuid in uuids {
                Task { await self.recoverDDC(uuid: uuid, wake: wake) }
            }
        }
    }

    /// Pace each monitor independently. Only failed controls are retried. Input reads wait
    /// until the slider probes finish so they cannot exhaust the same six-failure budget.
    private func recoverDDC(uuid: String, wake: UInt64) async {
        let start = ContinuousClock.now
        var recovery = DDCWakeDelay.Recovery()
        for offset in DDCWakeDelay.Recovery.offsets {
            if recovery.pending.isEmpty { break }
            try? await Task.sleep(until: start + .seconds(offset), clock: .continuous)
            guard let display = displays.first(where: { $0.displayUUID == uuid }),
                  canProbe(display, generation: wake) else { break }
            for control in DDCWakeDelay.Control.allCases where recovery.pending.contains(control) {
                let result = await probe(control, for: display, wake: wake)
                recovery.record(result, for: control)
            }
        }
        guard let reads = DDCWakeDelay.shared.finish(wake, for: uuid), recovery.canReadInput,
              let display = displays.first(where: { $0.displayUUID == uuid }), canProbe(display, generation: wake) else { return }
        if reads.contains(.current) { await InputSwitchService.shared.refreshInput(display, reason: .wake) }
        if reads.contains(.capabilities), canProbe(display, generation: wake) {
            await InputSwitchService.shared.readListIfNeeded(display)
        }
    }

    private func probe(_ control: DDCWakeDelay.Control, for display: DisplayInfo, wake: UInt64) async -> DDCWakeDelay.Result {
        await withCheckedContinuation { continuation in
            Task {
                guard self.canProbe(display, generation: wake) else { return continuation.resume(returning: .skipped) }
                let report: DDCWakeDelay.Report = { continuation.resume(returning: $0) }
                switch control {
                case .brightness: await BrightnessService.shared.refreshBrightness(for: display, wakeProbe: report)
                case .volume: VolumeService.shared.refreshVolume(for: display, wakeProbe: report)
                }
            }
        }
    }

    /// An ID can already have a new owner when a delayed probe runs.
    private func canProbe(_ display: DisplayInfo, generation: UInt64) -> Bool {
        guard generation == DDCWakeDelay.shared.generation, !display.ddcOff,
              displays.contains(where: { $0 === display }), CGDisplayIsOnline(display.displayID) != 0 else { return false }
        return display.uuidAtInit == nil || display.uuidAtInit == CGHelpers.uuidString(for: display.displayID)
    }

    func refreshDisplays() {
        // Display IDs can be reshuffled across a reconnect storm with no ID leaving the
        // online list, so drop the whole channel map; it lazily rebuilds on the next DDC op.
        DDCService.shared.invalidateAllChannelMappings()
        VolumeService.shared.forgetAudioOutputTies()

        let displayIDs = CGHelpers.onlineDisplays()

        let currentIDs = Set(displays.map { $0.displayID })
        let newIDSet = Set(displayIDs)
        invalidateDDCTopologyForChangedChannels(online: newIDSet)

        // An entry kept by ID would show the new monitor with the old one's name, modes and nits: treat a
        // swapped ID as removed and added.
        let swappedIDs = Set(displays.filter { display in
            newIDSet.contains(display.displayID) && DDCTopologyChange.isSwap(
                stored: .init(vendor: display.vendorNumber, model: display.modelNumber,
                              serial: display.serialNumber, uuid: display.uuidAtInit),
                live: .init(vendor: CGDisplayVendorNumber(display.displayID),
                            model: CGDisplayModelNumber(display.displayID),
                            serial: CGDisplaySerialNumber(display.displayID),
                            uuid: CGHelpers.uuidString(for: display.displayID)))
        }.map(\.displayID))
        if !swappedIDs.isEmpty {
            Self.log.notice("display ID(s) \(swappedIDs.sorted(), privacy: .public) now front another monitor: entries rebuilt")
        }

        let removedIDs = currentIDs.subtracting(newIDSet).union(swappedIDs)
        removedIDs.forEach {
            DDCService.shared.clearCache(for: $0)
            BrightnessService.shared.invalidateDDCState(for: $0)
            GammaService.shared.invalidate(for: $0)
            BrightnessBoostService.shared.invalidate(for: $0)
            VolumeService.shared.invalidate(for: $0)
            InputSwitchService.shared.invalidate(for: $0)
        }
        // Checked against the online list, not removedIDs: the mirror virtual is never in
        // `displays`, so its death wouldn't show up there otherwise.
        MirroredModeService.shared.reconcile(online: newIDSet)

        let existingByID = Dictionary(uniqueKeysWithValues: displays
            .filter { !swappedIDs.contains($0.displayID) }.map { ($0.displayID, $0) })

        var updatedDisplays: [DisplayInfo] = []
        var addedDisplays: [DisplayInfo] = []

        for id in displayIDs {
            // A mirror virtual (#65) is a rendering trick, not a display: keep it out entirely.
            if MirroredModeService.isMirrorVirtual(id) { continue }
            if let existing = existingByID[id] {
                updatedDisplays.append(existing)
            } else {
                let info = DisplayInfo(displayID: id)
                updatedDisplays.append(info)
                addedDisplays.append(info)
            }
        }

        displays = updatedDisplays
        DisplayManagerAccessor.shared.displays = updatedDisplays

        // Migrates a legacy display-ID-keyed gamma adjustment to the UUID key before a saved one is
        // reapplied (#32).
        GammaService.shared.migrateLegacyStateIfNeeded(for: updatedDisplays)
        BrightnessService.shared.migrateLegacySoftBrightnessIfNeeded(for: updatedDisplays)

        for display in addedDisplays {
            Task { await BrightnessService.shared.refreshBrightness(for: display) }
            VolumeService.shared.refreshVolume(for: display)
            // Monitors often answer DDC with garbage for seconds after link training and a failed
            // connect-time read has no other retry: a delayed re-read heals a stale slider seed.
            if !display.isBuiltin, !DDCWakeDelay.shared.holdsReads(for: display.displayUUID) {
                let generation = DDCWakeDelay.shared.generation
                Task {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard self.canProbe(display, generation: generation) else { return }
                    await BrightnessService.shared.refreshBrightness(for: display)
                    VolumeService.shared.refreshVolume(for: display)
                }
            }
            Task {
                await display.loadDetails()
                if !display.isBuiltin {
                    await self.autoEnableHiDPIIfNeeded(for: display)
                    await MirroredModeService.shared.reapplySaved(for: display)
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                BrightnessService.shared.reapplySoftwareBrightnessIfNeeded(for: display)
                GammaService.shared.reapplyIfNeeded(for: display)
            }
        }

        let keptIDs = currentIDs.intersection(newIDSet).subtracting(swappedIDs)
        for display in updatedDisplays where keptIDs.contains(display.displayID) {
            display.bounds = CGDisplayBounds(display.displayID)
            display.isMain = CGDisplayIsMain(display.displayID) != 0
            // Reconfigurations can reset the macOS-side transfer table and lose gamma adjustments (#25).
            GammaService.shared.reapply(for: display.displayID)
        }

        PhysicalDisplayToggleService.shared.reconcile()
        PhysicalDisplayToggleService.shared.reapplyParkedIfDocked()
        Task { await PhysicalDisplayToggleService.shared.recoverStrandedSoftReconnect() }
        MirroredModeService.shared.recoverStrandedMirrors()
        // A physical unplug bypasses disconnect()'s last-screen guard. See docs/display-notes.md
        // (restoreIfNoActiveDisplay).
        PhysicalDisplayToggleService.shared.restoreIfNoActiveDisplay()

        BrightnessService.shared.startObservingNativeBrightness(for: displays)
    }

    /// Monitor models (vendor-product, the override file's scope) the auto-enable has decided on. The admin
    /// password is asked only the first time Crisp sees a model (decided 2026-12-01); the Smooth Scaling
    /// switch asks again.
    private static let hiDPIAutoSeenKey = "crisp.hiDPIAutoEnableSeen"
    private static var hiDPIAutoSeen: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: hiDPIAutoSeenKey) ?? [])
    }
    private static func markHiDPIAutoSeen(_ model: String) {
        UserDefaults.standard.set(Array(hiDPIAutoSeen.union([model])), forKey: hiDPIAutoSeenKey)
    }

    private func autoEnableHiDPIIfNeeded(for display: DisplayInfo) async {
        guard !VirtualDisplayService.shared.isVirtualDisplay(display.displayID) else { return }
        let vendor = display.vendorNumber
        let product = display.modelNumber
        guard vendor != 0, product != 0 else { return }

        let model = "\(vendor)-\(product)"
        guard !Self.hiDPIAutoSeen.contains(model) else { return }
        guard !display.availableModes.isEmpty else { return }
        guard !HiDPIService.shared.isHiDPIEnabled(vendor: vendor, product: product),
              Self.lacksHiDPIModes(display) else {
            Self.markHiDPIAutoSeen(model)
            return
        }

        // At wake a display can come back under a short-lived id with an incomplete mode list, read as "no
        // HiDPI modes" and raising the admin prompt wrongly: ask only if it still lacks them once settled.
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        guard displays.contains(where: { $0.displayID == display.displayID }),
              CGDisplayIsOnline(display.displayID) != 0 else { return }
        await display.loadDetails()
        Self.markHiDPIAutoSeen(model)
        guard !HiDPIService.shared.isHiDPIEnabled(vendor: vendor, product: product),
              Self.lacksHiDPIModes(display) else { return }

        // Installs the dense smooth-scaling ladder directly (not just coarse HiDPI), since the
        // admin prompt is the one interruption. Panel-space dims: the plist is rotation-blind.
        let (panelW, panelH) = display.panelNativeResolution
        let err = await HiDPIService.shared.enableSmoothScaling(
            vendor: vendor, product: product, nativeWidth: panelW, nativeHeight: panelH)

        if err == nil {
            await PhysicalDisplayToggleService.shared.softReconnect(display)
            HiDPIService.shared.refreshModes(for: display)
            await display.loadDetails()
        }
    }

    /// A 2K+ panel whose loaded mode list has no HiDPI mode at native width (rare: CGS-direct surfaces them
    /// for most). An empty list means not loaded yet.
    private static func lacksHiDPIModes(_ display: DisplayInfo) -> Bool {
        guard !display.availableModes.isEmpty else { return false }
        let (nativeW, nativeH) = display.nativeResolution
        guard nativeW >= 2560 || (nativeW * nativeH >= 2560 * 1440) else { return false }
        return !display.availableModes.contains {
            $0.isHiDPI && $0.pixelWidth >= nativeW && $0.width >= nativeW / 2
        }
    }

    private func setupReconfigCallback() {
        // Retained for good: the manager lives as long as the app, so the callback is never removed.
        let ctx = Unmanaged.passRetained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, ctx)
    }

    func refreshExistingDisplayModes() {
        for display in displays {
            display.isMain = CGDisplayIsMain(display.displayID) != 0
            Task {
                let newMode = await Task.detached(priority: .userInitiated) {
                    DisplayMode.currentMode(for: display.displayID)
                }.value
                display.currentDisplayMode = MirroredModeService.shared.stopMode(for: display.displayID) ?? newMode
            }
        }
    }

    /// Returns false if unsupported or refused (e.g. it would leave no active display).
    @discardableResult
    func disconnectDisplay(_ display: DisplayInfo) async -> Bool {
        let result = await PhysicalDisplayToggleService.shared.disconnect(display)
        refreshDisplays()
        if case .success = result { return true }
        return false
    }

    /// Turns one display (#258). Width and height swap, so the mode list is read again; the full refresh
    /// also moves the remembered-disconnect baseline to the new rotation.
    func rotate(_ display: DisplayInfo, to rotation: DisplayRotation) async -> Bool {
        let ok = await ResolutionService.shared.setRotation(rotation, on: display.displayID)
        if ok {
            await display.loadDetails()
            display.currentDisplayMode = DisplayMode.currentMode(for: display.displayID)
        }
        refreshDisplays()
        return ok
    }

    func setAsMainDisplay(_ display: DisplayInfo) {
        Task { @MainActor in
            let ok = await ArrangementService.shared.setAsMainDisplay(display.displayID, among: self.displays)
            if ok { self.refreshDisplays() }
        }
    }

}
