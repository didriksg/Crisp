import AppKit
import CoreGraphics
import ApplicationServices
import os.log

// MARK: - C Event Tap Callback

/// C callback for the CGEventTap; `userInfo` is an Unmanaged<BrightnessKeyService>. Runs on the tap's own thread.
private func brightnessKeyEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let service = Unmanaged<BrightnessKeyService>.fromOpaque(userInfo).takeUnretainedValue()
    return service.handleEventFromCallback(type: type, event: event)
}

// MARK: - BrightnessKeyService

/// Routes brightness keys to the display under the cursor: on an external the event is consumed and
/// BrightnessService adjusts it; on the built-in it passes through. Also routes volume and mute to
/// VolumeService when the audio output is a display with DDC or CEC volume (routeVolumePress).
@MainActor
final class BrightnessKeyService: @unchecked Sendable {
    static let shared = BrightnessKeyService()
    private init() {}

    // MARK: - Private State

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    /// Retained Unmanaged reference passed into the C callback. Released in stop().
    private var selfRetained: Unmanaged<BrightnessKeyService>?
    /// systemUptime of the last tap disable. retryUntilArmed waits rearmSettleDelay past it, since a re-arm
    /// during an unresolved revoke freezes input.
    private var disabledAt: TimeInterval = 0
    /// What the tap thread and the main thread share.
    private struct TapState {
        /// The current tap has received an event. On macOS 27.3 a tap made under "Choose Apps" never does (KeyAccess).
        var heardEvent = false
        /// The main thread did not start on a press in time. Until it runs again, a press gets the answer
        /// its kind got last, with no wait.
        var mainIsLate = false
        /// Presses taken since then that the main thread has still to act on.
        var latePresses = 0
        /// Whether Crisp took the last brightness press, and the last volume or mute press.
        var tookBrightness = false
        var tookVolume = false
    }
    private nonisolated let tapState = OSAllocatedUnfairLock(initialState: TapState())

    /// A brightness, volume or mute key-down, read on the tap thread. `fine` is Option+Shift, a quarter stop.
    private enum KeyPress: Sendable {
        case brightness(up: Bool, fine: Bool)
        case volume(keyCode: Int, fine: Bool)
    }

