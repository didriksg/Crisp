import CoreGraphics
import Foundation
import os.log

/// True HiDPI past WindowServer's scaled-backing cap (#65): mirrors the panel onto a hidden virtual display
/// driven at the wanted looks-like mode, rendered rather than scanned out, so the cap does not apply. The
/// virtual exists only while a beyond-cap size is active; `restore` unmirrors first, then destroys.
/// The size is kept per display UUID and put back when the display arrives (#232); rotated panels are
/// unverified. See docs/display-notes.md (MirroredModeService).
@MainActor
final class MirroredModeService: ObservableObject {
    static let shared = MirroredModeService()
    private init() {}

    private static let log = Logger(subsystem: "com.crisp.app", category: "mirroredmode")

    private var active: [CGDirectDisplayID: CGVirtualDisplay] = [:]

    @Published private(set) var activePhysicalIDs: Set<CGDirectDisplayID> = []

    /// Serial-number marker stamped on every mirror virtual, alongside the shared 0xEEEE
    /// vendor stamp, so launch recovery can recognize a stray left by a crash.
    static let mirrorSerialMarker: UInt32 = 0x4D49_5252

    // MARK: - Queries

    func isActive(for physicalID: CGDirectDisplayID) -> Bool {
        active[physicalID] != nil
    }

    /// The slider stop a mirrored display is on, read from its virtual. The panel's own mode says something
    /// else under the mirror (800x600 on a 2560x1440 panel), so a read of the current mode asks here first.
    func stopMode(for physicalID: CGDirectDisplayID) -> DisplayMode? {
        // A wake or a WindowServer reset can end the mirror with the virtual still here (see `apply`); the
        // panel then shows its own mode.
        guard let virtualID = active[physicalID]?.displayID, CGDisplayMirrorsDisplay(physicalID) == virtualID,
              let shown = DisplayMode.currentMode(for: virtualID) else { return nil }
        return Self.stopMode(width: shown.width, height: shown.height)
    }

    /// A stop has no real mode: a negative id marks it, and `switchTo` routes it here.
    static func stopMode(width: Int, height: Int) -> DisplayMode {
        DisplayMode(id: -Int32(width), width: width, height: height, pixelWidth: width * 2, pixelHeight: height * 2,
                    refreshRate: 0, isHiDPI: true, isNative: false)
    }

    // MARK: - Apply / Restore

    @discardableResult
    func apply(display: DisplayInfo, width: Int, height: Int) async -> Bool {
        guard !display.isBuiltin else { return false }
        let physicalID = display.displayID

        if let vdID = active[physicalID]?.displayID {
            guard await setLooksLike(width: width, height: height, on: vdID) else {
                Self.log.error("apply \(width)x\(height): setLooksLike failed on existing virtual \(vdID)")
                return false
            }
            // Re-arm if a wake or WindowServer reset collapsed the mirror set without telling us.
            if CGDisplayMirrorsDisplay(physicalID) != vdID {
                Self.log.info("apply \(width)x\(height): reused virtual \(vdID), re-arming mirror")
                guard await MirrorService.shared.enableMirror(source: vdID, target: physicalID) else { return false }
            } else {
                Self.log.info("apply \(width)x\(height): reused virtual \(vdID)")
            }
            remember(width: width, height: height, for: display)
            return true
        }

        guard let virtualDisplay = await createMirrorVirtual(for: display,
                                                             mustInclude: (width, height))
        else {
            Self.log.error("apply \(width)x\(height): createMirrorVirtual failed")
            return false
        }
        active[physicalID] = virtualDisplay
        activePhysicalIDs.insert(physicalID)

        guard await setLooksLike(width: width, height: height, on: virtualDisplay.displayID) else {
            Self.log.error("apply \(width)x\(height): setLooksLike failed on fresh virtual \(virtualDisplay.displayID)")
            await restore(physicalID: physicalID)
            return false
        }
        guard await MirrorService.shared.enableMirror(source: virtualDisplay.displayID,
                                                      target: physicalID) else {
            Self.log.error("apply \(width)x\(height): enableMirror failed (virtual \(virtualDisplay.displayID) -> physical \(physicalID))")
            await restore(physicalID: physicalID)
            return false
        }
        Self.log.info("apply \(width)x\(height): mirrored physical \(physicalID) onto virtual \(virtualDisplay.displayID)")
        remember(width: width, height: height, for: display)
        return true
    }

    // MARK: - Saved size (#232)

    /// The virtual dies with Crisp, so at login macOS puts the panel back on its own mode; the size is
    /// saved per display UUID so it returns only to the panel it was picked on.
    private static let savedKey = "crisp.mirroredLooksLike"

