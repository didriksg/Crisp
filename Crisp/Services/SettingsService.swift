import Foundation
import CoreGraphics
import Combine

/// Which displays the hardware brightness keys act on.
/// Persisted (raw value) via `SettingsService.brightnessKeyTarget`.
enum BrightnessKeyTarget: String, CaseIterable, Codable {
    case underCursor   // only the display under the pointer (current behaviour)
    case allDisplays   // every connected display
    case selected      // only a user-chosen subset (see brightnessKeySelectedDisplays)
}

/// Centralized settings persistence service.
/// Simple settings use UserDefaults via @AppStorage-compatible keys.
/// Complex configurations are stored as JSON in ~/Library/Application Support/Crisp/.
@MainActor
final class SettingsService: ObservableObject, @unchecked Sendable {
    static let shared = SettingsService()

    private let defaults = UserDefaults.standard
    private let supportDir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("Crisp", isDirectory: true)
        // One-time migration from the pre-rename storage folder.
        let legacy = base.appendingPathComponent("FreeDisplay", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path),
           FileManager.default.fileExists(atPath: legacy.path) {
            try? FileManager.default.moveItem(at: legacy, to: dir)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private init() {
        // loadAll() stores the login state on every launch, so a missing key means a new
        // install: Launch at Login starts on there (macOS then shows its "login item
        // added" notice). An existing user's choice is never changed.
        let isNewInstall = defaults.object(forKey: Keys.launchAtLogin) == nil
        loadAll()
        if isNewInstall && !launchAtLogin {
            LaunchService.shared.enable()
            launchAtLogin = LaunchService.shared.isEnabled
        }
        // Re-sync launch-at-login from SMAppService on every panel open (no OS notification
        // exists for login-item changes), so an external toggle reflects without a relaunch.
        NotificationCenter.default.addObserver(
            forName: .crispPanelDidOpen, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let actual = LaunchService.shared.isEnabled
                if self.launchAtLogin != actual { self.launchAtLogin = actual }
            }
        }
    }

    // MARK: - Keys

    private enum Keys {
        static let launchAtLogin          = "crisp.launchAtLogin"
        static let launchAtLoginPrompted  = "crisp.launchAtLogin.prompted"
        static let menuWidth              = "crisp.menuWidth"
        static let showCombinedBrightness = "crisp.showCombinedBrightness"
        static let combinedBuiltinFactor  = "crisp.combinedBuiltinBrightnessAdjustment"
        static let matchByLuminance       = "crisp.combinedMatchByLuminance"
        static let smoothBrightness       = "crisp.smoothBrightnessChanges"
        static let showVolumeSliders      = "crisp.showVolumeSliders"
        static let showCombinedVolume     = "crisp.showCombinedVolume"
        static let showConnectionSwitches = "crisp.showConnectionSwitches"
        static let showKeepAwakeInMenuBar = "crisp.showKeepAwakeInMenuBar"
        static let keepAwakeDisplaysOn    = "crisp.keepAwakeDisplaysOn"
        static let crossDisplayGaps       = "crisp.crossDisplayGaps"
        static let disconnectBuiltinWhenDocked = "crisp.disconnectBuiltinWhenDocked"
        static let ddcCacheTTL            = "crisp.ddcCacheTTL"
        static let colorPickerHistory     = "crisp.colorPickerHistory"
        static let brightnessKeyTarget    = "crisp.brightnessKeyTarget"
        static let brightnessKeySelected  = "crisp.brightnessKeySelectedDisplays"
        static let volumeKeyTarget        = "crisp.volumeKeyTarget"
        static let volumeKeySelected      = "crisp.volumeKeySelectedDisplays"
        // Per-display: prefix + display UUID, since displayIDs are reused
        // across reconnects (same reason as crisp.softBrightness.uuid.*).
        static let brightnessPrefix       = "crisp.brightness.uuid."
    }

