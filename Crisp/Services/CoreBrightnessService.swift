import Foundation

private let _SLSGetAppearanceTheme = privateSymbol(PrivateFramework.skyLight, "SLSGetAppearanceThemeLegacy",
    as: (@convention(c) () -> Bool).self)
private let _SLSSetAppearanceTheme = privateSymbol(PrivateFramework.skyLight, "SLSSetAppearanceThemeLegacy",
    as: (@convention(c) (Bool) -> Void).self)
// Animated variant: notify=true uses the crossfade Control Center uses, not the instant Legacy flip.
private let _SLSSetAppearanceThemeNotifying = privateSymbol(PrivateFramework.skyLight, "SLSSetAppearanceThemeNotifying",
    as: (@convention(c) (Bool, Bool) -> Void).self)

/// System Night Shift / True Tone / Dark Mode switches through private frameworks (CoreBrightness's
/// CBBlueLightClient / CBTrueToneClient, SkyLight), loaded at runtime, never linked.
@MainActor
final class CoreBrightnessService: ObservableObject {
    static let shared = CoreBrightnessService()

    @Published var nightShiftEnabled = false
    @Published var trueToneEnabled = false
    @Published var darkModeEnabled = false
    private(set) var nightShiftAvailable = false
    // Published because availability changes at runtime: CBTrueToneClient reports unavailable in clamshell,
    // so an app launched lid-closed must un-latch later.
    @Published private(set) var trueToneAvailable = false
    var darkModeAvailable: Bool { _SLSGetAppearanceTheme != nil && _SLSSetAppearanceTheme != nil }

    private var blueLightClient: NSObject?
    private var trueToneClient: NSObject?

