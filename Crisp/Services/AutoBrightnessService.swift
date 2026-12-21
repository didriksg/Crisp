import Foundation
import IOKit
import CoreGraphics

// DisplayServices private API: the built-in's real brightness (0.0-1.0). Primary read; CoreDisplay cannot
// substitute (docs/brightness-notes.md, Auto brightness).
private let _DisplayServices_GetBrightness: (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32)? = {
    guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY) else { return nil }
    guard let sym = dlsym(handle, "DisplayServicesGetBrightness") else { return nil }
    return unsafeBitCast(sym, to: (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32).self)
}()
// CoreDisplay private API: the user-set brightness (0.0-1.0).
private let _CoreDisplay_GetBrightness: (@convention(c) (CGDirectDisplayID) -> Double)? = {
    guard let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY) else { return nil }
    guard let sym = dlsym(handle, "CoreDisplay_Display_GetUserBrightness") else { return nil }
    return unsafeBitCast(sym, to: (@convention(c) (CGDirectDisplayID) -> Double).self)
}()

/// Reads the built-in's brightness (macOS auto-adjusts it from ambient light) and syncs it to externals,
/// with no Intel-only LMU access.
@MainActor
final class AutoBrightnessService: ObservableObject, @unchecked Sendable {
    static let shared = AutoBrightnessService()
    private init() {
        loadPrefs()
    }

    // MARK: - State

    @Published var isEnabled: Bool = false {
        didSet {
            if isEnabled {
                needsRebaseline = true
                startPolling()
            } else {
                stopPolling()
            }
            savePrefs()
        }
    }

    /// Multiplier 0.5-1.5 on the built-in level when syncing.
    @Published var sensitivity: Double = 1.0 {
        didSet { savePrefs() }
    }

    /// On: externals keep their offset from the built-in and ride its changes. Off: they mirror its absolute
    /// level. Toggling on re-pins offsets from the current levels.
    @Published var relativeMode: Bool = true {
        didSet {
            if relativeMode { needsRebaseline = true }
            savePrefs()
            // Re-aim externals at once on a toggle: off snaps them to the built-in, on re-pins offsets (no movement).
            if isEnabled && !isLoadingPrefs {
                Task { @MainActor in
                    await applyBrightness(builtin: readBuiltinBrightness(), force: true)
                }
            }
        }
    }

    /// 0.0-1.0; 0 means unavailable or no built-in.
    @Published private(set) var builtinBrightness: Double = 0
    private var lastAppliedBrightness: Double = -1

    /// Per-display offset from the built-in (external minus built-in, percent). In memory only, kept across
    /// disconnects so a reconnected monitor gets it back.
    private var offsets: [CGDirectDisplayID: Double] = [:]
    /// Set when tracking (re)starts: the next apply re-pins offsets instead of moving anything.
    private var needsRebaseline = false
    /// Absolute mode's 30s grace (applyBrightness) keeps auto-sync from fighting the user's hand.
    private var lastExternalManualAdjust: Date?

    /// After the first poll attempt, success or not: tells "not polled yet" from "no built-in found".
    @Published private(set) var hasPolled: Bool = false

    // MARK: - Private

    private var pollingTask: Task<Void, Never>?
    private let pollingInterval: TimeInterval = 2.0
    /// Live built-in pushes sync externals at once; the 2s poll stays as a fallback heartbeat.
    private var builtinChangeObserver: NSObjectProtocol?
    private var externalAdjustObserver: NSObjectProtocol?
    private var builtinAdjustObserver: NSObjectProtocol?

    // MARK: - Builtin Brightness

    /// 0.0-1.0, nil without a built-in. Safe off the main thread.
    nonisolated func readBuiltinBrightness() -> Double? {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        guard displayCount > 0 else { return nil }

        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &displays, &displayCount)

        guard let builtinID = displays.first(where: { CGDisplayIsBuiltin($0) != 0 }) else {
            return nil
        }

