import Foundation
import IOKit
import IOKit.graphics
import CoreGraphics
import AppKit
import os.log

@_silgen_name("CGDisplayIOServicePort")
private func CGDisplayIOServicePort(_ display: CGDirectDisplayID) -> io_service_t

// DisplayServices private framework, via dlsym: built-in brightness on Apple Silicon (no IODisplayConnect).
private let _DSSetBrightness = privateSymbol(PrivateFramework.displayServices, "DisplayServicesSetBrightness",
    as: (@convention(c) (CGDirectDisplayID, Float) -> Int32).self)
let displayServicesGetBrightness = privateSymbol(PrivateFramework.displayServices, "DisplayServicesGetBrightness",
    as: (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32).self)
private let _DSSetLinearBrightness = privateSymbol(PrivateFramework.displayServices, "DisplayServicesSetLinearBrightness",
    as: (@convention(c) (CGDirectDisplayID, Float) -> Int32).self)
private let _DSGetLinearBrightness = privateSymbol(PrivateFramework.displayServices, "DisplayServicesGetLinearBrightness",
    as: (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32).self)
private let _DSCanChangeBrightness = privateSymbol(PrivateFramework.displayServices, "DisplayServicesCanChangeBrightness",
    as: (@convention(c) (CGDirectDisplayID) -> Bool).self)

// DisplayServices change notifications keep the UI live: register(did, passthrough, callback) plus a
// 5-arg callback. The callback gets no value: read it back with DisplayServicesGetBrightness.
private typealias DSBrightnessChangeHandler = @convention(c) (
    UnsafeMutableRawPointer?, CGDirectDisplayID,
    UnsafeMutableRawPointer?, UnsafeRawPointer?, UnsafeRawPointer?
) -> Void

private let _DSRegisterBrightnessChange = privateSymbol(
    PrivateFramework.displayServices, "DisplayServicesRegisterForBrightnessChangeNotifications",
    as: (@convention(c) (CGDirectDisplayID, UInt32, DSBrightnessChangeHandler) -> Int32).self)
private let _DSUnregisterBrightnessChange = privateSymbol(
    PrivateFramework.displayServices, "DisplayServicesUnregisterForBrightnessChangeNotifications",
    as: (@convention(c) (CGDirectDisplayID, UInt32) -> Int32).self)

/// Fires when a display's brightness changes from any source. Must be a capture-free top-level function (@convention(c)).
private func _crispNativeBrightnessChanged(
    _ passthrough: UnsafeMutableRawPointer?,
    _ did: CGDirectDisplayID,
    _ name: UnsafeMutableRawPointer?,
    _ sender: UnsafeRawPointer?,
    _ info: UnsafeRawPointer?
) {
    guard let get = displayServicesGetBrightness else { return }
    var v: Float = 0
    guard get(did, &v) == 0 else { return }
    let value = Double(v) * 100.0
    Task { @MainActor in
        guard let display = DisplayManagerAccessor.shared.displays.first(where: { $0.displayID == did })
        else { return }
        guard display.brightness <= 100.0 else { return }
        // Skip sub-0.5% jitter to avoid redundant @Published churn.
        guard abs(display.brightness - value) >= 0.5 else { return }
        display.brightness = value
        // Drives auto-brightness off this live change, so externals follow the built-in at once (#12).
        guard display.isBuiltin else { return }
        NotificationCenter.default.post(name: .crispBuiltinBrightnessDidChange, object: nil)
    }
}

extension Notification.Name {
    /// Posted when the built-in display's brightness changes (keys, ambient auto-brightness).
    static let crispBuiltinBrightnessDidChange = Notification.Name("crisp.builtinBrightnessDidChange")
    /// Posted for a manual change to an EXTERNAL display. userInfo: "displayID", "value" (0-100).
    static let crispExternalManualAdjust = Notification.Name("crisp.externalManualAdjust")
    /// Posted for a manual change to the BUILT-IN from Crisp, apart from the ambient signal auto-brightness follows.
    static let crispBuiltinManualAdjust = Notification.Name("crisp.builtinManualAdjust")
}

// MARK: - BrightnessService

final class BrightnessService: @unchecked Sendable {
    static let shared = BrightnessService()
    private init() {
        forcedSoftwareUUIDs = Set(UserDefaults.standard.stringArray(forKey: Self.forcedSoftwareKey) ?? [])
        lowDimmingOffUUIDs = Set(UserDefaults.standard.stringArray(forKey: Self.lowDimmingOffKey) ?? [])
    }

    private let queue = DispatchQueue(label: "com.crisp.brightness", qos: .userInitiated)

    // MARK: - Per-display Animators (main thread only)

    /// One animator per display. Accessed only on the main thread.
    private var animators: [CGDirectDisplayID: BrightnessAnimator] = [:]

    private func animator(for displayID: CGDirectDisplayID) -> BrightnessAnimator {
        if let existing = animators[displayID] { return existing }
        let a = BrightnessAnimator()
        animators[displayID] = a
        return a
    }

    /// Cancel any running brightness animation for a display.
    /// Call this before starting an instant (non-animated) change.
    @MainActor
    func cancelAnimation(for displayID: CGDirectDisplayID) {
        animators[displayID]?.cancel()
    }

    @MainActor
    func inFlightTarget(for displayID: CGDirectDisplayID) -> Double? {
        animators[displayID]?.pendingTarget
    }

    // MARK: - Manual Adjust Cooldown

    /// The panel's external poll skips for a few seconds after this, so it does not fight a live drag.
    private(set) var lastManualAdjustDate: Date? = nil
    private let manualAdjustLock = NSLock()

    // MARK: - Software Brightness Factors

    /// Stores the current software brightness factor per display (0.01–1.0).
    private var softwareBrightnessFactors: [CGDirectDisplayID: Double] = [:]
    private let softwareBrightnessLock = NSLock()

    /// UUID-keyed like GammaPersistenceKey (#32): a raw ID could hand this dimming factor to another display.
    private func softBrightnessKey(for displayID: CGDirectDisplayID) -> String {
        if let uuid = CGHelpers.uuidString(for: displayID) {
            return "crisp.softBrightness.uuid.\(uuid)"
        }
        // UUID lookup failed (display just went offline): legacy raw-ID key.
        return Self.legacySoftBrightnessKey(for: displayID)
    }

    private static func legacySoftBrightnessKey(for displayID: CGDirectDisplayID) -> String {
        "crisp.softBrightness_\(displayID)"
    }

    /// Moves legacy displayID-keyed factors onto the UUID key. Same rules as
    /// GammaService.migrateLegacyStateIfNeeded: idempotent, never overwrites a UUID entry, leaves a legacy
    /// key with no live display alone.
    @MainActor
    func migrateLegacySoftBrightnessIfNeeded(for displays: [DisplayInfo]) {
        let defaults = UserDefaults.standard
        for display in displays {
            let legacyKey = Self.legacySoftBrightnessKey(for: display.displayID)
            guard defaults.object(forKey: legacyKey) != nil else { continue }
            let uuidKey = "crisp.softBrightness.uuid.\(display.displayUUID)"
            if defaults.object(forKey: uuidKey) == nil {
                defaults.set(defaults.double(forKey: legacyKey), forKey: uuidKey)
            }
            defaults.removeObject(forKey: legacyKey)
        }
    }

