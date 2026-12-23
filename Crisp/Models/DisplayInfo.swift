import Foundation
import CoreGraphics
import IOKit
import AppKit

@MainActor
class DisplayInfo: ObservableObject, Identifiable {
    nonisolated var id: CGDirectDisplayID { displayID }
    let displayID: CGDirectDisplayID
    @Published var name: String
    @Published var isBuiltin: Bool
    @Published var isMain: Bool
    @Published var isOnline: Bool
    @Published var isEnabled: Bool
    @Published var bounds: CGRect
    @Published var pixelWidth: Int
    @Published var pixelHeight: Int
    @Published var brightness: Double {
        didSet { persistBrightnessIfNeeded() }
    }
    private var persistedBrightness: Double?
    /// 100 normally; above 100 while Extra Brightness is on, where 100...maxBrightness maps to the EDR
    /// overlay boost.
    @Published var maxBrightness: Double = 100.0
    /// Only DDC has a numeric control. CEC is a pair of remote keys.
    enum VolumeBackend { case ddc, cec }
    @Published var volumeBackend: VolumeBackend? {
        didSet { if volumeBackend != .cec { tvMuted = nil } }
    }
    /// What a CEC TV last said about mute; nil when it has not said, and the Mute button then shows no state.
    @Published var tvMuted: Bool?
    var volumeSupported: Bool { volumeBackend != nil }
    var hasVolumeSlider: Bool { volumeBackend == .ddc }
    @Published var volume: Double = 0 {
        didSet { persistVolumeIfNeeded() }
    }
    private var persistedVolume: Double?
    /// Hardware Control switch off: Crisp sends this display no DDC (#346).
    @Published var ddcOff: Bool = false
    @Published var availableModes: [DisplayMode]
    @Published var currentDisplayMode: DisplayMode?
    let vendorNumber: UInt32
    let modelNumber: UInt32
    let serialNumber: UInt32
    /// The UUID macOS gave this ID when the entry was made: with the numbers above, what tells a swapped ID.
    let uuidAtInit: String?
    /// macOS drives this backlight itself (built-in, Studio Display): Crisp follows via
    /// DisplayServices, not DDC.
    let hasNativeBrightness: Bool
    /// Nominal SDR ceiling in nits, only to scale combined brightness across panels. Filled by loadDetails.
    @Published var nominalMaxNits: Double?

    var displayUUID: String {
        CGHelpers.uuidString(for: displayID) ?? "v\(vendorNumber)-m\(modelNumber)-s\(serialNumber)"
    }

    /// The highest non-HiDPI resolution, in CG's rotated space (portrait on a 90/270 display, like
    /// availableModes).
    var nativeResolution: (width: Int, height: Int) {
        let nativeMode = availableModes
            .filter { !$0.isHiDPI }
            .max(by: { ($0.width * $0.height) < ($1.width * $1.height) })
        return (nativeMode?.width ?? pixelWidth, nativeMode?.height ?? pixelHeight)
    }

    /// nativeResolution's width over height; 0 when unknown.
    var nativeAspect: Double {
        let (w, h) = nativeResolution
        return h > 0 ? Double(w) / Double(h) : 0
    }

    var isRotated: Bool {
        Int(CGDisplayRotation(displayID).rounded()) % 180 != 0
    }

    /// nativeResolution in the panel's unrotated scanout space: the scale-resolutions override plist
    /// describes the hardware, so plist writes use these dims; mode-list comparisons stay rotated.
    var panelNativeResolution: (width: Int, height: Int) {
        let (w, h) = nativeResolution
        return isRotated ? (h, w) : (w, h)
    }

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
        let builtin = CGDisplayIsBuiltin(displayID) != 0
        self.isBuiltin = builtin
        self.isMain = CGDisplayIsMain(displayID) != 0
        self.isOnline = CGDisplayIsOnline(displayID) != 0
        self.isEnabled = CGDisplayIsActive(displayID) != 0
        self.ddcOff = DDCService.isOff(displayID)
        self.bounds = CGDisplayBounds(displayID)
        self.pixelWidth = CGDisplayPixelsWide(displayID)
        self.pixelHeight = CGDisplayPixelsHigh(displayID)
        // Seed from the last brightness seen: a reconnect or displayID reshuffle must not park the
        // slider on a fictional 50 that the next click would write; BrightnessService corrects it once
        // DDC lands.
        let uuid = CGHelpers.uuidString(for: displayID)
        self.uuidAtInit = uuid
        let seed = uuid.flatMap { SettingsService.shared.brightness(forDisplayUUID: $0) }
        self.brightness = seed ?? 50.0
        self.persistedBrightness = seed
        // Same for volume: a monitor whose first reads fail must not sit at 0, where Volume Up would write 6.
        let volumeSeed = builtin ? nil : uuid.flatMap { SettingsService.shared.volume(forDisplayUUID: $0) }
        self.volume = volumeSeed ?? 0
        self.persistedVolume = volumeSeed
        self.availableModes = []
        self.currentDisplayMode = DisplayMode.currentMode(for: displayID)
        let vendor = CGDisplayVendorNumber(displayID)
        let model = CGDisplayModelNumber(displayID)
        self.vendorNumber = vendor
        self.modelNumber = model
        self.serialNumber = CGDisplaySerialNumber(displayID)
        self.hasNativeBrightness = BrightnessService.hasNativeBrightness(displayID)

        if builtin {
            self.name = String(localized: "Built-in Display")
        } else {
            // String(displayID), not the raw UInt32: numeric interpolation makes a key that never
            // matches the catalog's "Display %@" entry.
            self.name = NSScreen.screen(for: displayID)?.localizedName ?? String(localized: "Display \(String(displayID))")
        }

    }

    /// Records this display's brightness for next time. Externals only: the built-in reports its
    /// real level at once and its auto-adjust would write every step. Boost values (>100) are skipped.
    private func persistBrightnessIfNeeded() {
        guard !isBuiltin, brightness <= 100.0 else { return }
        guard abs(brightness - (persistedBrightness ?? -1)) >= 1.0 else { return }
        persistedBrightness = brightness
        SettingsService.shared.setBrightness(brightness, forDisplayUUID: displayUUID)
    }

    private func persistVolumeIfNeeded() {
        guard !isBuiltin else { return }
        guard abs(volume - (persistedVolume ?? -1)) >= 1.0 else { return }
        persistedVolume = volume
        SettingsService.shared.setVolume(volume, forDisplayUUID: displayUUID)
    }

    func loadDetails() async {
        let displayID = self.displayID

        let modes = await Task.detached(priority: .userInitiated) {
            DisplayMode.availableModes(for: displayID)
        }.value

        self.availableModes = modes

        let builtin = self.isBuiltin
        self.nominalMaxNits = await Task.detached(priority: .userInitiated) {
            DisplayLuminanceService.maximumSDRNits(displayID: displayID, isBuiltin: builtin)
        }.value
    }
}
