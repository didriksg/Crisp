import Foundation
@preconcurrency import CoreGraphics
import os

// CGDisplayMode isn't Sendable; this passes a main-actor-read mode to the nonisolated apply path (as
// VirtualDisplayService's conformances).
extension CGDisplayMode: @unchecked @retroactive Sendable {}

/// See docs/display-notes.md (ResolutionService).
@MainActor
final class ResolutionService: @unchecked Sendable {
    static let shared = ResolutionService()
    private init() {
        // Stale key from the old always-remember store this replaced; clearing it prevents
        // a future reader resurrecting a preference the user never set for this display set.
        UserDefaults.standard.removeObject(forKey: "crisp.ResolutionService.savedModesByUUID")
    }

    nonisolated private static let log = Logger(subsystem: "com.crisp.app", category: "display")

    /// Held by attributes, not ioDisplayModeID, which macOS reassigns when the mode list rebuilds. See
    /// docs/display-notes.md (ResolutionService).
    private struct SavedMode: Equatable {
        let width: Int
        let height: Int
        let refresh: Double
        let hidpi: Bool
    }

    /// Each active display's mode as the screens went to sleep, keyed by uuid; replaced
    /// at each sleep. See docs/display-notes.md (ResolutionService).
    private var sleepModes: [String: SavedMode]?

    func snapshotModesForSleep() {
        var snapshot: [String: SavedMode] = [:]
        // Online, not active: a display keeps its mode asleep but drops out of the active list just as the
        // snapshot is taken.
        for displayID in CGHelpers.onlineDisplays() {
            guard let key = CGHelpers.uuidString(for: displayID),
                  let mode = CGDisplayCopyDisplayMode(displayID) else { continue }
            snapshot[key] = SavedMode(width: mode.width, height: mode.height,
                                      refresh: mode.refreshRate, hidpi: mode.pixelWidth > mode.width)
        }
        sleepModes = snapshot
        Self.log.notice("screens asleep: remembered \(snapshot.count, privacy: .public) display mode(s)")
    }

    /// Match within 1 Hz (macOS reports fractional rates like 59.97 for a stored 60); 0 means
    /// "display default" and matches anything.
    static func refreshMatches(_ a: Double, _ b: Double) -> Bool {
        if a == 0 || b == 0 { return true }
        return abs(a - b) < 1.0
    }

    /// Restores the pre-sleep mode if macOS brought the display back on another; skips (no fallback) when
    /// the exact size is gone. Returns the restore task, or nil.
    /// See docs/display-notes.md (ResolutionService).
    @discardableResult
    func restoreModeAfterWakeIfNeeded(for displayID: CGDirectDisplayID) -> Task<Bool, Never>? {
        // A mirrored beyond-cap size (#65) belongs to MirroredModeService to restore, not us.
        guard !MirroredModeService.shared.isActive(for: displayID) else { return nil }
        guard let snapshot = sleepModes, let key = CGHelpers.uuidString(for: displayID),
              let saved = snapshot[key] else { return nil }

        // Display set changed while asleep (different desk): skip rather than clear, a later wake pass may
        // see the old set again.
        guard Set(snapshot.keys) == Set(CGHelpers.onlineDisplays().compactMap(CGHelpers.uuidString(for:))) else { return nil }

        if let cur = CGDisplayCopyDisplayMode(displayID),
           cur.width == saved.width, cur.height == saved.height,
           (cur.pixelWidth > cur.width) == saved.hidpi,
           Self.refreshMatches(cur.refreshRate, saved.refresh) {
            return nil
        }

        // Mirror targets can't take CGConfigureDisplayWithDisplayMode; apply to the source
        // instead, same as setDisplayMode. See docs/display-notes.md (ResolutionService).
        let (targetID, _) = resolvedTargetDisplayID(for: displayID)

        let match: (DisplayMode) -> Bool = {
            $0.width == saved.width && $0.height == saved.height && $0.isHiDPI == saved.hidpi &&
                Self.refreshMatches($0.refreshRate, saved.refresh)
        }
        guard DisplayMode.availableModes(for: targetID).contains(where: match) else { return nil }

        let now = CGDisplayCopyDisplayMode(displayID)
        Self.log.notice("display \(displayID, privacy: .public): came back from sleep on \(now?.width ?? 0, privacy: .public)x\(now?.height ?? 0, privacy: .public), restoring the pre-sleep \(saved.width, privacy: .public)x\(saved.height, privacy: .public) @\(Int(saved.refresh), privacy: .public)")
        return Task {
            let ok = await self.reapply(on: targetID, where: match) ?? false
            ResolutionService.log.notice("display \(displayID, privacy: .public): mode restore after wake \(ok ? "ok" : "failed", privacy: .public)")
            return ok
        }
    }