    private func saveSoftwareBrightness(factor: Double, for displayID: CGDirectDisplayID) {
        UserDefaults.standard.set(factor, forKey: softBrightnessKey(for: displayID))
    }

    private func loadSoftwareBrightness(for displayID: CGDirectDisplayID) -> Double? {
        let key = softBrightnessKey(for: displayID)
        guard UserDefaults.standard.object(forKey: key) != nil else { return nil }
        return UserDefaults.standard.double(forKey: key)
    }

    func currentSoftwareBrightness(for displayID: CGDirectDisplayID) -> Double? {
        softwareBrightnessLock.withLock { softwareBrightnessFactors[displayID] }
    }

    // MARK: - DDC Availability Cache

    private static let log = Logger(subsystem: "com.crisp.app", category: "brightness")

    /// nil: not yet known. true: a DDC write succeeded once. false: DDC failed, use the gamma fallback.
    private var ddcAvailable: [CGDirectDisplayID: Bool] = [:]
    private let ddcAvailableLock = NSLock()

    private var ddcMaxBrightness: [CGDirectDisplayID: UInt16] = [:]

    /// UUIDs the user routed onto software brightness for good. A monitor that acks DDC writes but never
    /// applies them can never trip the three-failed-writes latch. The whole 0-100 range takes the gamma path.
    /// Guarded by ddcAvailableLock (the write path reads it off-main).
    private static let forcedSoftwareKey = "crisp.brightnessForcedSoftware"
    private var forcedSoftwareUUIDs: Set<String> = []
    /// Displays (by UUID) whose low end stays on the backlight alone, without the gamma dim (#455). Same lock.
    private static let lowDimmingOffKey = "crisp.brightnessLowDimmingOff"
    private var lowDimmingOffUUIDs: Set<String> = []
    /// A successful brightness write since the display came online: tells a monitor that lost DDC from one
    /// that never had it (BrightnessControlRoute). Same lock.
    private var ddcAnswered: Set<CGDirectDisplayID> = []
    /// Monitors (by UUID) that took a brightness write this session. Kept across a topology change, which
    /// clears `ddcAnswered` with the latch: a monitor that went deaf then latches again, and the panel's
    /// line (Row.lostHardware) must come back. Same lock.
    private var ddcAnsweredUUIDs: Set<String> = []

    // MARK: - Public API

    /// Both private DisplayServices symbols must resolve, or a linear value fed to the percent API lands wrong.
    static let supportsLinearBrightness = _DSSetLinearBrightness != nil && _DSGetLinearBrightness != nil

    /// Linear luminance; times DisplayInfo.nominalMaxNits gives estimated nits.
    func linearBrightness(for displayID: CGDirectDisplayID) -> Double? {
        guard let get = _DSGetLinearBrightness else { return nil }
        var value: Float = 0
        guard get(displayID, &value) == 0 else { return nil }
        return min(1.0, max(0.0, Double(value)))
    }

    /// `animated` glides the slider to the read value (the poll, so auto-adjust reads as motion); the default
    /// snaps (load, wake).
    @MainActor
    func refreshBrightness(for display: DisplayInfo, animated: Bool = false) async {
        // Boosted above 100 the hardware reads back ~100: adopting it would snap the slider out of the boost region.
        if display.brightness > 100.0 { return }
        let displayID = display.displayID

        let hdrNative = ddcAvailableLock.withLock { hdrNativeDisplays.contains(displayID) }
        if display.hasNativeBrightness || hdrNative {
            let brightness = await withCheckedContinuation { continuation in
                queue.async { [weak self] in
                    continuation.resume(returning: self?.nativeBrightness(for: displayID))
                }
            }
            if let b = brightness {
                // macOS already moved the backlight: glide the displayed value, no hardware write. Sub-0.5%
                // moves are imperceptible, so those are just set.
                if animated, abs(b - display.brightness) >= 0.5 {
                    animator(for: displayID).animate(
                        from: display.brightness, to: b,
                        steps: max(8, Int(1.0 / 0.008)), duration: 1.0
                    ) { [weak display] value, _ in
                        display?.brightness = value
                    }
                } else {
                    display.brightness = b
                }
            }
        } else {
            let readToken = ddcPumpLock.withLock {
                ddcOperationGeneration.currentToken(for: displayID)
            }
            // DDC already known unavailable: nothing to read back from gamma
            // tables, so leave the value as-is.
            let knownUnavailable: Bool = ddcAvailableLock.withLock {
                ddcAvailable[displayID] == false
            }
            if knownUnavailable || display.ddcOff {
                return
            }
            // In HDR or on the Software choice the slider is the gamma level; the monitor's 0x10 says nothing about it (#380).
            let hdrDimmed = ddcAvailableLock.withLock { hdrDimmedDisplays.contains(displayID) }
            if hdrDimmed || isSoftwareForced(displayID: displayID) {
                return
            }

            DDCService.shared.readAsync(
                displayID: displayID,
                command: DDCService.brightnessVCP
            ) { [weak self] result in
                guard let self else { return }
                if let result = result, result.max > 0 {
                    let brightness = Double(result.current) / Double(result.max) * 100.0
                    let firstRead: Bool? = self.ddcPumpLock.withLock {
                        guard self.ddcOperationGeneration.isCurrentTopology(
                            readToken, for: displayID
                        ) else { return nil }
                        return self.ddcAvailableLock.withLock {
                            let firstRead = self.ddcAvailable[displayID] != true
                            self.ddcAvailable[displayID] = true
                            self.ddcMaxBrightness[displayID] = result.max
                            return firstRead
                        }
                    }
                    guard let firstRead else { return }
                    if firstRead {
                        Self.log.notice("display \(displayID, privacy: .public): DDC brightness read ok \(result.current, privacy: .public)/\(result.max, privacy: .public), brightness over DDC")
                    }
                    Task { @MainActor in
                        // DDC reads quantize: adopt one only on first seed or a change large enough to be a real external move.
                        self.ddcPumpLock.withLock {
                            guard self.ddcOperationGeneration.isLatestRequest(
                                readToken, for: displayID
                            ) else { return }
                            if firstRead || abs(brightness - display.brightness) > 3.0 {
                                display.brightness = brightness
                            }
                        }
                    }
                }
                // A failed read does not mean DDC is unavailable: many monitors accept writes but never answer reads
                // (docs/ddc-notes.md). Leave availability undetermined so the write path decides.
            }
        }
    }

    private var observedNativeIDs: Set<CGDirectDisplayID> = []