    private init() {
        guard dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY) != nil else { return }
        if let cls = NSClassFromString("CBBlueLightClient") as? NSObject.Type {
            blueLightClient = cls.init()
            nightShiftAvailable = true
        }
        if let cls = NSClassFromString("CBTrueToneClient") as? NSObject.Type {
            let client = cls.init()
            trueToneClient = client
            trueToneAvailable = Self.isTrueToneAvailable(client)
        }
        refresh()
        observeSystemChanges()
    }

    /// Event-driven, never polled: dark mode through a distributed notification, Night Shift and True Tone
    /// through a CoreBrightness status callback; both call refresh().
    private func observeSystemChanges() {
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // responds(to:) guards a client without the selector.
        let nightShiftSel = NSSelectorFromString("setStatusNotificationBlock:")
        if let c = blueLightClient, c.responds(to: nightShiftSel) {
            let onChange: @convention(block) () -> Void = { [weak self] in
                Task { @MainActor in self?.refresh() }
            }
            typealias Fn = @convention(c) (NSObject, Selector, @convention(block) () -> Void) -> Void
            unsafeBitCast(c.method(for: nightShiftSel), to: Fn.self)(c, nightShiftSel, onChange)
        }
        // CBTrueToneClient has its own pair: the block stays silent until a type is registered too.
        let blockSel = NSSelectorFromString("registerNotificationCallbackBlock:withQueue:")
        let typeSel = NSSelectorFromString("registerNotificationForType:")
        if let c = trueToneClient, c.responds(to: blockSel), c.responds(to: typeSel) {
            let onChange: @convention(block) (UInt, AnyObject?) -> Void = { [weak self] _, _ in
                Task { @MainActor in self?.refresh() }
            }
            typealias BlockFn = @convention(c) (NSObject, Selector, @convention(block) (UInt, AnyObject?) -> Void,
                                                DispatchQueue) -> Bool
            typealias TypeFn = @convention(c) (NSObject, Selector, UInt) -> Bool
            _ = unsafeBitCast(c.method(for: blockSel), to: BlockFn.self)(c, blockSel, onChange, .main)
            for type: UInt in [1, 2] { // available, enabled
                _ = unsafeBitCast(c.method(for: typeSel), to: TypeFn.self)(c, typeSel, type)
            }
        }
    }

    /// The reads are XPC round trips: off main so the panel opens snappy.
    func refresh() {
        // The XPC client objects are safe to message from any thread, but NSObject is not Sendable: box them.
        let blueBox = UncheckedSendable(value: blueLightClient)
        let ttBox = UncheckedSendable(value: trueToneClient)
        DispatchQueue.global(qos: .userInitiated).async {
            var nightShift: Bool?
            if let c = blueBox.value {
                var buf = [UInt8](repeating: 0, count: 64)
                let sel = NSSelectorFromString("getBlueLightStatus:")
                if c.responds(to: sel) {
                    typealias Fn = @convention(c) (NSObject, Selector, UnsafeMutableRawPointer) -> Bool
                    let ok = buf.withUnsafeMutableBytes {
                        unsafeBitCast(c.method(for: sel), to: Fn.self)(c, sel, $0.baseAddress!)
                    }
                    // Status struct {BOOL active, BOOL enabled, ...}: enabled is at offset 1.
                    if ok { nightShift = buf[1] != 0 }
                }
            }
            var trueTone: Bool?
            var ttAvailable = false
            if let c = ttBox.value {
                // Re-checked every refresh: availability flips with the lid, and init may have run lid-closed.
                ttAvailable = Self.isTrueToneAvailable(c)
                if ttAvailable { trueTone = Self.boolCall(c, "enabled") }
            }
            let dark = _SLSGetAppearanceTheme?()
            DispatchQueue.main.async {
                if let nightShift { self.nightShiftEnabled = nightShift }
                if self.trueToneAvailable != ttAvailable { self.trueToneAvailable = ttAvailable }
                if let trueTone { self.trueToneEnabled = trueTone }
                // Do not clobber an optimistic toggle while the theme change may be in flight (docs/brightness-notes.md).
                if let dark, Date().timeIntervalSince(self.lastDarkModeSetAt) > 3.0 {
                    self.darkModeEnabled = dark
                }
            }
        }
    }

    private var lastDarkModeSetAt = Date.distantPast

    func setDarkMode(_ on: Bool) {
        darkModeEnabled = on
        lastDarkModeSetAt = Date()
        // Crossfades through AppKit's private NSGlobalPreferenceTransition, as System Settings does. Acquiring it
        // BLOCKS in the window server: off main (docs/brightness-notes.md, CoreBrightness).
        Task.detached(priority: .userInitiated) {
            // The transition must snapshot the control already released and re-tinted.
            try? await Task.sleep(nanoseconds: 120_000_000)
            let transition = (NSClassFromString("NSGlobalPreferenceTransition") as? NSObject.Type)?
                .perform(NSSelectorFromString("transition"))?.takeUnretainedValue() as? NSObject
            if let setNotifying = _SLSSetAppearanceThemeNotifying {
                setNotifying(on, transition == nil)
            } else {
                _SLSSetAppearanceTheme?(on)
            }
            if let transition {
                let sel = NSSelectorFromString("postChangeNotification:completionHandler:")
                typealias Post = @convention(c) (NSObject, Selector, Int, @escaping @convention(block) () -> Void) -> Void
                unsafeBitCast(transition.method(for: sel), to: Post.self)(transition, sel, 0, { _ = transition })
            }
        }
    }

    func setNightShift(_ on: Bool) {
        guard let c = blueLightClient else { return }
        Self.setBoolCall(c, "setEnabled:", on)
        nightShiftEnabled = on
        PresetService.shared.noteEffectChange(.nightShift)
    }

    /// The True Tone setting read live (about 0.1 ms), nil on a Mac without it. A reference mode makes True
    /// Tone unavailable but keeps the setting, which can still be read and set (docs/brightness-notes.md).
    var trueToneSetting: Bool? {
        guard let c = trueToneClient, Self.boolCall(c, "supported") else { return nil }
        return Self.boolCall(c, "enabled")
    }

    func setTrueTone(_ on: Bool) {
        guard let c = trueToneClient else { return }
        Self.setBoolCall(c, "setEnabled:", on)
        trueToneEnabled = on
        PresetService.shared.noteEffectChange(.trueTone)
    }

    /// Toggles True Tone off and on to clear a stale tint an external keeps after a full wake (#131;
    /// docs/brightness-notes.md). Reads live, so a stale value cannot switch it on for someone who has it off.
    @discardableResult
    func reassertTrueTone() -> Bool {
        guard let c = trueToneClient, Self.isTrueToneAvailable(c),
              Self.boolCall(c, "enabled") else { return false }
        Self.setBoolCall(c, "setEnabled:", false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            Self.setBoolCall(c, "setEnabled:", true)
            self.trueToneEnabled = true
        }
        return true
    }

    // MARK: - ObjC runtime call helpers

    private nonisolated static func isTrueToneAvailable(_ client: NSObject) -> Bool {
        boolCall(client, "supported") && boolCall(client, "available")
    }

    private nonisolated static func boolCall(_ obj: NSObject, _ name: String) -> Bool {
        let sel = NSSelectorFromString(name)
        guard obj.responds(to: sel) else { return false }
        typealias Fn = @convention(c) (NSObject, Selector) -> Bool
        return unsafeBitCast(obj.method(for: sel), to: Fn.self)(obj, sel)
    }

    private nonisolated static func setBoolCall(_ obj: NSObject, _ name: String, _ v: Bool) {
        let sel = NSSelectorFromString(name)
        guard obj.responds(to: sel) else { return }
        typealias Fn = @convention(c) (NSObject, Selector, Bool) -> Void
        unsafeBitCast(obj.method(for: sel), to: Fn.self)(obj, sel, v)
    }
}

/// For objects documented or observed thread-safe to message (the CoreBrightness XPC clients).
private struct UncheckedSendable<T>: @unchecked Sendable { let value: T }