    private var saved: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: Self.savedKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.savedKey) }
    }

    private func remember(width: Int, height: Int, for display: DisplayInfo) {
        saved[display.displayUUID] = "\(width)x\(height)"
    }

    func forgetSaved(for display: DisplayInfo) {
        guard saved[display.displayUUID] != nil else { return }
        saved[display.displayUUID] = nil
    }

    func reapplySaved(for display: DisplayInfo) async {
        guard !isActive(for: display.displayID), let size = saved[display.displayUUID] else { return }
        let parts = size.split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2, Self.beyondCapStops(for: display)
            .contains(where: { $0.width == parts[0] && $0.height == parts[1] }) else {
            Self.log.info("reapply \(size, privacy: .public): no longer a mirror stop on \(display.displayID)")
            return
        }
        Self.log.info("reapply \(size, privacy: .public) on \(display.displayID)")
        if await apply(display: display, width: parts[0], height: parts[1]) {
            // As the slider does after its own apply; else the panel still shows the size from before.
            display.currentDisplayMode = Self.stopMode(width: parts[0], height: parts[1])
        }
    }

    /// Unmirror first, then destroy: destroying the master of a live mirror is undefined.
    @discardableResult
    func restore(display: DisplayInfo) async -> Bool {
        await restore(physicalID: display.displayID)
    }

    @discardableResult
    func restore(physicalID: CGDirectDisplayID) async -> Bool {
        guard let vdID = active[physicalID]?.displayID else { return true }
        Self.log.info("restore: unmirroring physical \(physicalID), destroying virtual \(vdID)")
        // Only a confirmed unmirror may let the virtual go: the panel may still be mirroring
        // it, so keep the entry and let the next slider move or reconcile() try again.
        guard await MirrorService.shared.disableMirror(displayID: physicalID) else {
            Self.log.error("restore: unmirror of physical \(physicalID) failed, keeping virtual \(vdID)")
            return false
        }
        active.removeValue(forKey: physicalID)
        activePhysicalIDs.remove(physicalID)
        await waitForDisplayOffline(vdID)
        return true
    }

    /// Drops bookkeeping for a mirrored physical that was unplugged or a virtual that died on its own.
    /// Checked against the online list: the virtual is never in `displays`.
    func reconcile(online: Set<CGDirectDisplayID>) {
        for (physicalID, virtualDisplay) in active
        where !online.contains(physicalID) || !online.contains(virtualDisplay.displayID) {
            active.removeValue(forKey: physicalID)
            activePhysicalIDs.remove(physicalID)
        }
    }

    /// A Crisp mirror virtual, ours or a stray from a crashed session; kept out of `displays`.
    static func isMirrorVirtual(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(displayID) == VirtualDisplayService.crispVirtualVendorID
            && CGDisplaySerialNumber(displayID) == mirrorSerialMarker
    }

    /// The sizes a display can only reach through mirror mode: one definition for the slider, presets and
    /// the virtual's mode list. See docs/display-notes.md (MirroredModeService).
    static func beyondCapStops(for display: DisplayInfo) -> [(width: Int, height: Int)] {
        guard !display.isBuiltin else { return [] }
        let (nativeW, nativeH) = display.nativeResolution
        guard nativeW > 0, nativeH > 0 else { return [] }
        // ponytail: ultrawide-only (21:9+) until a 16:9 4K/5K panel is verified with the
        // mirror; also capped, untested. Drop this guard to widen.
        guard Double(nativeW) / Double(nativeH) >= 2.0 else { return [] }
        let hidpiTop = display.availableModes.filter { $0.isHiDPI }.map(\.width).max() ?? 0
        guard hidpiTop > 0 else { return [] }
        return HiDPIService.shared
            .smoothScaledLogicalSizes(nativeWidth: nativeW, nativeHeight: nativeH)
            .filter { $0.width > hidpiTop && $0.width < nativeW }
    }

    /// Frees a display left mirroring a stray mirror virtual (a crashed session's); unmirrors, we hold no
    /// object.
    func recoverStrandedMirrors() {
        for id in CGHelpers.onlineDisplays() where CGDisplayVendorNumber(id) == VirtualDisplayService.crispVirtualVendorID
            && CGDisplaySerialNumber(id) == Self.mirrorSerialMarker
            && !active.values.contains(where: { $0.displayID == id }) {
            guard let target = MirrorService.shared.mirrorTargets(of: id) else { continue }
            Task { await MirrorService.shared.disableMirror(displayID: target) }
        }
    }

    func teardownAll() {
        for physicalID in active.keys {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else { continue }
            CGConfigureDisplayMirrorOfDisplay(cfg, physicalID, kCGNullDirectDisplay)
            if CGCompleteDisplayConfiguration(cfg, .forSession) != .success {
                CGCancelDisplayConfiguration(cfg)
            }
        }
        active.removeAll()
        activePhysicalIDs.removeAll()
    }

    // MARK: - Creation

    /// Builds the mirror virtual: stable identity, the panel's physical size, a backing plus half-size mode
    /// pair per stop. See docs/display-notes.md (MirroredModeService) for why the pair is mandatory and the
    /// mode-count ceiling.
    private func createMirrorVirtual(for display: DisplayInfo,
                                     mustInclude: (width: Int, height: Int)) async -> CGVirtualDisplay? {
        let (nativeW, nativeH) = display.nativeResolution
        guard nativeW > 0, nativeH > 0 else { return nil }

        // Registration pops macOS's picker, which trips the panel's auto-dismiss (as in
        // VirtualDisplayService.create).
        PanelOpenGuard.suppressAutoDismiss = true
        defer {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                PanelOpenGuard.suppressAutoDismiss = false
            }
        }

        let descriptor = CGVirtualDisplayDescriptor()
        let mm = CGDisplayScreenSize(display.displayID)
        descriptor.sizeInMillimeters = mm.width > 0 ? mm
            : CGSize(width: Double(nativeW) / 110.0 * 25.4, height: Double(nativeH) / 110.0 * 25.4)
        descriptor.maxPixelsWide = UInt32(nativeW * 2)
        descriptor.maxPixelsHigh = UInt32(nativeH * 2)
        // A distinct name in system UI (Control Center, Extend picker) reads as a feature, a duplicate
        // "Name (2)" as a glitch.
        descriptor.name = String(localized: "\(display.name) (Crisp)")
        descriptor.vendorID = VirtualDisplayService.crispVirtualVendorID
        // Stable per monitor; two identical monitors mirroring at once would collide (accepted edge).
        let panelIdentity = display.vendorNumber ^ display.modelNumber
        descriptor.productID = panelIdentity != 0 ? panelIdentity : 0x4D52
        descriptor.serialNum = Self.mirrorSerialMarker

        var stops = Self.beyondCapStops(for: display)
        if !stops.contains(where: { $0.width == mustInclude.width && $0.height == mustInclude.height }) {
            stops.append((width: mustInclude.width, height: mustInclude.height))
        }

        // One rate only (the panel's own, 60 when unreadable): a second would push the
        // dense ladder past the object ceiling. See docs/display-notes.md (MirroredModeService).
        let panelRate = display.currentDisplayMode?.refreshRate ?? 60
        let rate: Double = panelRate > 0 ? panelRate : 60

        // Declares BOTH the 2x backing and half-size pixel mode per stop; backing-only
        // twins enumerate but fail every apply (verified on a 5K2K panel).
        var modes: [CGVirtualDisplayMode] = []
        for stop in stops where stop.width >= 1 && stop.height >= 1 {
            modes.append(CGVirtualDisplayMode(width: UInt(stop.width * 2),
                                              height: UInt(stop.height * 2),
                                              refreshRate: rate))
            modes.append(CGVirtualDisplayMode(width: UInt(stop.width),
                                              height: UInt(stop.height),
                                              refreshRate: rate))
        }
        guard !modes.isEmpty else {
            Self.log.error("createMirrorVirtual: no beyond-cap stops (native \(nativeW)x\(nativeH))")
            return nil
        }

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = true
        settings.modes = modes

        guard let virtualDisplay = CGVirtualDisplay(descriptor: descriptor) else {
            Self.log.error("createMirrorVirtual: CGVirtualDisplay init returned nil")
            return nil
        }
        let vd = virtualDisplay
        let s = settings
        let applied: Bool = await CGHelpers.runWithTimeout(seconds: 10, fallback: false) {
            vd.apply(s)
        }
        guard applied, virtualDisplay.displayID != kCGNullDirectDisplay else {
            Self.log.error("createMirrorVirtual: applySettings \(applied ? "ok but null displayID" : "failed") (\(modes.count) modes)")
            return nil
        }
        Self.log.info("createMirrorVirtual: virtual \(virtualDisplay.displayID) up, \(modes.count) modes declared")
        return virtualDisplay
    }

    // MARK: - Helpers

    /// Retries while WindowServer enumerates the fresh display; prefers the highest refresh rate.
    private func setLooksLike(width: Int, height: Int, on virtualID: CGDirectDisplayID) async -> Bool {
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        for attempt in 0..<10 {
            if attempt > 0 {
                await ReconfigEvents.shared.next(for: virtualID,
                                                 matching: [.setModeFlag, .addFlag], timeout: 0.4)
            }
            if let cur = CGDisplayCopyDisplayMode(virtualID),
               cur.width == width, cur.height == height, cur.pixelWidth == width * 2 { return true }
            guard let modes = CGDisplayCopyAllDisplayModes(virtualID, options) as? [CGDisplayMode],
                  let target = modes.filter({
                      $0.width == width && $0.height == height && $0.pixelWidth == width * 2
                  }).max(by: { $0.refreshRate < $1.refreshRate })
            else { continue }
            if await ResolutionService.applyModeSync(target, on: virtualID) { return true }
        }
        // Distinguish "twin never enumerated" from "apply kept failing".
        let options2 = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        let seen = (CGDisplayCopyAllDisplayModes(virtualID, options2) as? [CGDisplayMode]) ?? []
        let hasTwin = seen.contains { $0.width == width && $0.height == height && $0.pixelWidth == width * 2 }
        Self.log.error("setLooksLike \(width)x\(height) on \(virtualID): gave up after 10 attempts, \(seen.count) modes enumerated, HiDPI twin \(hasTwin ? "present (apply failed)" : "never minted")")
        return false
    }

    private func waitForDisplayOffline(_ displayID: CGDirectDisplayID) async {
        guard CGHelpers.onlineDisplays().contains(displayID) else { return }
        await ReconfigEvents.shared.next(for: displayID, matching: .removeFlag, timeout: 1.5)
    }
}