    /// Subscribes to change notifications for every display macOS dims itself. Idempotent.
    @MainActor
    func startObservingNativeBrightness(for displays: [DisplayInfo]) {
        guard let register = _DSRegisterBrightnessChange,
              let unregister = _DSUnregisterBrightnessChange else { return }
        let wanted = Set(displays.filter(\.hasNativeBrightness).map(\.displayID))
            .union(ddcAvailableLock.withLock { hdrNativeDisplays })
        for id in observedNativeIDs.subtracting(wanted) { _ = unregister(id, id) }
        for id in wanted.subtracting(observedNativeIDs) { _ = register(id, id, _crispNativeBrightnessChanged) }
        observedNativeIDs = wanted
    }

    @MainActor
    func setBrightness(_ brightness: Double, for display: DisplayInfo, isAutoAdjust: Bool = false) async {
        let clamped = max(0.0, min(display.maxBrightness, brightness))
        // Hardware sees 0...100 only; above that is the EDR overlay's.
        let hardware = min(clamped, 100.0)
        let isBuiltin = display.isBuiltin
        let displayID = display.displayID

        // A direct manual write wins over any in-flight glide, which would keep writing stale values against a drag.
        if !isAutoAdjust {
            cancelAnimation(for: displayID)
        }

        // Record manual adjust time so auto-brightness can honour the cooldown period.
        if !isAutoAdjust {
            manualAdjustLock.withLock {
                lastManualAdjustDate = Date()
            }
            PresetService.shared.noteManualChange()
            noteManualBrightnessChange(displayID: displayID, isBuiltin: isBuiltin, value: clamped)
        }

        if display.hasNativeBrightness {
            let value = Float(hardware / 100.0)
            display.brightness = clamped
            queue.async { [weak self] in
                self?.setNativeBrightness(value, for: displayID)
            }
        } else {
            display.brightness = clamped
            // Above 100 the transfer table belongs to the boost sync (BrightnessBoostService.syncOverlay).
            if clamped <= 100 {
                let currentStatus: Bool? = ddcAvailableLock.withLock { ddcAvailable[displayID] }

                if currentStatus == false {
                    applyLatestSoftwareBrightness(hardware, for: displayID)
                } else {
                    writeDDCBrightnessCoalesced(percent: hardware, for: displayID)
                }
            } else {
                holdNativeAtFullUnderBoost(for: displayID)
            }
        }
        BrightnessBoostService.shared.syncOverlay(for: display)
    }

    /// Broadcasts a manual change so auto-brightness can react: an external change re-pins that display's
    /// offset; a built-in change re-pins all offsets (externals hold).
    private func noteManualBrightnessChange(displayID: CGDirectDisplayID, isBuiltin: Bool, value: Double) {
        if isBuiltin {
            NotificationCenter.default.post(name: .crispBuiltinManualAdjust, object: nil)
        } else {
            NotificationCenter.default.post(
                name: .crispExternalManualAdjust,
                object: nil,
                userInfo: ["displayID": displayID, "value": value]
            )
        }
    }

    /// Sets the built-in in linear luminance, then reads back the native slider value. A no-op without
    /// `supportsLinearBrightness`, which callers check first.
    @MainActor
    func setBuiltinLinearBrightness(_ linearBrightness: Double, for display: DisplayInfo) async {
        guard display.isBuiltin, let set = _DSSetLinearBrightness else { return }
        let displayID = display.displayID
        let target = min(1.0, max(0.0, linearBrightness))
        cancelAnimation(for: displayID)
        manualAdjustLock.withLock { lastManualAdjustDate = Date() }
        PresetService.shared.noteManualChange()
        noteManualBrightnessChange(displayID: displayID, isBuiltin: true, value: display.brightness)

        let userBrightness: Double? = await withCheckedContinuation { continuation in
            queue.async {
                guard set(displayID, Float(target)) == 0, let get = displayServicesGetBrightness else {
                    continuation.resume(returning: nil)
                    return
                }
                var user: Float = 0
                continuation.resume(returning: get(displayID, &user) == 0 ? Double(user) * 100.0 : nil)
            }
        }
        if let userBrightness { display.brightness = userBrightness }
        BrightnessBoostService.shared.syncOverlay(for: display)
    }

    /// Smooth version. The animation is linear in nits; macOS maps each tick to its nonlinear curve.
    @MainActor
    func setBuiltinLinearBrightnessSmooth(
        _ linearBrightness: Double,
        for display: DisplayInfo,
        duration: TimeInterval = 0.20,
        onSettled: (@MainActor @Sendable (Double) -> Void)? = nil
    ) {
        guard display.isBuiltin, let set = _DSSetLinearBrightness else { return }
        let displayID = display.displayID
        let target = min(1.0, max(0.0, linearBrightness))
        let from = self.linearBrightness(for: displayID) ?? target
        manualAdjustLock.withLock { lastManualAdjustDate = Date() }
        PresetService.shared.noteManualChange()
        noteManualBrightnessChange(displayID: displayID, isBuiltin: true, value: display.brightness)

        let anim = animator(for: displayID)
        let estimatedTarget = CombinedBrightnessMath.estimatedBuiltinPercent(forLinear: target)
        let steppingUp = target >= from
        // Keep pendingTarget in 0...100 percent, not 0...1 linear: a handoff to per-display keys must step from
        // ~80% to 81.25%, not treat 0.602 linear as 0.602% and slam to 6.25%.
        let initialReported = steppingUp
            ? max(display.brightness, estimatedTarget)
            : min(display.brightness, estimatedTarget)
        anim.animate(
            from: from,
            to: target,
            reportedTarget: initialReported,
            steps: max(8, Int(duration / 0.016)),
            duration: duration
        ) { [weak self, weak display, weak anim] value, isLast in
            guard let anim else { return }
            let animGen = anim.currentGeneration
            // DisplayServices calls are IPC: off main, publish the read-back on main.
            self?.queue.async {
                guard set(displayID, Float(value)) == 0, let get = displayServicesGetBrightness else { return }
                var user: Float = 0
                guard get(displayID, &user) == 0 else { return }
                let brightness = Double(user) * 100.0
                DispatchQueue.main.async {
                    guard let display, anim.currentGeneration == animGen else { return }
                    display.brightness = brightness
                    if let pending = anim.pendingTarget,
                       (steppingUp && brightness > pending) || (!steppingUp && brightness < pending) {
                        anim.updatePendingTarget(brightness, generation: animGen)
                    }
                    BrightnessBoostService.shared.syncOverlay(for: display)
                    if isLast { onSettled?(brightness) }
                }
            }
        }
    }

    // MARK: - Coalescing DDC Writer

    private struct PendingDDCTarget {
        let percent: Double
        let token: DDCOperationGeneration.Token
    }

    /// Latest target per display: one DDC write in flight, intermediate targets dropped, so a fast drag never
    /// queues stale writes behind the slow I2C bus.
    private var pendingDDCTarget: [CGDirectDisplayID: PendingDDCTarget] = [:]
    private var ddcPumpActive: Set<CGDirectDisplayID> = []
    /// Consecutive failed writes, so one dropped command cannot latch software gamma (see pumpDDCWrite).
    private var ddcFailStreak: [CGDirectDisplayID: Int] = [:]
    private var ddcSettleLatch = DDCSettleLatch()
    private var ddcOperationGeneration = DDCOperationGeneration()
    private var lastDDCWriteInstant: [CGDirectDisplayID: DispatchTime] = [:]
    private let ddcPumpLock = NSLock()