    /// The tap's own thread, kept for the life of the process. Every key press on the Mac waits for the tap's
    /// callback, so it must not wait behind work on the main thread
    /// (docs/best-practice/event-tap-threading.md).
    private nonisolated(unsafe) static let tapRunLoop: CFRunLoop = {
        let started = OSAllocatedUnfairLock<CFRunLoop?>(uncheckedState: nil)
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            started.withLockUnchecked { $0 = CFRunLoopGetCurrent() }
            // A port of its own keeps the loop running while no tap is installed.
            RunLoop.current.add(NSMachPort(), forMode: .common)
            ready.signal()
            while true { CFRunLoopRun() }
        }
        thread.name = "com.crisp.app.key-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return started.withLockUnchecked { $0 }!
    }()

    /// How long a brightness or volume key waits for the main thread to start on it.
    private nonisolated static let mainAnswerTimeout: TimeInterval = 0.2
    /// The most presses that are kept for a busy main thread. A held key repeats, and without a limit a
    /// stall of some seconds would end in dozens of steps at once. Further presses are taken and dropped.
    private nonisolated static let maxLatePresses = 4
    /// Read at launch; false once trust drops, so a later grant is not judged by a stale answer.
    private(set) var trustedSinceLaunch = AXIsProcessTrusted()
    /// The user turned the keys switch on this session, so on macOS 27.3 the steps show until the keys work.
    var asked = false

    var access: KeyAccess {
        var split = false
        if #available(macOS 27.3, *) { split = true }
        return .resolve(
            splitPermissions: split, axTrusted: AXIsProcessTrusted(),
            postAccess: split && CGPreflightPostEventAccess(),
            heardEvent: tapState.withLock { $0.heardEvent }, trustedSinceLaunch: trustedSinceLaunch)
    }

    // MARK: - NX Media Key Constants
    // `nonisolated` constants so the tap callback can read them off the main actor.

    /// CGEventType raw value for NSSystemDefined / NX_SYSDEFINED events (media keys).
    private nonisolated static let cgEventTypeSystemDefinedRaw: UInt32 = 14
    /// NX_SUBTYPE_AUX_CONTROL_BUTTONS, the subtype value for media/function keys.
    private nonisolated static let nxSubtypeAuxControlButtons: Int16 = 8
    /// NX_KEYTYPE_BRIGHTNESS_UP
    private nonisolated static let nxKeytypeBrightnessUp: Int = 2
    /// NX_KEYTYPE_BRIGHTNESS_DOWN
    private nonisolated static let nxKeytypeBrightnessDown: Int = 3
    /// NX_KEYTYPE_SOUND_UP / SOUND_DOWN / MUTE
    private nonisolated static let nxKeytypeSoundUp: Int = 0
    private nonisolated static let nxKeytypeSoundDown: Int = 1
    private nonisolated static let nxKeytypeMute: Int = 7

    /// Notice level: #57 lost a round trip on a silently dead tap.
    private nonisolated static let log = Logger(subsystem: "com.crisp.app", category: "keys")

    // MARK: - Start / Stop

    /// Starts the tap whenever trust is effective, not only at launch: after an upgrade the launch-time
    /// check can read false while macOS re-validates the bundle.
    func startIfTrusted() {
        if AXIsProcessTrusted() { start() }
    }

    /// Safe to call multiple times: a running tap is not re-created.
    func start() {
        guard eventTap == nil else { return }

        // Create the tap directly: AXIsProcessTrusted is unreliable with ad-hoc signed Debug builds.
        let retained = Unmanaged.passRetained(self)
        selfRetained = retained

        // Also tap keyDown (type 10): with no built-in display (clamshell) macOS can suppress the NX_SYSDEFINED
        // brightness event while the raw keyDown still flows (#21).
        let mask = CGEventMask(1 << Self.cgEventTypeSystemDefinedRaw)
            | CGEventMask(1 << CGEventType.keyDown.rawValue)

        let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: brightnessKeyEventCallback,
            userInfo: retained.toOpaque()
        )

        guard let tap else {
            retained.release()
            selfRetained = nil
            retryUntilArmed()
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        // What each kind of press got last is kept: a new tap routes the same way.
        tapState.withLock {
            $0.heardEvent = false
            $0.mainIsLate = false
            $0.latePresses = 0
        }
        CFRunLoopAddSource(Self.tapRunLoop, source, .commonModes)
        CFRunLoopWakeUp(Self.tapRunLoop)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        stopRetrying()
        startTrustWatchdog()
        Self.log.notice("key tap armed")
    }

    func stop() {
        stopTrustWatchdog()
        if let tap = eventTap {
            Self.log.notice("key tap removed")
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(Self.tapRunLoop, source, .commonModes)
            }
        }
        eventTap = nil
        runLoopSource = nil

        selfRetained?.release()
        selfRetained = nil
    }

    // MARK: - Accessibility retry
    // No system notification exists for trust changes, so poll and retry on app activation. Never give up
    // after a timeout: the feature would stay dead until a restart.

    private var pollTimer: Timer?
    private var activationObserver: NSObjectProtocol?

    private func retryUntilArmed() {
        // ponytail: unbounded 2s poll; tapCreate is cheap. The activation observer makes it feel instant.
        if pollTimer == nil {
            Self.log.notice("key tap refused (Accessibility not granted for this build?), retrying every 2 s")
            pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
                // The timer stays out of the main-actor block below. Handing it in reads as
                // a race even though both halves run on the main run loop.
                guard let self else { timer.invalidate(); return }
                // Scheduled from the main actor, so it fires on the main run loop.
                MainActor.assumeIsolated { self.armIfSettled() }
            }
        }
        if activationObserver == nil {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.armIfSettled() }
            }
        }
    }

    /// Outlasts the AXIsProcessTrusted()/TCC lag after a revoke; re-arming earlier churns and freezes input.
    private static let rearmSettleDelay: TimeInterval = 3.0

    /// disabledAt is 0 on the initial grant flow, so this arms immediately then.
    private func armIfSettled() {
        guard ProcessInfo.processInfo.systemUptime - disabledAt >= Self.rearmSettleDelay else { return }
        let trusted = AXIsProcessTrusted()
        // A removal can disable the tap before the watchdog sees trust drop.
        if !trusted { trustedSinceLaunch = false }
        // On 27.3 a "Choose Apps" grant with no app set to Always lets the tap be made while trust reads false;
        // the watchdog then tears it down every 4 s.
        if #available(macOS 27.3, *), !trusted { return }
        start()
    }

    private func stopRetrying() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let obs = activationObserver {
            NotificationCenter.default.removeObserver(obs)
            activationObserver = nil
        }
    }

    // MARK: - Trust watchdog
    // A revoke freezes clicks system-wide for ~1s until WindowServer times the tap out. Poll trust faster
    // than that and tear the tap down at once.

    private var trustWatchdog: Timer?

    private func startTrustWatchdog() {
        guard trustWatchdog == nil else { return }
        // ponytail: 0.5s poll, inside the ~1s tap timeout; AXIsProcessTrusted() is a cheap TCC lookup.
        trustWatchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            // As with the poll timer, the timer stays out of the main-actor block.
            guard let self else { timer.invalidate(); return }
            // Scheduled from the main actor, so it fires on the main run loop.
            MainActor.assumeIsolated {
                guard self.eventTap != nil, !AXIsProcessTrusted() else { return }
                Self.log.notice("Accessibility trust dropped, tearing the key tap down")
                self.trustedSinceLaunch = false
                self.disabledAt = ProcessInfo.processInfo.systemUptime
                self.stop()
                self.retryUntilArmed()
            }
        }
    }

    private func stopTrustWatchdog() {
        trustWatchdog?.invalidate()
        trustWatchdog = nil
    }

    // MARK: - Event Handling
    // The callback runs on the tap's thread. Only a brightness, volume or mute key-down is answered on the
    // main thread, where the displays, the settings and the pointer are, and the tap thread waits for that
    // answer for a short time only. Every other event returns at once.

    /// Returns nil to consume the event, or a passthrough of it.
    nonisolated func handleEventFromCallback(
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        // The system disabled the tap. Never re-enable it here: after a revoke AXIsProcessTrusted() keeps
        // returning a cached true for a second or two, and re-enabling then freezes clicks system-wide. Tear it
        // down and let retryUntilArmed re-install it once trust has resolved.
        if type.rawValue == CGEventType.tapDisabledByTimeout.rawValue ||
           type.rawValue == CGEventType.tapDisabledByUserInput.rawValue {
            Self.log.notice("key tap disabled by the system (\(type.rawValue == CGEventType.tapDisabledByTimeout.rawValue ? "timeout" : "user input", privacy: .public)), re-arming after settle")
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.disabledAt = ProcessInfo.processInfo.systemUptime
                    self.stop()
                    self.retryUntilArmed()
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // Any event proves the tap is live, which a "Choose Apps" grant on 27.3 never gives.
        let first = tapState.withLock { state in
            defer { state.heardEvent = true }
            return !state.heardEvent
        }
        if first { Self.log.notice("key tap heard its first event") }

        guard let press = Self.press(type: type, event: event), consumes(press) else {
            return Unmanaged.passUnretained(event)
        }
        return nil
    }

    /// The brightness, volume or mute key-down in `event`, if it is one.
    nonisolated private static func press(type: CGEventType, event: CGEvent) -> KeyPress? {
        let fine = event.flags.contains([.maskAlternate, .maskShift])
        // Raw keyDown fallback (144/145): in clamshell macOS can suppress the NX_SYSDEFINED event (#21).
        // Third-party keyboards in media-key mode send F14/F15 (107/113) with no SYSDEFINED event (#69).
        if type.rawValue == CGEventType.keyDown.rawValue {
            switch event.getIntegerValueField(.keyboardEventKeycode) {
            case 144, 113: return .brightness(up: true, fine: fine)
            case 145, 107: return .brightness(up: false, fine: fine)
            default: return nil
            }
        }
        // NSEvent is made only from a system-defined event, never from a key event, which would read the
        // keyboard layout off the main thread.
        guard type.rawValue == cgEventTypeSystemDefinedRaw,
              let nsEvent = NSEvent(cgEvent: event),
              nsEvent.subtype.rawValue == nxSubtypeAuxControlButtons
        else { return nil }
        let data1 = nsEvent.data1
        // Bit 8 clear is key-down. A key-up always passes through.
        guard (data1 & 0x0100) == 0 else { return nil }
        let keyCode = (data1 >> 16) & 0xFF
        switch keyCode {
        case nxKeytypeBrightnessUp, nxKeytypeBrightnessDown:
            return .brightness(up: keyCode == nxKeytypeBrightnessUp, fine: fine)
        case nxKeytypeSoundUp, nxKeytypeSoundDown, nxKeytypeMute:
            return .volume(keyCode: keyCode, fine: fine)
        default:
            return nil
        }
    }

    /// Whether Crisp takes `press`. Asks the main thread and waits at most `mainAnswerTimeout` for it to
    /// start. If it does not, the press gets the answer its kind got last: taken, and the main thread
    /// steps when it is free, or left to macOS. Later presses get that answer with no wait until the main
    /// thread runs again, so one stall costs one wait, and at most `maxLatePresses` of them are kept.
    nonisolated private func consumes(_ press: KeyPress) -> Bool {
        let isVolume = if case .volume = press { true } else { false }
        let (late, last, room) = tapState.withLock { state in
            let last = isVolume ? state.tookVolume : state.tookBrightness
            let room = state.mainIsLate && last && state.latePresses < Self.maxLatePresses
            if room { state.latePresses += 1 }
            return (state.mainIsLate, last, room)
        }
        if late {
            if room { DispatchQueue.main.async { MainActor.assumeIsolated { self.act(on: press) } } }
            return last
        }
        let answer = KeyPressAnswer()
        DispatchQueue.main.async {
            let start = answer.begin()
            self.tapState.withLock {
                $0.mainIsLate = false
                $0.latePresses = 0
            }
            MainActor.assumeIsolated {
                switch start {
                case .answer: answer.finish(consumed: self.route(press))
                case .act: self.act(on: press)
                case .nothing: break
                }
            }
        }
        var wasLate = false
        let consumed = answer.wait(timeout: Self.mainAnswerTimeout, lateAnswer: last) {
            wasLate = true
            tapState.withLock {
                $0.mainIsLate = true
                $0.latePresses = last ? 1 : 0
            }
        }
        if wasLate {
            Self.log.notice("main thread busy, key \(consumed ? "taken as last time" : "left to macOS", privacy: .public)")
        } else {
            tapState.withLock { if isVolume { $0.tookVolume = consumed } else { $0.tookBrightness = consumed } }
        }
        return consumed
    }

    /// True when Crisp takes the press; it then steps the displays.
    private func route(_ press: KeyPress) -> Bool {
        switch press {
        case .brightness(let up, let fine): routeBrightnessPress(up: up, fine: fine)
        case .volume(let keyCode, let fine): routeVolumePress(keyCode: keyCode, fine: fine)
        }
    }

    /// A press the tap thread took while the main thread was busy. The event is gone, so a brightness press
    /// steps the display under the pointer itself, the built-in too.
    private func act(on press: KeyPress) {
        switch press {
        case .brightness(let up, let fine): adjustFromShortcut(up: up, fine: fine)
        case .volume(let keyCode, let fine): _ = routeVolumePress(keyCode: keyCode, fine: fine)
        }
    }

    /// Brightness key-down routing from both the media-key and raw-keyDown paths. True consumes the event.
    private func routeBrightnessPress(up: Bool, fine: Bool) -> Bool {
        // Explicit targets (allDisplays/selected) win; underCursor, or a selected set with nothing attached,
        // falls through.
        if explicitTargets() != nil {
            Task { @MainActor in
                if let targets = self.explicitTargets() { self.adjustDisplays(targets, up: up, fine: fine) }
            }
            // Consume: macOS must not also bump the built-in.
            return true
        }

        let mouseLocation = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }),
              let displayID = screen.displayIDIfKnown
        else {
            return false
        }

        // Consume only when the cursor is on a live, controllable external: leaving clamshell leaves NSScreen
        // reporting a stale external, and consuming there swallowed the press (built-in dead ~30s). Fail safe:
        // pass through when unsure (#12).
        guard let display = DisplayManagerAccessor.shared.displays.first(where: { $0.displayID == displayID }),
              !display.isBuiltin
        else {
            return false
        }

        Task { @MainActor in
            let displays = DisplayManagerAccessor.shared.displays
            guard let display = displays.first(where: { $0.displayID == displayID }) else { return }
            self.adjustDisplays([display], up: up, fine: fine)
        }

        return true
    }

    /// Routes volume/mute to external speaker volume only when the default audio output is that monitor (#23):
    /// HDMI/DP audio has no macOS volume control otherwise. Other routes pass through.
    private func routeVolumePress(keyCode: Int, fine: Bool) -> Bool {
        // Consume only when a live volume-capable display owns the audio output.
        let targets = VolumeService.shared.volumeKeyTargets(in: DisplayManagerAccessor.shared.displays)
        guard let primary = targets.first else { return false }

        Task { @MainActor in
            let service = VolumeService.shared
            // Several targets (identical monitors, a selection) each step from their own level.
            for target in targets {
                switch keyCode {
                case Self.nxKeytypeMute:
                    service.toggleMute(for: target)
                default:
                    service.stepVolume(for: target, up: keyCode == Self.nxKeytypeSoundUp, fine: fine)
                }
            }
            if let screen = NSScreen.screen(for: primary.displayID) {
                let hud = BrightnessHUDService.shared
                if primary.volumeBackend == .cec {
                    // Show what the key requested. The TV owns the level and mute state.
                    switch keyCode {
                    case Self.nxKeytypeMute:
                        hud.show(title: String(localized: "Toggle Mute"), detail: primary.name, symbol: "speaker.slash.fill", on: screen)
                    case Self.nxKeytypeSoundUp:
                        hud.show(title: String(localized: "Volume Up"), detail: primary.name, symbol: "speaker.plus.fill", on: screen)
                    default:
                        hud.show(title: String(localized: "Volume Down"), detail: primary.name, symbol: "speaker.minus.fill", on: screen)
                    }
                } else if primary.hasVolumeSlider {
                    hud.show(level: primary.volume, image: primary.volume <= 0 ? .mute : .volume, on: screen)
                }
            }
        }
        // Consume: macOS must not also show its "no volume control" OSD.
        return true
    }

    /// The Brightness Keys target setting's displays, or nil to leave it to the pointer (also a selected set
    /// with none attached, so a press still does something).
    private func explicitTargets() -> [DisplayInfo]? {
        let displays = DisplayManagerAccessor.shared.displays
        switch SettingsService.shared.brightnessKeyTarget {
        case .allDisplays:
            return displays
        case .selected:
            let selected = SettingsService.shared.brightnessKeySelectedDisplayUUIDs
            let targets = displays.filter { selected.contains($0.displayUUID) }
            return targets.isEmpty ? nil : targets
        case .underCursor:
            return nil
        }
    }

    /// Steps brightness for a shortcut from Settings > Keyboard Shortcuts (#160). Same stops, fades, banner
    /// and targets as the keys, but it moves the built-in itself: a shortcut has no event to pass through.
    func adjustFromShortcut(up: Bool, fine: Bool = false) {
        if let targets = explicitTargets() {
            adjustDisplays(targets, up: up, fine: fine)
            return
        }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }),
              let displayID = screen.displayIDIfKnown,
              let display = DisplayManagerAccessor.shared.displays.first(where: { $0.displayID == displayID })
        else { return }
        adjustDisplays([display], up: up, fine: fine)
    }

    /// Volume shortcuts (#23, #160) press the real volume keys, so macOS steps the selected output and the
    /// tap still routes a DDC monitor's press. Posting needs Accessibility.
    func adjustVolumeFromShortcut(up: Bool) {
        postMediaKey(up ? Self.nxKeytypeSoundUp : Self.nxKeytypeSoundDown)
    }

    func toggleVolumeMuteFromShortcut() {
        postMediaKey(Self.nxKeytypeMute)
    }

    /// One key down and up as NX_SYSDEFINED events (subtype 8, the media keys) with no modifier flags, so a
    /// held shortcut modifier does not turn the press into Option+Volume (Sound settings) or a fine step.
    private func postMediaKey(_ key: Int) {
        // Not CGPreflightPostEventAccess: it kept answering false after a grant until relaunch.
        guard AXIsProcessTrusted() else {
            Self.log.notice("volume shortcut: no Accessibility, key press not posted")
            return
        }
        for state in [0xa, 0xb] {
            NSEvent.otherEvent(
                with: .systemDefined, location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                data1: (key << 16) | (state << 8), data2: -1
            )?.cgEvent?.post(tap: .cghidEventTap)
        }
    }

    private struct InFlightCombined {
        let value: Double
        let expiresAt: DispatchTime
        let displayIDs: [CGDirectDisplayID]
        let matchByLuminance: Bool
    }

    /// The latest combined target during key repeats, so a held key advances stop by stop, not from a mid-fade value.
    private var inFlightCombined: InFlightCombined?

    /// Moves each display to its next stop through BrightnessService's fade and shows the HUD. `fine` is the
    /// Option+Shift quarter step (a shortcut always moves a whole stop).
    @MainActor
    private func adjustDisplays(_ displays: [DisplayInfo], up: Bool, fine: Bool = false) {
        let screens = NSScreen.screens
        if displays.count > 1 {
            switch adjustDisplaysCombined(displays, screens: screens, up: up, fine: fine) {
            case .combined:
                return
            case .stepAll:
                break
            case .stepSubset(let indices):
                stepDisplaysIndividually(indices.map { displays[$0] }, screens: screens, up: up, fine: fine)
                return
            }
        }
        inFlightCombined = nil
        stepDisplaysIndividually(displays, screens: screens, up: up, fine: fine)
    }

    @MainActor
    private func stepDisplaysIndividually(
        _ displays: [DisplayInfo],
        screens: [NSScreen],
        up: Bool,
        fine: Bool
    ) {
        for display in displays {
            // Step from the running fade's target, not the value it passes through, or a held key never passes the first stop.
            let from = BrightnessService.shared.inFlightTarget(for: display.displayID) ?? display.brightness
            let newBrightness = max(0.0, min(display.maxBrightness,
                                             BrightnessKeySteps.next(from: from, up: up, fine: fine)))
            BrightnessService.shared.setBrightnessSmooth(newBrightness, for: display)
            if let screen = screens.first(where: { $0.displayIDIfKnown == display.displayID }) {
                BrightnessHUDService.shared.show(brightness: newBrightness / display.maxBrightness * 100.0, on: screen)
            }
        }
    }

    /// Steps several displays on the 0...100 combined scale of `CombinedBrightnessView`: luminance-matched when
    /// `matchBrightnessByLuminance` is on, the same percentage otherwise (#366). Returns `.stepAll` or
    /// `.stepSubset` when screens above Combined 100% (Extra Brightness) should step independently.
    @MainActor
    private func adjustDisplaysCombined(
        _ displays: [DisplayInfo],
        screens: [NSScreen],
        up: Bool,
        fine: Bool
    ) -> CombinedBrightnessMath.MultiDisplayKeyMode {
        let service = BrightnessService.shared
        let matchByLuminance = SettingsService.shared.matchBrightnessByLuminance
        // In-flight targets, so a mid-fade handoff at the top of the scale does not bounce externals back.
        let states = displays.map {
            service.combinedDisplayState(
                for: $0,
                matchByLuminance: matchByLuminance,
                brightness: service.inFlightTarget(for: $0.displayID)
            )
        }
        let refNits = CombinedBrightnessMath.referenceMaxNits(for: states, matchByLuminance: matchByLuminance)
        let ids = displays.map(\.displayID)
        let now = DispatchTime.now()
        let from: Double
        if let cached = inFlightCombined,
           cached.displayIDs == ids,
           cached.matchByLuminance == matchByLuminance,
           now < cached.expiresAt {
            from = cached.value
        } else {
            from = CombinedBrightnessMath.groupControlValue(for: states, matchByLuminance: matchByLuminance)
        }
        let levels = states.map(\.brightness)
        let maxLevels = displays.map { max(100.0, $0.maxBrightness) }
        let builtinAdjustment = SettingsService.shared.combinedBuiltinBrightnessFactor
        let ceilings: [Double] = zip(displays, states).map { display, state in
            switch CombinedBrightnessMath.groupTarget(
                combined: 100.0,
                for: state,
                referenceMaxNits: refNits,
                matchByLuminance: matchByLuminance,
                builtinAdjustment: builtinAdjustment,
                supportsBuiltinLinear: BrightnessService.supportsLinearBrightness
            ) {
            case .brightness(let value):
                return value
            case .builtinLinear(let linear):
                let estimated = CombinedBrightnessMath.estimatedBuiltinPercent(forLinear: linear)
                // macOS's curve can sit a few percent above sqrt(linear)*100: settled at or below the Combined-100% linear
                // level, treat the current value as the ceiling so a fine step down rejoins Combined.
                if service.inFlightTarget(for: display.displayID) == nil,
                   state.brightness <= 100.0,
                   let actualLinear = service.linearBrightness(for: display.displayID),
                   actualLinear <= linear + 0.015 {
                    return max(estimated, state.brightness)
                }
                return estimated
            }
        }
        let mode = CombinedBrightnessMath.multiDisplayKeyMode(
            levels: levels,
            maxLevels: maxLevels,
            combinedCeilings: ceilings,
            groupValue: from,
            up: up,
            fine: fine
        )
        if mode != .combined {
            inFlightCombined = nil
            return mode
        }
        let target = max(0.0, min(100.0, BrightnessKeySteps.next(from: from, up: up, fine: fine)))
        inFlightCombined = InFlightCombined(
            value: target,
            expiresAt: now + 0.35,
            displayIDs: ids,
            matchByLuminance: matchByLuminance
        )

        for display in displays {
            let displayID = display.displayID
            let displayMax = max(100.0, display.maxBrightness)
            let hudLevel = service.applyCombinedSmooth(
                target,
                to: display,
                referenceMaxNits: refNits,
                matchByLuminance: matchByLuminance
            ) { settled in
                guard #available(macOS 26.0, *),
                      let liveScreen = NSScreen.screen(for: displayID) else { return }
                BrightnessHUDService.shared.show(brightness: settled / displayMax * 100.0, on: liveScreen)
            }
            if let screen = screens.first(where: { $0.displayIDIfKnown == displayID }) {
                BrightnessHUDService.shared.show(brightness: hudLevel, on: screen)
            }
        }
        return .combined
    }
}

extension BrightnessKeyService {
    /// Arms the tap and asks for Accessibility: the system prompt plus the System Settings pane, since the
    /// one-shot prompt may be gone. Nothing is asked at launch.
    static func requestAccess() {
        shared.asked = true
        shared.start()
        // The key is named outright: kAXTrustedCheckOptionPrompt is a global var in the CLT SDK. On 27.3 this
        // shows no dialog but lists Crisp under + > Recently Requested in System & App Protection Override.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        openSettings()
    }

    /// Accessibility, renamed System & App Protection Override on macOS 27.3 (the anchor still lands there).
    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