        // DisplayServices first: the only API that tracks the real brightness here. Accept 0 as genuinely dark; do
        // not fall through to CoreDisplay on a dark-but-successful read (the bogus-100% bug, docs/brightness-notes.md).
        if let getBrightness = _DisplayServices_GetBrightness {
            var dsValue: Float = 0
            guard getBrightness(builtinID, &dsValue) == 0 else { return nil }
            return min(1.0, max(0.0, Double(dsValue)))
        }

        // Fallback: CoreDisplay (stale on macOS 26).
        let value = _CoreDisplay_GetBrightness?(builtinID) ?? 0
        if value > 0 {
            return min(1.0, max(0.0, value))
        }

        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &iter) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iter) }
        var service = IOIteratorNext(iter)
        while service != IO_OBJECT_NULL {
            defer { IOObjectRelease(service); service = IOIteratorNext(iter) }
            var floatValue: Float = 0
            let kr = IODisplayGetFloatParameter(service, 0, kIODisplayBrightnessKey as CFString, &floatValue)
            if kr == KERN_SUCCESS && floatValue > 0 {
                return min(1.0, max(0.0, Double(floatValue)))
            }
        }

        return nil
    }

    // MARK: - Polling

    private func startPolling() {
        stopPolling()
        pollingTask = Task.detached { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let brightness = self.readBuiltinBrightness()
                await self.applyBrightness(builtin: brightness)
                try? await Task.sleep(nanoseconds: UInt64(self.pollingInterval * 1_000_000_000))
            }
        }
        builtinChangeObserver = NotificationCenter.default.addObserver(
            forName: .crispBuiltinBrightnessDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.isEnabled else { return }
                await self.applyBrightness(builtin: self.readBuiltinBrightness())
            }
        }
        // Re-pin a display's offset on manual adjustment. Synchronous: the offset must land before any apply reads
        // it (docs/brightness-notes.md).
        externalAdjustObserver = NotificationCenter.default.addObserver(
            forName: .crispExternalManualAdjust, object: nil, queue: nil
        ) { [weak self] note in
            guard let self,
                  let id = note.userInfo?["displayID"] as? CGDirectDisplayID,
                  let value = note.userInfo?["value"] as? Double else { return }
            MainActor.assumeIsolated {
                guard self.isEnabled else { return }
                self.lastExternalManualAdjust = Date()
                guard self.relativeMode else { return }
                let builtinPct = (self.readBuiltinBrightness() ?? self.builtinBrightness) * 100.0
                self.offsets[id] = value - builtinPct
            }
        }
        // A manual built-in change is intent, not the ambient signal: re-pin so externals hold. Synchronous, so it
        // lands before the built-in subscription's apply drags them.
        builtinAdjustObserver = NotificationCenter.default.addObserver(
            forName: .crispBuiltinManualAdjust, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard self.isEnabled, self.relativeMode else { return }
                self.needsRebaseline = true
            }
        }
    }

    private func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
        if let obs = builtinChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            builtinChangeObserver = nil
        }
        if let obs = externalAdjustObserver {
            NotificationCenter.default.removeObserver(obs)
            externalAdjustObserver = nil
        }
        if let obs = builtinAdjustObserver {
            NotificationCenter.default.removeObserver(obs)
            builtinAdjustObserver = nil
        }
    }

    @MainActor
    private func applyBrightness(builtin: Double?, force: Bool = false) async {
        builtinBrightness = builtin ?? 0
        hasPolled = true

        // A read of 0 is real (a failed read is nil), so externals follow the built-in all the way down (#288).
        guard let builtin else { return }

        // Apply only on a >2% change, unless forced (a mode toggle re-aims externals now).
        guard force || abs(builtin - lastAppliedBrightness) >= 0.02 else { return }

        // Absolute mode: a fresh manual external adjustment wins for 30s (relative mode absorbs it); force bypasses.
        if !force, !relativeMode, let last = lastExternalManualAdjust,
           Date().timeIntervalSince(last) < 30 { return }

        let builtinPct = builtin * 100.0
        // Relative mode pins offsets on the first apply after tracking starts, so nothing snaps.
        let rebaselineNow = relativeMode && needsRebaseline
        needsRebaseline = false

        let snapshot = DisplayManagerAccessor.shared.displays
        let builtinDisplay = snapshot.first(where: { $0.isBuiltin })
        let builtinLinear = builtinDisplay.flatMap {
            BrightnessService.shared.linearBrightness(for: $0.displayID)
        }
        for display in snapshot {
            guard !display.isBuiltin else { continue }

            let target: Double
            if relativeMode {
                if rebaselineNow || offsets[display.displayID] == nil {
                    offsets[display.displayID] = display.brightness - builtinPct
                }
                let offset = offsets[display.displayID] ?? 0
                // Clamp to the display's own ceiling, not 100: with Extra Brightness 100 would drag a boosted display down.
                target = min(display.maxBrightness, max(0.0, builtinPct + offset))
            } else if SettingsService.shared.matchBrightnessByLuminance, let builtinLinear,
                      let builtinMaxNits = builtinDisplay?.nominalMaxNits,
                      let externalMaxNits = display.nominalMaxNits {
                // Absolute means absolute luminance, not equal percentages (docs/brightness-notes.md); same calibration as Combined.
                let matched = CombinedBrightnessMath.externalBrightnessMatchingBuiltin(
                    builtinLinear: builtinLinear,
                    builtinMaxNits: builtinMaxNits,
                    externalMaxNits: externalMaxNits,
                    builtinAdjustment: SettingsService.shared.combinedBuiltinBrightnessFactor,
                    softwareRoute: BrightnessService.shared.brightnessControlRow(for: display).shown == .software)
                target = min(display.maxBrightness, max(0.0, matched * sensitivity))
            } else {
                target = min(display.maxBrightness, max(0.0, builtin * sensitivity * 100.0))
            }

            let current = display.brightness
            if abs(current - target) >= 2.0 {
                // Short glide (~0.4s, the DDC write floor): the built-in subscription re-aims continuously, so a longer one
                // makes the external trail it (docs/brightness-notes.md).
                BrightnessService.shared.setBrightnessSmooth(
                    target, for: display, isAutoAdjust: true, duration: 0.4)
            }
        }
        lastAppliedBrightness = builtin
    }

    // MARK: - Persistence

    private let enabledKey = "crisp.AutoBrightnessEnabled"
    private let sensitivityKey = "crisp.AutoBrightnessSensitivity"
    private let relativeKey = "crisp.AutoBrightnessRelative"
    /// Assigning one property fires its didSet, which would write the other not-yet-loaded defaults over stored values.
    private var isLoadingPrefs = false

    private func loadPrefs() {
        isLoadingPrefs = true
        defer { isLoadingPrefs = false }
        isEnabled = UserDefaults.standard.bool(forKey: enabledKey)
        if UserDefaults.standard.object(forKey: sensitivityKey) != nil {
            sensitivity = UserDefaults.standard.double(forKey: sensitivityKey)
        }
        if UserDefaults.standard.object(forKey: relativeKey) != nil {
            relativeMode = UserDefaults.standard.bool(forKey: relativeKey)
        } else if UserDefaults.standard.object(forKey: enabledKey) != nil {
            // Upgrade migration: installs from before relativeMode existed used
            // absolute-mirror behavior; keep it instead of silently switching
            // them to relative offsets. Fresh installs keep the relative default.
            relativeMode = false
        }
    }

    private func savePrefs() {
        guard !isLoadingPrefs else { return }
        UserDefaults.standard.set(isEnabled, forKey: enabledKey)
        UserDefaults.standard.set(sensitivity, forKey: sensitivityKey)
        UserDefaults.standard.set(relativeMode, forKey: relativeKey)
    }
}

// MARK: - Display Manager Accessor

@MainActor
final class DisplayManagerAccessor {
    static let shared = DisplayManagerAccessor()
    var displays: [DisplayInfo] = []
    private init() {}
}