    /// Minimum spacing between DDC writes to one display (docs/ddc-notes.md): about 20 per second.
    private let minDDCWriteInterval: TimeInterval = 0.05

    /// Externals in HDR: the whole 0-100 range dims in software (docs/brightness-notes.md). Set by
    /// BrightnessBoostService. Guarded by ddcAvailableLock.
    private var hdrDimmedDisplays: Set<CGDirectDisplayID> = []
    /// HDR externals whose brightness macOS sets itself (#380): Crisp writes that, not the gamma dim. Same lock.
    private var hdrNativeDisplays: Set<CGDirectDisplayID> = []

    private func applyLatestSoftwareBrightness(_ percent: Double, for displayID: CGDirectDisplayID) {
        let token = ddcPumpLock.withLock {
            ddcOperationGeneration.nextRequest(for: displayID)
        }
        let native = ddcAvailableLock.withLock { hdrNativeDisplays.contains(displayID) }
        queue.async { [weak self] in
            guard let self else { return }
            let isLatest = self.ddcPumpLock.withLock {
                self.ddcOperationGeneration.isLatestRequest(token, for: displayID)
            }
            guard isLatest else { return }
            if native {
                self.setNativeBrightness(Float(percent / 100.0), for: displayID)
            } else {
                self.setSoftwareBrightness(percent, for: displayID)
            }
        }
    }

    private func writeDDCBrightnessCoalesced(
        percent: Double, for displayID: CGDirectDisplayID, preview: Bool = true
    ) {
        // Single choke point for DDC brightness writes: HDR or a forced software route sends the full range to
        // gamma. DDC resumes when HDR goes off; the forced route stays until the row is set back to Hardware.
        let hdrDimmed = ddcAvailableLock.withLock { hdrDimmedDisplays.contains(displayID) }
        if hdrDimmed || isSoftwareForced(displayID: displayID) {
            applyLatestSoftwareBrightness(percent, for: displayID)
            return
        }
        ddcPumpLock.lock()
        let token = ddcOperationGeneration.nextRequest(for: displayID)
        pendingDDCTarget[displayID] = PendingDDCTarget(percent: percent, token: token)
        let alreadyPumping = ddcPumpActive.contains(displayID)
        if !alreadyPumping { ddcPumpActive.insert(displayID) }
        ddcPumpLock.unlock()

        let ddcStatus = ddcAvailableLock.withLock { ddcAvailable[displayID] }
        queue.async { [weak self] in
            guard let self, preview else { return }
            let isLatest = self.ddcPumpLock.withLock {
                self.ddcOperationGeneration.isLatestRequest(token, for: displayID)
            }
            guard isLatest else { return }
            if ddcStatus == nil {
                self.setSoftwareBrightness(percent, for: displayID)
            } else if ddcStatus == true {
                let dim = CombinedBrightnessMath.gammaBlendPercent(
                    brightness: percent, threshold: self.gammaBlendThreshold(for: displayID))
                if dim < 100.0 {
                    self.setSoftwareBrightness(dim, for: displayID)
                } else if let factor = self.currentSoftwareBrightness(for: displayID), factor < 1.0 {
                    self.setSoftwareBrightness(100.0, for: displayID)
                }
            }
        }
        // Queue the visible preview before hardware work can complete and clear it.
        if !alreadyPumping { pumpDDCWrite(for: displayID, topology: token) }
    }

    private func pumpDDCWrite(
        for displayID: CGDirectDisplayID,
        topology: DDCOperationGeneration.Token
    ) {
        ddcPumpLock.lock()
        guard ddcOperationGeneration.isCurrentTopology(topology, for: displayID) else {
            ddcPumpLock.unlock()
            return
        }
        // Peek, do not consume: a newer drag value that arrives during the pacing wait must supersede this one.
        guard pendingDDCTarget[displayID] != nil else {
            ddcPumpActive.remove(displayID)
            ddcPumpLock.unlock()
            return
        }
        let last = lastDDCWriteInstant[displayID]
        ddcPumpLock.unlock()

        // Pace writes: back-to-back writes flood the DDC/CI bus.
        if let last {
            let now = DispatchTime.now()
            let elapsed = now.uptimeNanoseconds >= last.uptimeNanoseconds
                ? Double(now.uptimeNanoseconds - last.uptimeNanoseconds) / 1_000_000_000
                : minDDCWriteInterval
            let remaining = minDDCWriteInterval - elapsed
            if remaining > 0 {
                queue.asyncAfter(deadline: .now() + remaining) { [weak self] in
                    self?.pumpDDCWrite(for: displayID, topology: topology)
                }
                return
            }
        }

        ddcPumpLock.lock()
        guard ddcOperationGeneration.isCurrentTopology(topology, for: displayID) else {
            ddcPumpLock.unlock()
            return
        }
        guard let target = pendingDDCTarget.removeValue(forKey: displayID) else {
            ddcPumpActive.remove(displayID)
            ddcPumpLock.unlock()
            return
        }
        lastDDCWriteInstant[displayID] = .now()
        let percent = target.percent

        // Denormalize to the native DDC range; unknown max defaults to 100.
        let knownMax: UInt16 = ddcAvailableLock.withLock {
            ddcMaxBrightness[displayID] ?? 100
        }
        let ddcValue = UInt16(((percent / 100.0) * Double(knownMax)).rounded())

        DDCService.shared.writeAsync(
            displayID: displayID,
            command: DDCService.brightnessVCP,
            value: ddcValue
        ) { [weak self] success in
            guard let self else { return }
            if success {
                self.ddcWriteSucceeded(target, for: displayID)
            } else {
                self.ddcWriteFailed(target, for: displayID)
            }
        }
        // Topology invalidation stays behind the enqueue, so a reconnect cannot put an old request after the new
        // display's first one.
        ddcPumpLock.unlock()
    }

