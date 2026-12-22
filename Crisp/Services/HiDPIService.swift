import Foundation
import CoreGraphics
import IOKit

/// HiDPI override plist management. See docs/display-notes.md (HiDPIService).
@MainActor
final class HiDPIService: @unchecked Sendable {
    static let shared = HiDPIService()
    private init() {}

    private var refreshTasks: [CGDirectDisplayID: Task<Void, Never>] = [:]

    private let overridesBase = URL(fileURLWithPath: "/Library/Displays/Contents/Resources/Overrides")

    // MARK: - Public API

    /// The override file has Crisp's key. The file alone is no sign: another tool's keys can be in it.
    func isHiDPIEnabled(vendor: UInt32, product: UInt32) -> Bool {
        guard let data = try? Data(contentsOf: overridePlistURL(vendor: vendor, product: product)),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        return dict["scale-resolutions"] != nil
    }

    func disableHiDPI(vendor: UInt32, product: UInt32) async -> String? {
        await disableHiDPIPlist(vendor: vendor, product: product)
    }

    func refreshModes(for display: DisplayInfo) {
        let physicalID = display.displayID
        refreshTasks[physicalID]?.cancel()

        refreshTasks[physicalID] = Task {
            // A newer call for this display takes over; `try?` alone would run this one early.
            guard (try? await Task.sleep(nanoseconds: 500_000_000)) != nil else { return }
            async let modes = Task.detached(priority: .userInitiated) {
                DisplayMode.availableModes(for: physicalID)
            }.value
            async let current = Task.detached(priority: .userInitiated) {
                DisplayMode.currentMode(for: physicalID)
            }.value
            display.availableModes = await modes
            display.currentDisplayMode = await current
        }
    }

    // MARK: - Smooth Scaling

