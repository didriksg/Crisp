import AppKit
import Carbon.HIToolbox
import os.log

/// Registers Crisp's global shortcuts via Carbon RegisterEventHotKey (#61). It needs no Accessibility
/// permission (unlike the CGEventTap the brightness keys use) and fires whatever app has focus.
@MainActor
final class HotkeyService {
    static let shared = HotkeyService()
    private init() {}

    private static let log = Logger(subsystem: "com.crisp.app", category: "hotkey")

    private enum Target {
        case preset(UUID)
        case input(InputShortcut)
        case hidpiToggle
        case builtinDisplayToggle
        case brightness(up: Bool)
        case volume(up: Bool)
        case muteVolume
    }

    private typealias RepeatAction = @MainActor @Sendable () -> Void

    private var handlerRef: EventHandlerRef?
    private var registrations: [UInt32: (ref: EventHotKeyRef, target: Target)] = [:]
    private var nextID: UInt32 = 1
    /// While nonzero, syncRegistrations() registers nothing, so a recorder can capture any combo. A count:
    /// two recorder rows can overlap, and a Bool would re-arm while one still records.
    private var suspensions = 0

    private var builtinToggleRunning = false
    private var switchingInputs: Set<String> = []

    /// Held-down repeat for brightness and volume shortcuts: Carbon hotkeys fire once per press, so the
    /// repeat is ours; kEventHotKeyReleased stops it.
    private var repeatTimer: Timer?
    /// Stops the repeat if a release never arrives (another app takes the combo, the modifier goes up
    /// first); well past a full sweep of sixteen stops.
    private static let repeatCeiling: TimeInterval = 5.0

    func beginSuspension() {
        suspensions += 1
        syncRegistrations()
    }

    func endSuspension() {
        suspensions = max(0, suspensions - 1)
        syncRegistrations()
    }

    /// Rebuilds every registration from current state. Idempotent; called from launch,
    /// PresetService.savePresets() and the recorder.
    func syncRegistrations() {
        for reg in registrations.values { UnregisterEventHotKey(reg.ref) }
        registrations = [:]
        guard suspensions == 0 else {
            Self.log.info("synced: suspended (\(self.suspensions) recorder(s)), nothing registered")
            return
        }
        for binding in SettingsService.shared.inputBindings {
            register(binding.shortcut, for: .input(binding.id))
        }
        for preset in PresetService.shared.presets {
            if let shortcut = preset.shortcut { register(shortcut, for: .preset(preset.id)) }
        }
        if let shortcut = SettingsService.shared.shortcut(for: .hidpi) {
            register(shortcut, for: .hidpiToggle)
        }
        if PhysicalDisplayToggleService.shared.canToggleBuiltin,
           let shortcut = SettingsService.shared.shortcut(for: .builtinDisplay) {
            register(shortcut, for: .builtinDisplayToggle)
        }
        if let shortcut = SettingsService.shared.shortcut(for: .brightnessUp) {
            register(shortcut, for: .brightness(up: true))
        }
        if let shortcut = SettingsService.shared.shortcut(for: .brightnessDown) {
            register(shortcut, for: .brightness(up: false))
        }
        if let shortcut = SettingsService.shared.shortcut(for: .volumeUp) {
            register(shortcut, for: .volume(up: true))
        }
        if let shortcut = SettingsService.shared.shortcut(for: .volumeDown) {
            register(shortcut, for: .volume(up: false))
        }
        if let shortcut = SettingsService.shared.shortcut(for: .mute) {
            register(shortcut, for: .muteVolume)
        }
        Self.log.info("synced: \(self.registrations.count) hotkey(s) registered")
    }