    /// The write landed: settle the software preview this target left (a stale gamma dim would stack on the
    /// hardware value) and hand the pump the next target.
    private func ddcWriteSucceeded(_ target: PendingDDCTarget, for displayID: CGDirectDisplayID) {
        let settled: (firstSuccess: Bool, hasNewerTarget: Bool)? = ddcPumpLock.withLock {
            guard ddcOperationGeneration.isCurrentTopology(target.token, for: displayID) else {
                return nil
            }
            let firstSuccess = ddcAvailableLock.withLock { () -> Bool in
                let was = ddcAvailable[displayID]
                ddcAvailable[displayID] = true
                // Not `was != true`: a good read sets `ddcAvailable` before the first write does.
                if ddcAnswered.insert(displayID).inserted, let uuid = CGHelpers.uuidString(for: displayID) {
                    ddcAnsweredUUIDs.insert(uuid)
                }
                return was != true
            }
            ddcFailStreak[displayID] = 0
            return (firstSuccess, pendingDDCTarget[displayID] != nil)
        }
        guard let settled else { return }
        if settled.firstSuccess {
            Self.brightnessRouteChanged()
            Self.log.notice("display \(displayID, privacy: .public): DDC brightness write acknowledged, brightness over DDC")
        }
        if settled.hasNewerTarget {
            pumpDDCWrite(for: displayID, topology: target.token)
            return
        }
        queue.async {
            // Decide under the lock, write outside it: setSoftwareBrightness is a WindowServer IPC plus a defaults
            // write, and the refresh path takes this lock on main.
            let settle: Bool = self.ddcPumpLock.withLock {
                self.ddcOperationGeneration.isLatestRequest(target.token, for: displayID)
                    && self.pendingDDCTarget[displayID] == nil
            }
            if settle {
                let softwarePercent = CombinedBrightnessMath.gammaBlendPercent(
                    brightness: target.percent, threshold: self.gammaBlendThreshold(for: displayID))
                self.setSoftwareBrightness(softwarePercent, for: displayID)
            }
            self.pumpDDCWrite(for: displayID, topology: target.token)
        }
    }

    /// Latches to software only after three consecutive failures (docs/ddc-notes.md).
    private func ddcWriteFailed(_ target: PendingDDCTarget, for displayID: CGDirectDisplayID) {
        let timedOut = DDCService.shared.isDeafToWrites(displayID)
        let outcome: (streak: Int, fallback: PendingDDCTarget?)? = ddcPumpLock.withLock {
            guard ddcOperationGeneration.isCurrentTopology(target.token, for: displayID) else {
                return nil
            }
            let streak = (ddcFailStreak[displayID] ?? 0) + 1
            ddcFailStreak[displayID] = streak
            ddcSettleLatch.writeFailed(displayID, latched: streak == 3, timedOut: timedOut)
            guard streak >= 3 else { return (streak, nil) }
            ddcAvailableLock.withLock { ddcAvailable[displayID] = false }
            let latest = pendingDDCTarget.removeValue(forKey: displayID) ?? target
            ddcPumpActive.remove(displayID)
            return (streak, latest)
        }
        guard let outcome else { return }
        guard let fallback = outcome.fallback else {
            // Still inside the grace window: keep DDC, let the pump take the
            // next target (or stand down if there is none).
            pumpDDCWrite(for: displayID, topology: target.token)
            return
        }
        if outcome.streak == 3 {
            Self.brightnessRouteChanged()
            Self.log.notice("display \(displayID, privacy: .public): 3 consecutive DDC brightness writes failed, brightness now software gamma")
        }
        queue.async {
            let isLatest = self.ddcPumpLock.withLock {
                self.ddcOperationGeneration.isLatestRequest(fallback.token, for: displayID)
            }
            guard isLatest else { return }
            self.setSoftwareBrightness(fallback.percent, for: displayID)
        }
    }

    // MARK: - Smooth Brightness Transitions

    /// Animates to `targetBrightness`. DDC writes go through the coalescing pump; gamma and IOKit writes take
    /// every step. Cancels any earlier animation for the display.
    @MainActor
    func setBrightnessSmooth(
        _ targetBrightness: Double,
        for display: DisplayInfo,
        isAutoAdjust: Bool = false,
        duration: TimeInterval = 0.20
    ) {
        let clamped = max(0.0, min(display.maxBrightness, targetBrightness))
        let displayID = display.displayID
        let fromBrightness = display.brightness

        if !isAutoAdjust {
            manualAdjustLock.withLock {
                lastManualAdjustDate = Date()
            }
            PresetService.shared.noteManualChange()
            noteManualBrightnessChange(displayID: displayID, isBuiltin: display.isBuiltin, value: clamped)
        }

        let anim = animator(for: displayID)

        // ~125 Hz: NSSlider renders discretely, so the step rate is the knob's frame rate.
        // One step applies at once when the user turned smooth changes off (#272).
        let instant = !isAutoAdjust && !display.isBuiltin && !SettingsService.shared.smoothBrightnessChanges
        let smoothSteps = instant ? 1 : max(8, Int(duration / 0.008))

        if display.hasNativeBrightness {
            anim.animate(from: fromBrightness, to: clamped, steps: smoothSteps, duration: duration) { [weak self, weak display] value, _ in
                guard let self, let display else { return }
                display.brightness = value
                let floatVal = Float(min(value, 100.0) / 100.0)
                self.queue.async { self.setNativeBrightness(floatVal, for: displayID) }
                BrightnessBoostService.shared.syncOverlay(for: display)
            }
        } else {
            let currentStatus: Bool? = ddcAvailableLock.withLock { ddcAvailable[displayID] }

            if currentStatus == false {
                // Software path: the transfer-table write is a synchronous WindowServer call, so it runs off main or the
                // glide stalls.
                anim.animate(from: fromBrightness, to: clamped,
                             steps: smoothSteps, duration: duration) { [weak self, weak display] value, _ in
                    guard let self, let display else { return }
                    display.brightness = value
                    // Above 100 the boost sync owns the transfer table (see setBrightness).
                    if value <= 100 {
                        self.applyLatestSoftwareBrightness(value, for: displayID)
                    } else {
                        self.holdNativeAtFullUnderBoost(for: displayID)
                    }
                    BrightnessBoostService.shared.syncOverlay(for: display)
                }
            } else {
                // DDC path, routed through the coalescing writer so steps that
                // outpace the I2C bus are dropped instead of queued.
                anim.animate(from: fromBrightness, to: clamped,
                             steps: smoothSteps, duration: duration) { [weak self, weak display] value, _ in
                    guard let self, let display else { return }
                    display.brightness = value
                    // Above 100 the boost sync owns the transfer table (see setBrightness).
                    if value <= 100 {
                        self.writeDDCBrightnessCoalesced(percent: value, for: displayID)
                    } else {
                        self.holdNativeAtFullUnderBoost(for: displayID)
                    }
                    BrightnessBoostService.shared.syncOverlay(for: display)
                }
            }
        }
    }

    /// See ddcAvailable for what nil/true/false mean.
    func isDDCAvailable(for displayID: CGDirectDisplayID) -> Bool? {
        ddcAvailableLock.withLock { ddcAvailable[displayID] }
    }

    @MainActor
    func brightnessBackend(for display: DisplayInfo) -> CrispControlBrightnessBackend {
        let displayID = display.displayID
        let state = ddcAvailableLock.withLock {
            (hdrDimmedDisplays.contains(displayID), ddcAvailable[displayID])
        }
        return CrispControlModel.brightnessBackend(
            // `builtin` is the route through macOS, shared by Apple externals. The forced-software route folds into
            // hdrSoftwareDimming: no consumer needs the reason.
            isBuiltin: display.hasNativeBrightness,
            hdrSoftwareDimming: state.0 || isSoftwareForced(displayID: displayID),
            ddcAvailable: state.1
        )
    }

