import AppKit
import Combine
@preconcurrency import ScreenCaptureKit

@MainActor
final class OLEDProtection: NSObject, ObservableObject {
    private static var asleep = false
    private static var controllers: [String: OLEDProtection] = [:]

    static func controller(for uuid: String) -> OLEDProtection {
        if let controller = controllers[uuid] { return controller }
        let controller = OLEDProtection(uuid)
        controllers[uuid] = controller
        return controller
    }

    static func restore() {
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { note in
                let sleeping = note.name == NSWorkspace.screensDidSleepNotification
                MainActor.assumeIsolated {
                    asleep = sleeping
                    for controller in controllers.values { controller.configure() }
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { discover() }
        }
        discover()
    }

    private static func discover() {
        for screen in NSScreen.screens {
            let id = screen.displayID
            if CGDisplayIsBuiltin(id) == 0, let uuid = CGHelpers.uuidString(for: id) {
                _ = controller(for: uuid)
            }
        }
    }

    // Optional local override for users who also run a separate screensaver.
    private var alternateApp: String? { UserDefaults.standard.string(forKey: "oled.alternateApp") }
    private let key: String
    private let uuid: String
    private var timer: Timer?
    private var pausedUntil = 0.0
    private func now() -> Double { ProcessInfo.processInfo.systemUptime }
    @Published private(set) var paused = false
    @Published private(set) var failed = false
    @Published private(set) var suspended = false
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: key + "enabled")
            configure()
        }
    }
    @Published var visual: Bool {
        didSet {
            UserDefaults.standard.set(visual, forKey: key + "visual")
            configure()
        }
    }
    @Published var minutes: Int {
        didSet {
            UserDefaults.standard.set(minutes, forKey: key + "minutes")
            configure()
        }
    }

    private init(_ uuid: String) {
        self.uuid = uuid
        let prefix = "oled." + uuid + "."
        key = prefix
        let prefs = UserDefaults.standard
        enabled = prefs.bool(forKey: prefix + "enabled")
        visual = prefs.bool(forKey: prefix + "visual")
        let duration = prefs.integer(forKey: prefix + "minutes")
        minutes = [1, 2, 5, 10, 15, 30].contains(duration) ? duration : 2
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(configure),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        for name in [
            NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification
        ] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(environmentChanged),
                name: name, object: nil)
        }
        configure()
    }

    @objc private func environmentChanged(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier != alternateApp {
            return
        }
        configure()
    }

    @objc private func configure() {
        timer?.invalidate()
        timer = nil
        reset()
        display = nil
        target = nil
        pointerState = OLEDPolicy.Pointer()
        focus = ""
        guard enabled else {
            paused = false
            return
        }
        let screens = NSScreen.screens
        target = screens.first {
            CGDisplayIsBuiltin($0.displayID) == 0 && CGDisplayIsInMirrorSet($0.displayID) == 0
                && CGHelpers.uuidString(for: $0.displayID) == uuid
        }
        suspended =
            Self.asleep || target == nil || screens.count < 2
            || (alternateApp.map { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
                ?? false)
        guard !suspended else { return }
        if visual && !CGPreflightScreenCaptureAccess() {
            failed = true
            return
        }
        timer = Timer.scheduledTimer(
            timeInterval: 0.15, target: self, selector: #selector(tick),
            userInfo: nil, repeats: true)
        timer?.tolerance = 0.04
    }

    // Prompt only on explicit user actions, never during restore or reconnection.
    func setEnabled(_ value: Bool) {
        enabled = value
        if enabled && visual && failed && !suspended { requestAccess() }
    }

    func setVisual(_ value: Bool) {
        visual = value
        if enabled && visual && failed && !suspended { requestAccess() }
    }

    func requestAccess() {
        if CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() {
            configure()
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func togglePause() {
        paused.toggle()
        pausedUntil = paused ? now() + 1800 : 0
        reset()
    }

    private var baseline = [UInt8]()
    private var target: NSScreen?
    private var display: SCDisplay?
    private var manualPointer: CGPoint?
    private var overlay: NSPanel?
    private var dimmed = false
    private var excluded = [SCWindow]()

    private func advance(_ elapsed: Double) {
        switch OLEDPolicy.stage(idle: elapsed, minutes: minutes) {
        case .black: cover()
        case .dimmed: if overlay == nil { showOverlay(dim: true) }
        case .visible: break
        }
    }

    private var last = ProcessInfo.processInfo.systemUptime
    private var next = 0.0
    private var busy = false
    private var generation = 0
    private var focus = ""
    private var ticks = 0
    private var pointerState = OLEDPolicy.Pointer()

    private func pointerActive(_ point: CGPoint, on screen: NSScreen) -> Bool {
        pointerState.isActive(at: screen.frame.contains(point) ? point : nil, visual: visual)
    }

    private func reset() {
        generation += 1
        overlay?.orderOut(nil)
        overlay = nil
        manualPointer = nil
        dimmed = false
        excluded = []
        baseline = []
        last = now()
        next = 0
        if failed { failed = false }
    }

    // Frontmost normal window is a best-effort focus signal without Accessibility.
    private func focusedWindow(_ screen: NSScreen) -> String {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                as? [[String: Any]]
        else { return "" }
        for w in windows where w["kCGWindowOwnerPID"] as? Int32 == pid && w["kCGWindowLayer"] as? Int == 0 {
            guard let bounds = w["kCGWindowBounds"] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: bounds), rect.width > 50, rect.height > 50
            else { continue }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            return CGDisplayBounds(screen.displayID).contains(center) ? String(describing: w["kCGWindowNumber"]) : ""
        }
        return ""
    }
    @objc private func tick() {
        guard let s = target else { return }
        let t = now()
        if paused {
            if t < pausedUntil { return }
            paused = false
            reset()
            return
        }
        let pointer = NSEvent.mouseLocation
        if let manualPointer, manualPointer != pointer {
            reset()
            return
        }
        if manualPointer == nil && pointerActive(pointer, on: s) {
            if overlay != nil || !baseline.isEmpty || busy { reset() }
            last = t
            return
        }
        ticks += 1
        if ticks % 4 == 0 {
            let f = focusedWindow(s)
            let switched = f != "" && f != focus
            focus = f
            if switched
                || (f != ""
                    && CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < 0.65) {
                reset()
                return
            }
        }
        if overlay != nil && !dimmed { return }
        checkActivity(at: t, screen: s)
    }

    private func checkActivity(at t: Double, screen s: NSScreen) {
        if !visual {
            advance(t - last)
            return
        }
        let stage = OLEDPolicy.stage(idle: t - last, minutes: minutes)
        let due = !failed && !baseline.isEmpty && (stage == .black || (stage == .dimmed && !dimmed))
        guard !busy && (t >= next || due) else { return }
        busy = true
        next = t + 5
        let version = generation
        Task {
            defer { busy = false }
            guard version == generation else { return }
            do {
                if display == nil {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    guard version == generation else { return }
                    display = content.displays.first { $0.displayID == s.displayID }
                }
                guard let display else { throw CocoaError(.fileReadUnknown) }
                // Compare the underlying desktop even while the black panel is fading.
                if dimmed, let panel = overlay, excluded.isEmpty {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    guard version == generation else { return }
                    guard let window = content.windows.first(where: { Int($0.windowID) == panel.windowNumber }) else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    excluded = [window]
                }
                let pixels = try await sample(display, excluding: excluded)
                guard version == generation else { return }
                process(pixels, on: s)
            } catch {
                guard version == generation else { return }
                reset()
                failed = true
                display = nil
                last = now()
                baseline = []
                next = now() + 30
                NSLog("OLED capture unavailable: %@", error.localizedDescription)
            }
        }
    }

    private func process(_ pixels: [UInt8], on s: NSScreen) {
        if pointerActive(NSEvent.mouseLocation, on: s) {
            reset()
            return
        }
        if failed { failed = false }
        if OLEDPolicy.changed(baseline, pixels) {
            if dimmed {
                reset()
                next = now() + 5
            }
            baseline = pixels
            last = now()
        }
        advance(now() - last)
    }

    func cover() {
        guard timer != nil, !paused, let s = target else { return }
        generation += 1
        baseline = []
        excluded = []
        if s.frame.contains(NSEvent.mouseLocation) { manualPointer = NSEvent.mouseLocation }
        focus = focusedWindow(s)
        showOverlay(dim: false)
    }
    private func showOverlay(dim: Bool) {
        guard let s = target else { return }
        dimmed = dim
        if let overlay {
            fade(overlay)
            return
        }
        let panel = OLEDPanel(
            contentRect: s.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        panel.onClick = { [weak self] in self?.reset() }
        panel.backgroundColor = .black
        panel.isOpaque = true
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.level = .screenSaver
        panel.setFrame(s.frame, display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        overlay = panel
        fade(panel)
    }
    private func fade(_ panel: NSPanel) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 1
            panel.animator().alphaValue = dimmed ? 0.7 : 1
        }
    }
    private func sample(_ display: SCDisplay, excluding windows: [SCWindow]) async throws -> [UInt8] {
        let config = SCStreamConfiguration()
        config.width = 160
        config.height = max(1, 160 * display.height / display.width)
        config.showsCursor = false
        let filter = SCContentFilter(display: display, excludingWindows: windows)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        var pixels = [UInt8](repeating: 0, count: config.width * config.height)
        try pixels.withUnsafeMutableBytes { ptr in
            guard
                let ctx = CGContext(
                    data: ptr.baseAddress, width: config.width, height: config.height,
                    bitsPerComponent: 8, bytesPerRow: config.width,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            else { throw CocoaError(.coderInvalidValue) }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: config.width, height: config.height))
        }
        return pixels
    }
}

// Consume the initial click so a hidden control cannot be activated accidentally.
private final class OLEDPanel: NSPanel {
    var onClick: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            onClick?()
        default:
            super.sendEvent(event)
        }
    }
}