    // MARK: - Published Settings

    @Published var launchAtLogin: Bool = false {
        didSet { defaults.set(launchAtLogin, forKey: Keys.launchAtLogin) }
    }

    /// Whether the first-launch "enable Launch at Login?" prompt has been shown.
    @Published var launchAtLoginPrompted: Bool = false {
        didSet { defaults.set(launchAtLoginPrompted, forKey: Keys.launchAtLoginPrompted) }
    }

    @Published var menuWidth: Double = 320 {
        didSet { defaults.set(menuWidth, forKey: Keys.menuWidth) }
    }

    @Published var showCombinedBrightness: Bool = true {
        didSet { defaults.set(showCombinedBrightness, forKey: Keys.showCombinedBrightness) }
    }

    /// Combined brightness and absolute Auto Brightness match displays by rated nits; off,
    /// every display gets the same percentage.
    @Published var matchBrightnessByLuminance: Bool = true {
        didSet { defaults.set(matchBrightnessByLuminance, forKey: Keys.matchByLuminance) }
    }

    /// External displays fade to a new brightness; off, a change lands in one write
    /// (#272). Auto Brightness keeps its fade either way.
    @Published var smoothBrightnessChanges: Bool = true {
        didSet { defaults.set(smoothBrightnessChanges, forKey: Keys.smoothBrightness) }
    }

    /// Fine tuning on top of the absolute-luminance match. 1.0 means equal
    /// estimated nits; lower values dim the built-in relative to externals.
    @Published var combinedBuiltinBrightnessFactor: Double = CombinedBrightnessMath.defaultBuiltinAdjustment {
        didSet { defaults.set(combinedBuiltinBrightnessFactor, forKey: Keys.combinedBuiltinFactor) }
    }

    /// Volume sliders for DDC-volume monitors. Hiding them only affects the
    /// panel; the volume keys keep routing to the monitor.
    @Published var showVolumeSliders: Bool = true {
        didSet { defaults.set(showVolumeSliders, forKey: Keys.showVolumeSliders) }
    }

    /// One speaker volume slider for every DDC-volume external, in the Combined block. Off by default.
    @Published var showCombinedVolume: Bool = false {
        didSet { defaults.set(showCombinedVolume, forKey: Keys.showCombinedVolume) }
    }

    /// A switch on each display row that disconnects and reconnects it (#103). Off by
    /// default: a control that blanks a screen does not belong under a stray click.
    @Published var showConnectionSwitches: Bool = false {
        didSet { defaults.set(showConnectionSwitches, forKey: Keys.showConnectionSwitches) }
    }

    /// A cup in the menu bar that turns Keep Awake on and off (#266). Off by default.
    @Published var showKeepAwakeInMenuBar: Bool = false {
        didSet { defaults.set(showKeepAwakeInMenuBar, forKey: Keys.showKeepAwakeInMenuBar) }
    }

    /// On by default: Keep Awake keeps the displays on too. Off, only the Mac stays awake
    /// and the displays sleep on their timer (#344, `caffeinate -i` against `-d`).
    @Published var keepAwakeDisplaysOn: Bool = true {
        didSet {
            defaults.set(keepAwakeDisplaysOn, forKey: Keys.keepAwakeDisplaysOn)
            KeepAwakeService.shared.displaysOnChanged()
        }
    }

    /// Pointer moves past display edges with no display behind them. Also starts and stops
    /// EdgeCrossingService, at launch through loadAll.
    @Published var crossDisplayGaps: Bool = false {
        didSet {
            defaults.set(crossDisplayGaps, forKey: Keys.crossDisplayGaps)
            EdgeCrossingService.shared.setEnabled(crossDisplayGaps)
        }
    }

    /// Off by default: the built-in goes off while an external is lit. The row starts and
    /// ends it (PhysicalDisplayToggleService), not this didSet, which also runs in loadAll.
    @Published var disconnectBuiltinWhenDocked: Bool = false {
        didSet { defaults.set(disconnectBuiltinWhenDocked, forKey: Keys.disconnectBuiltinWhenDocked) }
    }