    /// Invalidates transport state, keeping saved software settings. Runs for every online external ID on a
    /// topology change, since IDs can swap physical panels.
    @MainActor
    func invalidateDDCTopology(for displayIDs: Set<CGDirectDisplayID>) {
        for displayID in displayIDs {
            animators[displayID]?.cancel()
        }
        ddcPumpLock.withLock {
            for displayID in displayIDs {
                ddcOperationGeneration.invalidate(displayID: displayID)
                pendingDDCTarget.removeValue(forKey: displayID)
                ddcPumpActive.remove(displayID)
                ddcFailStreak.removeValue(forKey: displayID)
                ddcSettleLatch.connected(displayID)
                lastDDCWriteInstant.removeValue(forKey: displayID)
            }
            ddcAvailableLock.withLock {
                for displayID in displayIDs {
                    ddcAvailable.removeValue(forKey: displayID)
                    ddcAnswered.remove(displayID)
                    ddcMaxBrightness.removeValue(forKey: displayID)
                }
            }
        }
    }

    /// Clears all per-display state for a disconnected display.
    /// Call this when a display is removed so stale state cannot pollute a reconnect.
    @MainActor
    func invalidateDDCState(for displayID: CGDirectDisplayID) {
        invalidateDDCTopology(for: [displayID])
        ddcPumpLock.withLock { ddcSettleLatch.removed(displayID) }
        ddcAvailableLock.withLock {
            // Display IDs are reused: HDR routing would stick to whichever display inherits the ID.
            _ = hdrDimmedDisplays.remove(displayID)
            _ = hdrNativeDisplays.remove(displayID)
        }
        // Same ID-reuse hazard: reapplySoftwareBrightnessIfNeeded reads the
        // in-memory factor first.
        animators.removeValue(forKey: displayID)
        softwareBrightnessLock.withLock {
            _ = softwareBrightnessFactors.removeValue(forKey: displayID)
        }
    }

    // MARK: - Internal Display (IODisplayGetFloatParameter)

    private static nonisolated(unsafe) let ioDisplayBrightnessKey = "brightness" as CFString

    /// Non-retained port: the caller does not release.
    private func builtinIOService() -> io_service_t? {
        guard let builtinID = CGHelpers.onlineDisplays().first(where: { CGDisplayIsBuiltin($0) != 0 }) else {
            return nil
        }

        let servicePort = CGDisplayIOServicePort(builtinID)
        if servicePort != MACH_PORT_NULL && servicePort != 0 {
            return servicePort
        }

        return nil
    }

    private func builtinDisplayID() -> CGDirectDisplayID? {
        CGHelpers.onlineDisplays().first { CGDisplayIsBuiltin($0) != 0 }
    }

    private func getInternalBrightness() -> Double? {
        // Primary: DisplayServices (works on Apple Silicon, where IODisplayConnect is gone)
        if let get = displayServicesGetBrightness, let id = builtinDisplayID() {
            var v: Float = 0
            if get(id, &v) == 0 {
                return Double(v) * 100.0
            }
        }

        // Fallback: use CGDisplayIOServicePort to get the specific builtin display service
        if let servicePort = builtinIOService() {
            var value: Float = 0
            if IODisplayGetFloatParameter(
                servicePort, 0, Self.ioDisplayBrightnessKey, &value
            ) == KERN_SUCCESS {
                return Double(value) * 100.0
            }
        }

        // Fallback: iterate IODisplayConnect, excluding known external ports.
        var externalPorts = Set<io_service_t>()
        for id in CGHelpers.onlineDisplays() where CGDisplayIsBuiltin(id) == 0 {
            let port = CGDisplayIOServicePort(id)
            if port != MACH_PORT_NULL && port != 0 {
                externalPorts.insert(port)
            }
        }

        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IODisplayConnect"),
            &iter
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }

        var service = IOIteratorNext(iter)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iter) }
            guard !externalPorts.contains(service) else { continue }
            var value: Float = 0
            if IODisplayGetFloatParameter(
                service, 0, Self.ioDisplayBrightnessKey, &value
            ) == KERN_SUCCESS {
                return Double(value) * 100.0
            }
        }
        return nil
    }

    private func setInternalBrightness(_ value: Float) {
        // Primary: DisplayServices (works on Apple Silicon, where IODisplayConnect is gone)
        if let set = _DSSetBrightness, let id = builtinDisplayID() {
            if set(id, value) == 0 {
                return
            }
        }

        // Fallback: use CGDisplayIOServicePort to target only the builtin display service
        if let servicePort = builtinIOService() {
            if IODisplaySetFloatParameter(
                servicePort, 0, Self.ioDisplayBrightnessKey, value
            ) == KERN_SUCCESS {
                return
            }
        }

        // Fallback: iterate IODisplayConnect, skipping known external ports
        var externalPorts = Set<io_service_t>()
        for id in CGHelpers.onlineDisplays() where CGDisplayIsBuiltin(id) == 0 {
            let port = CGDisplayIOServicePort(id)
            if port != MACH_PORT_NULL && port != 0 {
                externalPorts.insert(port)
            }
        }

        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IODisplayConnect"),
            &iter
        ) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iter) }

        var service = IOIteratorNext(iter)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iter) }
            guard !externalPorts.contains(service) else { continue }
            if IODisplaySetFloatParameter(
                service, 0, Self.ioDisplayBrightnessKey, value
            ) == KERN_SUCCESS {
                return
            }
        }
    }
}

// MARK: - Software Brightness Route

/// The forced software route and its gamma fallback, in an extension for swiftlint's type_body_length.
extension BrightnessService {

    // MARK: - Forced Software Route (user-set, uuid-persisted)

    /// The user's Software choice, or DDC turned off for the display (#346).
    private func isSoftwareForced(displayID: CGDirectDisplayID) -> Bool {
        if DDCService.isOff(displayID) { return true }
        guard let uuid = CGHelpers.uuidString(for: displayID) else { return false }
        return ddcAvailableLock.withLock { forcedSoftwareUUIDs.contains(uuid) }
    }

    /// DDC turned off or on: moves brightness between hardware and software like the Brightness Control row,
    /// unless the user chose Software.
    @MainActor
    func ddcOffChanged(_ off: Bool, for display: DisplayInfo) {
        invalidateDDCTopology(for: [display.displayID])
        let choseSoftware = ddcAvailableLock.withLock { forcedSoftwareUUIDs.contains(display.displayUUID) }
        if choseSoftware {
            display.objectWillChange.send()
            Self.brightnessRouteChanged()
        } else {
            applyRoute(software: off, for: display)
        }
    }

    @MainActor
    func setSoftwareBrightnessForced(_ on: Bool, for display: DisplayInfo) {
        let uuids = ddcAvailableLock.withLock {
            if on {
                forcedSoftwareUUIDs.insert(display.displayUUID)
            } else {
                forcedSoftwareUUIDs.remove(display.displayUUID)
            }
            return forcedSoftwareUUIDs
        }
        UserDefaults.standard.set(Array(uuids), forKey: Self.forcedSoftwareKey)
        Self.log.notice("display \(display.displayID, privacy: .public): software brightness forced \(on ? "on" : "off", privacy: .public)")
        // DDC off keeps the display on software whatever the row says (#346).
        guard !display.ddcOff else { return }
        applyRoute(software: on, for: display)
    }