    private func register(_ shortcut: KeyboardShortcut, for target: Target) {
        installHandlerIfNeeded()
        let id = nextID
        nextID &+= 1
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4372_7370), id: id)  // "Crsp"
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.carbonModifiers, hotKeyID,
                                         GetEventDispatcherTarget(), 0, &ref)
        if let ref {
            registrations[id] = (ref, target)
        } else {
            Self.log.error("RegisterEventHotKey failed (status \(status)) for \(shortcut.display, privacy: .public)")
        }
    }

    /// One process-wide handler; events carry the EventHotKeyID. A press runs the action, a release ends a
    /// held repeat.
    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                          eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                          eventKind: UInt32(kEventHotKeyReleased))
        ]
        let status = InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ in
            // C-function callback, no captures; read which hotkey fired, then
            // hop to the main actor for the action.
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            let id = hotKeyID.id
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            Task { @MainActor in
                if pressed {
                    HotkeyService.shared.fire(id: id)
                } else {
                    HotkeyService.shared.releaseHeld(id: id)
                }
            }
            return noErr
        }, eventTypes.count, &eventTypes, nil, &handlerRef)
        if status != noErr { Self.log.error("InstallEventHandler failed (status \(status))") }
    }

    private func fire(id: UInt32) {
        Self.log.info("hotkey press: id \(id), known=\(self.registrations[id] != nil)")
        switch registrations[id]?.target {
        case .input(let action):
            guard switchingInputs.insert(action.uuid).inserted else { return }
            Task { @MainActor in
                defer { switchingInputs.remove(action.uuid) }
                let manager = PhysicalDisplayToggleService.shared.displayManager
                if !(await InputSwitchService.shared.run(action, displays: manager?.displays ?? [])) {
                    NSSound.beep()
                }
                manager?.refreshDisplays()
            }
        case .preset(let presetID):
            guard let preset = PresetService.shared.presets.first(where: { $0.id == presetID }),
                  !PresetService.shared.isApplying
            else { return }
            Task { await PresetService.shared.applyPreset(preset) }
        case .hidpiToggle:
            toggleHiDPIUnderCursor()
        case .builtinDisplayToggle:
            toggleBuiltinDisplay()
        case .brightness(let up):
            BrightnessKeyService.shared.adjustFromShortcut(up: up)
            startRepeat { BrightnessKeyService.shared.adjustFromShortcut(up: up) }
        case .volume(let up):
            BrightnessKeyService.shared.adjustVolumeFromShortcut(up: up)
            startRepeat { BrightnessKeyService.shared.adjustVolumeFromShortcut(up: up) }
        case .muteVolume:
            BrightnessKeyService.shared.toggleVolumeMuteFromShortcut()
        case nil:
            break
        }
    }

    /// Only brightness and volume shortcuts repeat; a preset shortcut released while one is held must not
    /// cut it short.
    private func releaseHeld(id: UInt32) {
        switch registrations[id]?.target {
        case .brightness, .volume: stopRepeat()
        default: break
        }
    }

    /// Steps while the shortcut is held, after the system's repeat delay and at its rate, like a held
    /// brightness key.
    private func startRepeat(_ action: @escaping RepeatAction) {
        stopRepeat()
        let deadline = Date().addingTimeInterval(Self.repeatCeiling)
        let timer = Timer(fire: Date().addingTimeInterval(NSEvent.keyRepeatDelay),
                          interval: NSEvent.keyRepeatInterval,
                          repeats: true) { timer in
            guard Date() < deadline else { timer.invalidate(); return }
            MainActor.assumeIsolated { action() }
        }
        RunLoop.main.add(timer, forMode: .common)
        repeatTimer = timer
    }

    private func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    // MARK: - Action

    /// Uses the connection service's queue and last-screen guard, and its saved record when the built-in
    /// has left the live list.
    private func toggleBuiltinDisplay() {
        guard !builtinToggleRunning else { return }
        builtinToggleRunning = true
        Task { @MainActor in
            defer { builtinToggleRunning = false }
            let service = PhysicalDisplayToggleService.shared
            let result = await service.toggleBuiltin()
            service.displayManager?.refreshDisplays()
            if case .failure(let error) = result {
                Self.log.notice("built-in display toggle refused: \(error.description, privacy: .public)")
                NSSound.beep()
            }
        }
    }

    /// Flips the display under the pointer between the HiDPI and 1x variant of its current size, like the
    /// twin row in the Resolution list.
    func toggleHiDPIUnderCursor() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }),
              let displayID = screen.displayIDIfKnown,
              let display = DisplayManagerAccessor.shared.displays.first(where: { $0.displayID == displayID }),
              let current = display.currentDisplayMode,
              let target = Self.hiDPITwin(of: current, in: display.availableModes)
        else {
            // No twin at this size (or the display vanished): audible no-op instead of
            // a shortcut that silently does nothing.
            Self.log.info("hidpi toggle: no twin under pointer, beeping")
            NSSound.beep()
            return
        }
        Self.log.info("hidpi toggle: switching display \(displayID) to \(target.width)x\(target.height) hidpi=\(target.isHiDPI)")
        Task { @MainActor in
            guard await ResolutionService.shared.setDisplayMode(target, for: displayID),
                  let screen = NSScreen.screen(for: displayID)
            else { return }
            // Says which mode the shortcut landed on (#369); only after the switch,
            // so the banner sits on the screen's new edge.
            BrightnessHUDService.shared.show(
                title: target.isHiDPI ? String(localized: "HiDPI On") : String(localized: "HiDPI Off"),
                detail: target.resolutionString,
                on: screen)
        }
    }

    /// Same logical size, opposite scaling; keeps the refresh rate when the twin offers it (tolerant match,
    /// CG reports fractional rates), else the highest-refresh twin.
    static func hiDPITwin(of current: DisplayMode, in modes: [DisplayMode]) -> DisplayMode? {
        let twins = modes.filter {
            $0.width == current.width && $0.height == current.height && $0.isHiDPI != current.isHiDPI
        }
        return twins.first { ResolutionService.refreshMatches($0.refreshRate, current.refreshRate) }
            ?? twins.max { $0.refreshRate < $1.refreshRate }
    }
}