    @Published var ddcCacheTTL: Double = 5.0 {
        didSet { defaults.set(ddcCacheTTL, forKey: Keys.ddcCacheTTL) }
    }

    /// Recently sampled colors (hex strings, newest first, max 20).
    @Published var colorPickerHistory: [String] = [] {
        didSet {
            defaults.set(colorPickerHistory, forKey: Keys.colorPickerHistory)
        }
    }

    /// Which displays the brightness keys act on. Default: the display under the cursor.
    @Published var brightnessKeyTarget: BrightnessKeyTarget = .underCursor {
        didSet { defaults.set(brightnessKeyTarget.rawValue, forKey: Keys.brightnessKeyTarget) }
    }

    /// Displays chosen for the `.selected` brightness-key mode, stored by stable
    /// DisplayInfo.displayUUID (not the volatile CGDirectDisplayID, which macOS can
    /// reassign across reconnects). Ignored unless brightnessKeyTarget == .selected.
    @Published var brightnessKeySelectedDisplayUUIDs: Set<String> = [] {
        didSet {
            defaults.set(Array(brightnessKeySelectedDisplayUUIDs), forKey: Keys.brightnessKeySelected)
        }
    }

    /// Which displays the volume and mute keys drive (#276).
    @Published var volumeKeyTarget: VolumeKeyTarget = .audioOutput {
        didSet { defaults.set(volumeKeyTarget.rawValue, forKey: Keys.volumeKeyTarget) }
    }

    /// Displays for the `.selected` volume-key target, by DisplayInfo.displayUUID.
    @Published var volumeKeySelectedDisplayUUIDs: Set<String> = [] {
        didSet { defaults.set(Array(volumeKeySelectedDisplayUUIDs), forKey: Keys.volumeKeySelected) }
    }

    // MARK: - Keyboard Shortcuts

    @Published private var shortcutSettings = ShortcutSettings(defaults: .standard)

    func shortcut(for action: ShortcutSettings.Action) -> KeyboardShortcut? {
        shortcutSettings[action]
    }

    /// Persist a recorder assignment, then rebuild Carbon registrations. The model handles
    /// conflicts before either service saves or registers the new combination.
    func assignStaticShortcut(_ shortcut: KeyboardShortcut?, to action: ShortcutSettings.Action) {
        let presets = PresetService.shared
        if shortcutSettings.assign(shortcut, to: action, presets: &presets.presets) {
            presets.savePresets()
        } else {
            HotkeyService.shared.syncRegistrations()
        }
    }

    func assignPresetShortcut(_ shortcut: KeyboardShortcut?, forPresetID id: UUID, presets: inout [DisplayPreset]) -> Bool {
        shortcutSettings.assign(shortcut, toPresetID: id, presets: &presets)
    }

    // MARK: - Per-Display Settings

    /// Last known brightness of a physical display, used to seed the slider on
    /// reconnect until a DDC read lands. Nil for a display never seen before.
    func brightness(forDisplayUUID uuid: String) -> Double? {
        let key = Keys.brightnessPrefix + uuid
        guard defaults.object(forKey: key) != nil else { return nil }
        return defaults.double(forKey: key)
    }

    func setBrightness(_ value: Double, forDisplayUUID uuid: String) {
        defaults.set(value, forKey: Keys.brightnessPrefix + uuid)
    }

    // MARK: - Color History

    func addColorToHistory(_ hex: String) {
        var history = colorPickerHistory.filter { $0 != hex }
        history.insert(hex, at: 0)
        if history.count > 20 { history = Array(history.prefix(20)) }
        colorPickerHistory = history
    }

    // MARK: - JSON Persistence Helpers