    @MainActor
    private func applyRoute(software on: Bool, for display: DisplayInfo) {
        // Invalidate any in-flight DDC write so a stale one cannot land after the route flip.
        ddcPumpLock.withLock { _ = ddcOperationGeneration.nextRequest(for: display.displayID) }
        if on {
            // Apply the level through gamma at once, off main (the table write can stall behind a wedged DCP).
            applyLatestSoftwareBrightness(display.brightness, for: display.displayID)
        } else {
            // Hand the level back to hardware: resetting gamma alone would leave the backlight where DDC last set it.
            queue.async { [weak self] in
                guard let self else { return }
                // An identity reset would clobber GammaService's table while it owns the display; reapply restores it.
                if GammaService.shared.hasActiveAdjustment(for: display.displayID) {
                    GammaService.shared.reapply(for: display.displayID)
                } else {
                    self.resetSoftwareBrightness(for: display.displayID)
                }
            }
            writeDDCBrightnessCoalesced(percent: min(display.brightness, 100.0), for: display.displayID)
        }
        // Keep the boost overlay in step with the route change, as setBrightness does.
        BrightnessBoostService.shared.syncOverlay(for: display)
        display.objectWillChange.send()
        Self.brightnessRouteChanged()
    }

    // MARK: - Low brightness dimming (user-set, uuid-persisted)

    /// Below this percent gamma dimming layers on top of the DDC write (docs/brightness-notes.md). 0, so never,
    /// where the user turned that off.
    private func gammaBlendThreshold(for displayID: CGDirectDisplayID) -> Double {
        guard let uuid = CGHelpers.uuidString(for: displayID) else {
            return CombinedBrightnessMath.externalGammaBlendThreshold
        }
        return dimsLowBrightness(uuid: uuid) ? CombinedBrightnessMath.externalGammaBlendThreshold : 0
    }

    func dimsLowBrightness(uuid: String) -> Bool {
        ddcAvailableLock.withLock { !lowDimmingOffUUIDs.contains(uuid) }
    }

    @MainActor
    func setDimsLowBrightness(_ on: Bool, for display: DisplayInfo) {
        let uuids = ddcAvailableLock.withLock {
            if on {
                lowDimmingOffUUIDs.remove(display.displayUUID)
            } else {
                lowDimmingOffUUIDs.insert(display.displayUUID)
            }
            return lowDimmingOffUUIDs
        }
        UserDefaults.standard.set(Array(uuids), forKey: Self.lowDimmingOffKey)
        // Write the level again so the dim comes or goes at once. Above 100 the boost owns the table.
        if display.brightness <= 100 {
            writeDDCBrightnessCoalesced(percent: display.brightness, for: display.displayID)
        }
        display.objectWillChange.send()
        Self.brightnessRouteChanged()
    }

    // MARK: - Brightness Control row

    /// Posted on main when HDR, a fallback or a first good write changes what the Brightness Control row shows.
    static let routeChanged = Notification.Name("crisp.brightnessRouteChanged")

    private static func brightnessRouteChanged() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: routeChanged, object: nil) }
    }

    @MainActor
    func brightnessControlRow(for display: DisplayInfo) -> BrightnessControlRoute.Row {
        let id = display.displayID
        // Intel has no channel cache, so there the row comes with the first good write.
        #if arch(arm64)
        let hasChannel = DDCService.shared.hasKnownChannel(for: id)
        #else
        let hasChannel = false
        #endif
        return ddcAvailableLock.withLock {
            BrightnessControlRoute.row(
                choseSoftware: forcedSoftwareUUIDs.contains(display.displayUUID),
                ddcOff: display.ddcOff,
                hdr: hdrDimmedDisplays.contains(id),
                ddcAvailable: ddcAvailable[id],
                ddcReachable: hasChannel || ddcAnswered.contains(id),
                ddcAnswered: ddcAnswered.contains(id) || ddcAnsweredUUIDs.contains(display.displayUUID)
            )
        }
    }

    /// Hardware also clears a fallback latch, so the next write tries the monitor again. After a latch one more
    /// failure latches it back (the monitor already failed three), so the panel's line returns at once.
    @MainActor
    func setBrightnessControl(_ route: BrightnessControlRoute, for display: DisplayInfo) {
        if route == .hardware {
            let id = display.displayID
            DDCService.shared.clearDeafWrites(for: id)
            InputSwitchService.shared.invalidate(for: id)
            let latched = ddcAvailableLock.withLock { () -> Bool in
                guard ddcAvailable[id] == false else { return false }
                ddcAvailable.removeValue(forKey: id)
                return true
            }
            ddcPumpLock.withLock { ddcFailStreak[id] = latched ? 2 : 0 }
        }
        setSoftwareBrightnessForced(route == .software, for: display)
    }

    // MARK: - Software Brightness (Gamma Table Fallback)

    /// Brightness via the gamma table when DDC is unavailable: a linear ramp from 0 to `factor` (5% floor),
    /// past 1.0 above 100% for the boost region (docs/brightness-notes.md). Delegates to GammaService when it
    /// has an active adjustment, so the two do not overwrite each other's table.
    func setSoftwareBrightness(_ brightness: Double, for displayID: CGDirectDisplayID) {
        let factor = max(0.05, brightness / 100.0)
        softwareBrightnessLock.withLock { softwareBrightnessFactors[displayID] = factor }
        saveSoftwareBrightness(factor: factor, for: displayID)

        if GammaService.shared.hasActiveAdjustment(for: displayID) {
            GammaService.shared.reapply(for: displayID)
            return
        }

        let floatFactor = Float(factor)
        let tableSize: UInt32 = 256
        var red   = [CGGammaValue](repeating: 0, count: Int(tableSize))
        var green = [CGGammaValue](repeating: 0, count: Int(tableSize))
        var blue  = [CGGammaValue](repeating: 0, count: Int(tableSize))

        for i in 0..<Int(tableSize) {
            let v = CGGammaValue(Float(i) / Float(tableSize - 1) * floatFactor)
            red[i]   = v
            green[i] = v
            blue[i]  = v
        }

        _ = CGSetDisplayTransferByTable(displayID, tableSize, &red, &green, &blue)
    }

    /// BrightnessBoostService drives the transfer table above 1.0 through here, on the same serial queue as
    /// the dim path: one writer, one table.
    func setBoostFactor(_ factor: Double, for displayID: CGDirectDisplayID) {
        // On the macOS-brightness route (#380) the table is the boost's alone: written past the request
        // token, so it neither becomes a macOS brightness write nor cancels one.
        guard ddcAvailableLock.withLock({ hdrNativeDisplays.contains(displayID) }) else {
            applyLatestSoftwareBrightness(factor * 100.0, for: displayID)
            return
        }
        queue.async { [weak self] in self?.setSoftwareBrightness(factor * 100.0, for: displayID) }
    }

    /// Above 100 on the macOS-brightness route the boost table sits on macOS's own brightness: hold that at full.
    private func holdNativeAtFullUnderBoost(for displayID: CGDirectDisplayID) {
        guard ddcAvailableLock.withLock({ hdrNativeDisplays.contains(displayID) }) else { return }
        applyLatestSoftwareBrightness(100, for: displayID)
    }

    /// Puts a software dim back after macOS reset the table (a profile change, an HDR switch). Dim only: a
    /// boost table is BrightnessBoostService's to restore. On the queue, so the table keeps one writer.
    func reapplySoftwareDim(for displayID: CGDirectDisplayID) {
        queue.async { [weak self] in
            guard let self, let factor = self.currentSoftwareBrightness(for: displayID), factor < 1.0 else { return }
            self.setSoftwareBrightness(factor * 100.0, for: displayID)
        }
    }

    func resetSoftwareBrightness(for displayID: CGDirectDisplayID) {
        let size = 256
        let values = (0..<size).map { CGGammaValue($0) / CGGammaValue(size - 1) }
        var red = values
        var green = values
        var blue = values
        CGSetDisplayTransferByTable(displayID, UInt32(size), &red, &green, &blue)
    }
}