    /// False on chips that never render a HiDPI backing larger than the panel (#174); see
    /// docs/display-notes.md (HiDPIService).
    static let smoothScalingSupported: Bool = {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return true }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0) == 0 else { return true }
        return !(String(bytes: buf.prefix { $0 != 0 }, encoding: .utf8)?.hasPrefix("Apple A") ?? false)
    }()

    /// Injects the dense HiDPI ladder into the override plist and re-probes; skips the privileged write
    /// when the plist already matches. See docs/display-notes.md (HiDPIService).
    func enableSmoothScaling(vendor: UInt32, product: UInt32,
                             nativeWidth: Int, nativeHeight: Int) async -> String? {
        let target = generateSmoothScaledModes(nativeWidth: nativeWidth, nativeHeight: nativeHeight)
        if overridePlistMatches(vendor: vendor, product: product, scaledModes: target) {
            // Already installed; re-probe (no admin) in case the modes need re-enumerating.
            triggerDisplayReenumeration(vendor: vendor, product: product)
            return nil
        }
        return await writeScaledModesPlist(vendor: vendor, product: product, scaledModes: target)
    }

    /// True when enabling would need a privileged write (the plist lacks the dense modes), so the UI shows
    /// the admin password hint only when it is true.
    func smoothScalingWouldPrompt(vendor: UInt32, product: UInt32,
                                  nativeWidth: Int, nativeHeight: Int) -> Bool {
        !overridePlistMatches(vendor: vendor, product: product,
                              scaledModes: generateSmoothScaledModes(nativeWidth: nativeWidth,
                                                                     nativeHeight: nativeHeight))
    }

    // MARK: - Plist Override

    /// Writes the override plist via admin auth, then re-probes so macOS re-enumerates modes; shared by
    /// HiDPI and smooth scaling.
    private func writeScaledModesPlist(vendor: UInt32, product: UInt32, scaledModes: [Data]) async -> String? {
        let command: String
        do {
            command = try HiDPIOverrideCommand.install(vendor: vendor, product: product, scaledModes: scaledModes)
        } catch {
            return "Failed to generate override: \(error.localizedDescription)"
        }
        if let err = await executePrivilegedCommand(HiDPIOverrideCommand.appleScriptLiteral(command)) {
            return err
        }

        triggerDisplayReenumeration(vendor: vendor, product: product)

        return nil
    }

    private func disableHiDPIPlist(vendor: UInt32, product: UInt32) async -> String? {
        guard isHiDPIEnabled(vendor: vendor, product: product) else { return nil }
        let command = HiDPIOverrideCommand.remove(vendor: vendor, product: product)
        return await executePrivilegedCommand(HiDPIOverrideCommand.appleScriptLiteral(command))
    }

    // MARK: - Helpers

    /// Runs every privileged script, one at a time. See docs/best-practice/privileged-commands.md.
    private static let scriptQueue = DispatchQueue(label: "com.crisp.app.privileged-command")

    /// Runs a shell command with administrator privileges via AppleScript; nil on success, else the error.
    /// It runs on scriptQueue: it waits for the password dialog (minutes), and the key tap and wake chain
    /// run on main.
    func executePrivilegedCommand(_ command: String) async -> String? {
        // The auth dialog steals key focus and would trip the panel's auto-dismiss; suppress it, and keep
        // suppressing briefly after it closes.
        PanelOpenGuard.suppressAutoDismiss = true
        let generation = PanelOpenGuard.suppressGeneration
        defer {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                // Skip if a newer suppression window opened since (caller wraps a whole
                // soft-reconnect in one); resetting here would clear it mid-reconnect.
                if PanelOpenGuard.suppressGeneration == generation {
                    PanelOpenGuard.suppressAutoDismiss = false
                }
            }
        }
        return await withCheckedContinuation { continuation in
            Self.scriptQueue.async {
                let script = """
                    do shell script "\(command)" with administrator privileges
                    """
                guard let appleScript = NSAppleScript(source: script) else {
                    continuation.resume(returning: "Failed to create AppleScript")
                    return
                }
                var error: NSDictionary?
                appleScript.executeAndReturnError(&error)
                guard let error else {
                    continuation.resume(returning: nil)
                    return
                }
                let msg = error[NSAppleScript.errorMessage] as? String ?? "Unknown error"
                if msg.contains("canceled") || msg.contains("Cancel") {
                    continuation.resume(returning: "User canceled authorization")
                } else {
                    continuation.resume(returning: "Administrator authorization failed: \(msg)")
                }
            }
        }
    }

    private func triggerDisplayReenumeration(vendor: UInt32, product: UInt32) {
        var iterator: io_iterator_t = 0
        let matching = IOServiceMatching("IODisplayConnect")
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }

        // Next in the loop head, not in a defer: a defer also runs on the break below and fetched one more
        // service that nothing released.
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }

            guard let cfDict = IODisplayCreateInfoDictionary(service, IOOptionBits(kIODisplayOnlyPreferredName))?.takeRetainedValue() else {
                continue
            }
            let dict = cfDict as NSDictionary

            let serviceVendor: UInt32
            let serviceProduct: UInt32

            if let v = dict["DisplayVendorID"] as? UInt32 {
                serviceVendor = v
            } else if let v = dict["DisplayVendorID"] as? Int {
                serviceVendor = UInt32(bitPattern: Int32(truncatingIfNeeded: v))
            } else { continue }

            if let p = dict["DisplayProductID"] as? UInt32 {
                serviceProduct = p
            } else if let p = dict["DisplayProductID"] as? Int {
                serviceProduct = UInt32(bitPattern: Int32(truncatingIfNeeded: p))
            } else { continue }

            guard serviceVendor == vendor && serviceProduct == product else { continue }

            IOServiceRequestProbe(service, 0)
            break
        }
    }

    private func overrideDir(vendor: UInt32) -> URL {
        overridesBase
            .appendingPathComponent(String(format: "DisplayVendorID-%x", vendor))
    }

    private func overridePlistURL(vendor: UInt32, product: UInt32) -> URL {
        overrideDir(vendor: vendor)
            .appendingPathComponent(String(format: "DisplayProductID-%x", product))
    }

    /// True when the on-disk override plist's scale-resolutions equals `scaledModes` (order-independent),
    /// so callers can skip the privileged rewrite. Reading /Library/Displays needs no privileges.
    private func overridePlistMatches(vendor: UInt32, product: UInt32, scaledModes: [Data]) -> Bool {
        let url = overridePlistURL(vendor: vendor, product: product)
        guard let data = try? Data(contentsOf: url),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any],
              let existing = dict["scale-resolutions"] as? [Data]
        else { return false }
        return Set(existing) == Set(scaledModes)
    }

    /// Dense HiDPI ladder for smooth scaling, opt-in per display since it floods System Settings'
    /// resolution list. See docs/display-notes.md (HiDPIService).
    func generateSmoothScaledModes(nativeWidth: Int, nativeHeight: Int,
                                   minScale: Double = 0.5) -> [Data] {
        smoothScaledLogicalSizes(nativeWidth: nativeWidth, nativeHeight: nativeHeight, minScale: minScale)
            .map { encodeScaledMode(backingW: $0.width * 2, backingH: $0.height * 2) }
    }

    /// Logical sizes smooth scaling injects: native width stepped down by 16 points (BetterDisplay's grid),
    /// height held to the panel's aspect, down to `minScale`×native. Exposed so the UI can tell whether
    /// they enumerated yet (only after a reconnect).
    func smoothScaledLogicalSizes(nativeWidth: Int, nativeHeight: Int,
                                  minScale: Double = 0.5) -> [(width: Int, height: Int)] {
        // A display that reports no size yet: 0 / 0 below is NaN, and Int(NaN) traps.
        guard nativeWidth > 0, nativeHeight > 0 else { return [] }
        let minW = Int((Double(nativeWidth) * minScale).rounded())
        var stops: [(width: Int, height: Int)] = []
        var w = nativeWidth
        while w >= minW {
            let h = Int((Double(w) * Double(nativeHeight) / Double(nativeWidth)).rounded())
            if w >= 800, h >= 600 { stops.append((width: w, height: h)) }
            w -= 16  // BetterDisplay's step; 16px stays even, so backing (×2) stays integer
        }
        return stops  // native first, then descending: distinct widths, no dedup needed
    }

    /// Backing resolution as the 8-byte big-endian pair `scale-resolutions` expects.
    private func encodeScaledMode(backingW: Int, backingH: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: 8)
        bytes[0] = UInt8((backingW >> 24) & 0xFF)
        bytes[1] = UInt8((backingW >> 16) & 0xFF)
        bytes[2] = UInt8((backingW >> 8) & 0xFF)
        bytes[3] = UInt8(backingW & 0xFF)
        bytes[4] = UInt8((backingH >> 24) & 0xFF)
        bytes[5] = UInt8((backingH >> 16) & 0xFF)
        bytes[6] = UInt8((backingH >> 8) & 0xFF)
        bytes[7] = UInt8(backingH & 0xFF)
        return Data(bytes)
    }
}