    func save<T: Encodable>(_ value: T, filename: String) {
        let url = supportDir.appendingPathComponent(filename)
        do {
            let data = try JSONEncoder().encode(value)
            try data.write(to: url, options: .atomic)
        } catch {
            // best-effort persistence; a failed write is non-fatal
        }
    }

    func load<T: Decodable>(_ type: T.Type, filename: String) -> T? {
        let url = supportDir.appendingPathComponent(filename)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    // MARK: - Load All

    private func loadAll() {
        // Authoritative SMAppService state, not just UserDefaults, in case the user toggled
        // it externally or after a fresh install.
        launchAtLogin = LaunchService.shared.isEnabled
        launchAtLoginPrompted = defaults.bool(forKey: Keys.launchAtLoginPrompted)
        menuWidth = defaults.object(forKey: Keys.menuWidth) != nil
            ? defaults.double(forKey: Keys.menuWidth) : 320
        showCombinedBrightness = defaults.object(forKey: Keys.showCombinedBrightness) != nil
            ? defaults.bool(forKey: Keys.showCombinedBrightness) : true
        matchBrightnessByLuminance = defaults.object(forKey: Keys.matchByLuminance) != nil
            ? defaults.bool(forKey: Keys.matchByLuminance) : true
        smoothBrightnessChanges = defaults.object(forKey: Keys.smoothBrightness) != nil
            ? defaults.bool(forKey: Keys.smoothBrightness) : true
        if defaults.object(forKey: Keys.combinedBuiltinFactor) != nil {
            let storedFactor = defaults.double(forKey: Keys.combinedBuiltinFactor)
            combinedBuiltinBrightnessFactor = storedFactor.isFinite
                ? min(CombinedBrightnessMath.builtinAdjustmentRange.upperBound,
                      max(CombinedBrightnessMath.builtinAdjustmentRange.lowerBound, storedFactor))
                : CombinedBrightnessMath.defaultBuiltinAdjustment
        } else {
            combinedBuiltinBrightnessFactor = CombinedBrightnessMath.defaultBuiltinAdjustment
        }
        showVolumeSliders = defaults.object(forKey: Keys.showVolumeSliders) != nil
            ? defaults.bool(forKey: Keys.showVolumeSliders) : true
        showCombinedVolume = defaults.bool(forKey: Keys.showCombinedVolume)
        showConnectionSwitches = defaults.bool(forKey: Keys.showConnectionSwitches)
        showKeepAwakeInMenuBar = defaults.bool(forKey: Keys.showKeepAwakeInMenuBar)
        keepAwakeDisplaysOn = defaults.object(forKey: Keys.keepAwakeDisplaysOn) != nil
            ? defaults.bool(forKey: Keys.keepAwakeDisplaysOn) : true
        crossDisplayGaps = defaults.bool(forKey: Keys.crossDisplayGaps)
        disconnectBuiltinWhenDocked = defaults.bool(forKey: Keys.disconnectBuiltinWhenDocked)
        ddcCacheTTL = defaults.object(forKey: Keys.ddcCacheTTL) != nil
            ? defaults.double(forKey: Keys.ddcCacheTTL) : 5.0
        colorPickerHistory = defaults.stringArray(forKey: Keys.colorPickerHistory) ?? []
        brightnessKeyTarget = defaults.string(forKey: Keys.brightnessKeyTarget)
            .flatMap(BrightnessKeyTarget.init(rawValue:)) ?? .underCursor
        brightnessKeySelectedDisplayUUIDs = Set(defaults.stringArray(forKey: Keys.brightnessKeySelected) ?? [])
        volumeKeyTarget = defaults.string(forKey: Keys.volumeKeyTarget)
            .flatMap(VolumeKeyTarget.init(rawValue:)) ?? .audioOutput
        volumeKeySelectedDisplayUUIDs = Set(defaults.stringArray(forKey: Keys.volumeKeySelected) ?? [])
    }
}