// MARK: - Recovery after a wake or connection

extension BrightnessService {
    @MainActor
    func noteWake(for displayIDs: [CGDirectDisplayID]) {
        ddcPumpLock.withLock { displayIDs.forEach { ddcSettleLatch.woke($0) } }
    }

    /// Re-applies software brightness after wake or hot-plug; no-op without a saved factor < 1.0, or when the
    /// display is confirmed on DDC above the blend region, where a dim left from a fallback would stack on it.
    @MainActor
    func reapplySoftwareBrightnessIfNeeded(for display: DisplayInfo) {
        // Skip Apple externals (#169): a saved gamma dim from an old fallback would stack on the real backlight.
        guard !display.hasNativeBrightness else { return }
        let displayID = display.displayID
        let inMemory = softwareBrightnessLock.withLock { softwareBrightnessFactors[displayID] }
        let factor = inMemory ?? loadSoftwareBrightness(for: displayID)
        guard let f = factor, f < 1.0 else { return }
        let onDDC = ddcAvailableLock.withLock {
            ddcAvailable[displayID] == true && !hdrDimmedDisplays.contains(displayID)
        } && !isSoftwareForced(displayID: displayID)
        guard !onDDC || display.brightness < gammaBlendThreshold(for: displayID) else { return }
        if inMemory == nil {
            softwareBrightnessLock.withLock { softwareBrightnessFactors[displayID] = f }
        }
        setSoftwareBrightness(f * 100.0, for: displayID)
    }

    /// One more DDC write from the wake and connect passes, when BrightnessControlRoute.shouldRetryDDC says
    /// so. No preview: the software dimming stays until the monitor takes the write.
    @MainActor
    func retryDDCBrightnessIfNeeded(for display: DisplayInfo) {
        let id = display.displayID
        guard !display.hasNativeBrightness,
              !VirtualDisplayService.shared.isVirtualDisplay(id),
              DisplayManagerAccessor.shared.displays.contains(where: { $0 === display }) else { return }
        let state = ddcAvailableLock.withLock { (hdr: hdrDimmedDisplays.contains(id), available: ddcAvailable[id]) }
        guard BrightnessControlRoute.shouldRetryDDC(
            brightness: display.brightness,
            gammaBlendThreshold: gammaBlendThreshold(for: id),
            forcedSoftware: isSoftwareForced(displayID: id),
            hdr: state.hdr,
            ddcAvailable: state.available,
            latchedWhileSettling: ddcPumpLock.withLock { ddcSettleLatch.mayRetry(id) },
            softwareFactor: currentSoftwareBrightness(for: id) ?? loadSoftwareBrightness(for: id)
        ) else { return }
        Self.log.notice("display \(id, privacy: .public): retrying DDC brightness after wake or connection")
        writeDDCBrightnessCoalesced(percent: display.brightness, for: id, preview: false)
    }
}

// MARK: - Apple displays (#169)

extension BrightnessService {
    /// Apple's EDID vendor ID ("APP"), which the built-in panel reports too.
    private static let appleVendorID: UInt32 = 0x0610

    /// Whether macOS sets the backlight itself: the built-in and Apple externals (Studio Display, Pro Display
    /// XDR), whose brightness Crisp's DDC route did not change (#169). The vendor check keeps other monitors on DDC.
    static func hasNativeBrightness(_ displayID: CGDirectDisplayID) -> Bool {
        if CGDisplayIsBuiltin(displayID) != 0 { return true }
        guard CGDisplayVendorNumber(displayID) == appleVendorID,
              _DSCanChangeBrightness?(displayID) == true else { return false }
        log.notice("display \(displayID, privacy: .public): Apple display, brightness over DisplayServices")
        return true
    }

    func setHDRSoftwareDimming(_ on: Bool, for displayID: CGDirectDisplayID) {
        // Asked at each reconfiguration: macOS may accept the call only once the HDR mode landed.
        let native = on && _DSCanChangeBrightness?(displayID) == true
        let (changed, nativeChanged) = ddcAvailableLock.withLock {
            (on ? hdrDimmedDisplays.insert(displayID).inserted : hdrDimmedDisplays.remove(displayID) != nil,
             native ? hdrNativeDisplays.insert(displayID).inserted : hdrNativeDisplays.remove(displayID) != nil)
        }
        if changed || nativeChanged {
            Self.brightnessRouteChanged()
            let route = native ? "macOS brightness" : on ? "software gamma" : "DDC"
            Self.log.notice("display \(displayID, privacy: .public): HDR mode \(on ? "on" : "off", privacy: .public), brightness on \(route, privacy: .public)")
        }
        guard nativeChanged else { return }
        // Drop Crisp's own gamma dim so the screen is not dimmed twice, then follow macOS's slider.
        if native { queue.async { self.setSoftwareBrightness(100, for: displayID) } }
        Task { @MainActor in
            let displays = DisplayManagerAccessor.shared.displays
            self.startObservingNativeBrightness(for: displays)
            if native, let display = displays.first(where: { $0.displayID == displayID }) {
                await self.refreshBrightness(for: display)
            }
        }
    }

    /// Built-in: DisplayServices, then the IOKit fallbacks. An Apple external: DisplayServices only.
    fileprivate func nativeBrightness(for displayID: CGDirectDisplayID) -> Double? {
        if CGDisplayIsBuiltin(displayID) != 0 { return getInternalBrightness() }
        var value: Float = 0
        guard displayServicesGetBrightness?(displayID, &value) == 0 else { return nil }
        return Double(value) * 100.0
    }

    // ponytail: one DisplayServices write per call, as the built-in always had; if a
    // Studio Display lags behind a slider drag, coalesce like the DDC pump does.
    fileprivate func setNativeBrightness(_ value: Float, for displayID: CGDirectDisplayID) {
        if CGDisplayIsBuiltin(displayID) != 0 {
            setInternalBrightness(value)
        } else {
            _ = _DSSetBrightness?(displayID, value)
        }
    }
}