    /// Re-applies the first mode in the menu's list that matches, hidden HiDPI variants included: mode IDs
    /// renumber on a rebuild and the public call cannot set a hidden mode. nil when none matches.
    func reapply(on displayID: CGDirectDisplayID, where match: (DisplayMode) -> Bool) async -> Bool? {
        guard let mode = DisplayMode.availableModes(for: displayID).first(where: match) else { return nil }
        let options: CFDictionary = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        if let cgMode = (CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode])?
            .first(where: { $0.ioDisplayModeID == mode.id }),
           await Self.applyModeSync(cgMode, on: displayID) {
            return true
        }
        return await cgsFallback(modeID: UInt32(bitPattern: mode.id), on: displayID, scope: .forSession)
    }

    // MARK: - Apply

    /// Mirror-aware: applies to the mirror source. See docs/display-notes.md (ResolutionService).
    func setDisplayMode(_ mode: DisplayMode, for displayID: CGDirectDisplayID) async -> Bool {
        let applied = await applyDisplayMode(mode, for: displayID)
        // A mode set after wake is the one to keep: the later wake passes must not put the pre-sleep mode back.
        if applied, let key = CGHelpers.uuidString(for: displayID), sleepModes?[key] != nil {
            sleepModes?[key] = SavedMode(width: mode.width, height: mode.height,
                                         refresh: mode.refreshRate, hidpi: mode.isHiDPI)
        }
        return applied
    }

    private func applyDisplayMode(_ mode: DisplayMode, for displayID: CGDirectDisplayID) async -> Bool {
        PresetService.shared.noteManualChange()
        let (targetID, isMirrorRedirect) = resolvedTargetDisplayID(for: displayID)
        let scope = DisplayModeCommitScope.forUserSelection(
            isVirtualDisplay: isMirrorRedirect || VirtualDisplayService.shared.isVirtualDisplay(targetID)
        )

        let options: CFDictionary = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary

        let cgMode: CGDisplayMode? = await Task.detached(priority: .userInitiated) {
            guard let allRaw = CGDisplayCopyAllDisplayModes(targetID, options) as? [CGDisplayMode] else {
                return nil
            }

            if let exact = allRaw.first(where: { $0.ioDisplayModeID == mode.ioDisplayModeID }) {
                return exact
            }

            // Size+HiDPI match, only on a mirror redirect (different modeID space). On a normal display a
            // missing id is a CGS hidden mode, and size-matching would pick CG's low-refresh twin, so fall
            // through to CGS.
            return isMirrorRedirect ? ResolutionService.bestMatchingMode(in: allRaw, for: mode) : nil
        }.value

        guard let cgMode else {
            // No CGDisplayMode with this id: a CGS-hidden HiDPI variant or the mirror-source last resort;
            // both apply through CGS.
            return await cgsFallback(modeID: UInt32(bitPattern: mode.ioDisplayModeID), on: targetID, scope: scope)
        }

        let success = await Task.detached(priority: .userInitiated) {
            await ResolutionService.applyModeSync(cgMode, on: targetID, scope: scope)
        }.value

        if success { return true }

        return await cgsFallback(modeID: UInt32(bitPattern: cgMode.ioDisplayModeID), on: targetID, scope: scope)
    }

    // MARK: - Rotation (#258)

    /// Physical displays on Apple Silicon, the built-in too (System Settings offers it no
    /// rotation, but the call works on it): a Crisp virtual display is not a screen to turn,
    /// and the #65 mirror drives its target's mode. The setter is untested on Intel.
    func canRotate(_ display: DisplayInfo) -> Bool {
        #if arch(arm64)
        !VirtualDisplayService.shared.isVirtualDisplay(display.displayID)
            && !MirroredModeService.shared.isActive(for: display.displayID)
        #else
        false
        #endif
    }

    /// Turns one display; the others keep their mode, rotation and origin (measured,
    /// docs/display-notes.md). The call blocks 0.4 to 1.9 s, so it runs off the main thread.
    func setRotation(_ rotation: DisplayRotation, on displayID: CGDirectDisplayID) async -> Bool {
        let degrees = Int32(rotation.rawValue)
        // Bounded like the mode sets: a WindowServer call that never returns must not hold the caller.
        let err = await CGHelpers.runWithTimeout(seconds: 10, fallback: CGError.failure) {
            SLSSetDisplayRotation(displayID, degrees)
        }
        Self.log.notice("display \(displayID, privacy: .public) rotation set to \(degrees, privacy: .public) degrees: \(err == .success ? "ok" : "failed \(err.rawValue)", privacy: .public)")
        return err == .success
    }

    // MARK: - Mirror resolution

    private func resolvedTargetDisplayID(for displayID: CGDirectDisplayID) -> (CGDirectDisplayID, Bool) {
        let mirrorSource = CGDisplayMirrorsDisplay(displayID)
        guard mirrorSource != kCGNullDirectDisplay else {
            return (displayID, false)
        }

        let options: CFDictionary = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        guard let sourceModes = CGDisplayCopyAllDisplayModes(mirrorSource, options) as? [CGDisplayMode],
              !sourceModes.isEmpty else {
            return (displayID, false)
        }

        return (mirrorSource, true)
    }

    // MARK: - Mode attribute matching

    nonisolated static func bestMatchingMode(in rawModes: [CGDisplayMode], for mode: DisplayMode) -> CGDisplayMode? {
        let exact = rawModes.first(where: {
            $0.width == mode.width &&
            $0.height == mode.height &&
            ($0.pixelWidth > $0.width) == mode.isHiDPI &&
            $0.isUsableForDesktopGUI()
        })
        if let m = exact { return m }

        return rawModes.first(where: {
            $0.width == mode.width &&
            $0.height == mode.height &&
            $0.isUsableForDesktopGUI()
        })
    }

    // MARK: - Commit via public CG API (async, call off main thread)

    nonisolated static func applyModeSync(
        _ cgMode: CGDisplayMode,
        on displayID: CGDirectDisplayID,
        scope: CGConfigureOption = .forSession
    ) async -> Bool {
        await CGHelpers.runWithTimeout(seconds: 10, fallback: false) {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success,
                  let cfg = config else {
                return false
            }

            let result = CGConfigureDisplayWithDisplayMode(cfg, displayID, cgMode, nil)
            guard result == .success else {
                CGCancelDisplayConfiguration(cfg)
                return false
            }

            let complete = CGCompleteDisplayConfiguration(cfg, scope)
            return complete == .success
        }
    }

    // MARK: - CGSConfigureDisplayMode fallback (private API)

    /// Applies a mode by raw modeNumber via the private CGS API; reaches GPU-scaled HiDPI
    /// variants CG hides. See docs/display-notes.md (ResolutionService).
    private func cgsFallback(
        modeID: UInt32,
        on displayID: CGDirectDisplayID,
        scope: CGConfigureOption
    ) async -> Bool {
        // The commit can block while a link retrains: same cap as applyModeSync.
        let committed = await CGHelpers.runWithTimeout(seconds: 10, fallback: false) {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else {
                return false
            }

            let result = CGSConfigureDisplayMode(cfg, displayID, Int32(bitPattern: modeID))
            guard result == .success else {
                CGCancelDisplayConfiguration(cfg)
                return false
            }

            return CGCompleteDisplayConfiguration(cfg, scope) == .success
        }
        guard committed else { return false }
        // Commit propagates async; wait for mode-change events (not a blind sleep) then verify.
        // Right after a disconnect the mode lands about 1.3 s after the commit, behind an
        // intermediate step, so wait through several events.
        let target = Int32(bitPattern: modeID)
        let deadline = Date().addingTimeInterval(3)
        while CGDisplayCopyDisplayMode(displayID)?.ioDisplayModeID != target {
            guard Date() < deadline else { return false }
            await ReconfigEvents.shared.next(for: displayID, matching: .setModeFlag, timeout: deadline.timeIntervalSinceNow)
        }
        return true
    }
}
