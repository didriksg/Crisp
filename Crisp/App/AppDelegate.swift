import AppKit
import SwiftUI
import CoreGraphics
import ApplicationServices
import Combine
import os.log

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let log = Logger(subsystem: "com.crisp.app", category: "app")
    private var wakeObservers: [NSObjectProtocol] = []
    private var wakeTask: Task<Void, Never>?
    /// Set by didWake only: the True Tone re-assert is for a full wake, where the external is
    /// still training its link when macOS computes True Tone (#131).
    private var fullWakePending = false
    private var screenObserver: NSObjectProtocol?
    private var repositionWorkItem: DispatchWorkItem?
    private var clickMonitor: Any?
    private var clickInterceptor: Any?
    private var trackingMenu: NSMenu?

    // Declared above `displayManager`: DisplayManager() reads persisted keys at init, so this
    // migration must complete first.
    private let _defaultsMigrated = AppDelegate.migrateLegacyDefaultsNamespace()

    let displayManager = DisplayManager()
    private lazy var controlServer = CrispControlServer(displayManager: displayManager)
    private lazy var advancedSettings = AdvancedSettingsWindowController(displayManager: displayManager)
    private var statusItem: NSStatusItem?
    private var bannerLightsStatusItem = false
    private var keepAwakeCancellable: AnyCancellable?
    private var keepAwakeBadge: NSView?
    private var keepAwakeItem: KeepAwakeStatusItem?
    private var panel: MenuPanel?
    /// Never ordered out once warmed (that replays the materialize bloom): hidden is alpha 0 +
    /// click-through, so isVisible stays true.
    private var isPanelShown = false
    private var externalStatePollTask: Task<Void, Never>?

    var onWake: (() -> Void)?

    /// One-time migration of legacy `fd.*` UserDefaults keys into the `crisp.*`
    /// namespace, idempotent via a sentinel flag so existing installs keep their
    /// settings instead of resetting to defaults.
    @discardableResult
    static func migrateLegacyDefaultsNamespace() -> Bool {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "crisp.didMigrateLegacyDefaults") else { return false }
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix("fd.") {
            let newKey = "crisp." + key.dropFirst(3)
            if defaults.object(forKey: newKey) == nil { defaults.set(value, forKey: newKey) }
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: "crisp.didMigrateLegacyDefaults")
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent duplicate launch via an exclusive file lock. Unlike consulting
        // NSWorkspace (whose entries linger during teardown and race with fast
        // relaunches), flock is released by the kernel the moment a process dies.
        let lockPath = NSTemporaryDirectory() + "crisp.lock"
        let lockFD = open(lockPath, O_CREAT | O_RDWR, 0o600)
        if lockFD == -1 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            exit(0)
        }

        do {
            OLEDProtection.restore()
            try controlServer.start()
        } catch {
            Self.log.error("Could not start local control socket: \(error.localizedDescription, privacy: .public)")
        }

        // Route brightness keys to the display under the cursor, but only if
        // Accessibility is already granted: creating the tap surfaces the OS
        // prompt. New users opt in via the Brightness Keys toggle.
        // trustedSinceLaunch also makes the service here, so its launch read is at launch.
        if BrightnessKeyService.shared.trustedSinceLaunch {
            BrightnessKeyService.shared.start()
        } else {
            // AXIsProcessTrusted() can read false right after launch (upgrade zombie, #57): re-check at
            // 1 s and 3 s.
            Self.log.notice("Accessibility not trusted at launch, key tap not started; re-checking at 1 s and 3 s")
            for delay in [1.0, 3.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    if AXIsProcessTrusted() {
                        BrightnessKeyService.shared.start()
                    } else if delay == 3.0 {
                        Self.log.notice("Accessibility still not trusted after 3 s, brightness keys stay off until armed from the panel")
                    }
                }
            }
        }

        // Global shortcuts (presets + Toggle HiDPI, #61); Carbon hotkeys need no Accessibility grant.
        HotkeyService.shared.syncRegistrations()

        // Touch the singleton so auto-brightness polling starts at launch; otherwise
        // it only starts the first time the menu panel is opened (its only other ref).
        _ = AutoBrightnessService.shared
        _ = ResolutionService.shared

        // Deferred so DisplayManager's display list is populated.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            BrightnessBoostService.shared.reapplyAll()
        }

        DisplayColorModeService.shared.restoreAtLaunchIfNeeded(using: displayManager)
        DitherService.shared.reapply()

        // Record every display's mode as screens go down, so wake passes restore only what macOS moved.
        // A display idle timeout posts screensDidSleep with no system sleep.
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            wakeObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated { AppDelegate.prepareForSleep() }
            })
        }

        // screensDidWake counts as much as didWake: an idle timeout resets the transfer table (#82).
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            wakeObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == NSWorkspace.didWakeNotification { self?.fullWakePending = true }
                    VolumeService.shared.screensDidWake()
                    self?.onWake?()
                }
            })
        }

        setupStartupBehavior()
        setupStatusItem()

        // Re-anchor the open panel when screens change: switching the main
        // display re-origins global coordinates, which would otherwise leave
        // the panel floating at a stale position.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isPanelShown, self.panel != nil else { return }
                // A connect/disconnect fires a storm with garbage geometry: debounce and re-anchor once.
                self.repositionWorkItem?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.isPanelShown, let p = self.panel else { return }
                    self.positionPanel(p, preferOrigin: true)
                }
                self.repositionWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
            }
        }

        // A SwiftUI Menu opens an AppKit menu outside the panel: suppress dismissal while any menu tracks.
        NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { [weak self] note in
            // Main-queue post the compiler can't see, so the hop below reads as a race.
            nonisolated(unsafe) let menu = note.object as? NSMenu
            Task { @MainActor in
                PanelOpenGuard.isMenuTracking = true
                self?.trackingMenu = menu
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // Outlast the outside-click monitor's async main-actor hop so it still sees tracking.
                try? await Task.sleep(nanoseconds: 150_000_000)
                PanelOpenGuard.isMenuTracking = false
                self?.trackingMenu = nil
            }
        }

        // Pre-warm hidden so every open shows its settled size. Next run-loop turn, not a timer, so a
        // click can't land mid-warm.
        DispatchQueue.main.async { [weak self] in
            self?.warmPanel()
        }

        _ = UpdateService.shared

    }

    /// Re-syncs what can drift while closed (Night Shift/True Tone, DDC brightness), at the click.
    private func refreshExternalState() {
        CoreBrightnessService.shared.refresh()
        for display in displayManager.displays {
            Task { await BrightnessService.shared.refreshBrightness(for: display) }
        }
    }

    private func pollExternalState() {
        // isVisible is always true (see isPanelShown); alphaValue is the real shown state.
        guard isPanelShown, let p = panel, p.alphaValue > 0 else { return }
        if let last = BrightnessService.shared.lastManualAdjustDate,
           Date().timeIntervalSince(last) < 3 { return }
        CoreBrightnessService.shared.refresh()
        let autoBrightnessOn = AutoBrightnessService.shared.isEnabled
        for display in visibleDisplays() {
            // Skip any display something else is actively driving (#12 follow-up).
            if display.isBuiltin || autoBrightnessOn { continue }
            Task { await BrightnessService.shared.refreshBrightness(for: display) }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        BrightnessKeyService.shared.startIfTrusted()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controlServer.stop()
        for obs in wakeObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        BrightnessKeyService.shared.stop()
        BrightnessBoostService.shared.prepareForTermination()
        MirroredModeService.shared.teardownAll()
        VirtualDisplayService.shared.destroyAll()
    }

    // MARK: - Startup behavior

    private func setupStartupBehavior() {
        onWake = { [weak self] in
            guard let self, self.wakeTask == nil else { return }
            let dm = self.displayManager
            BrightnessService.shared.noteWake(for: dm.displays.map(\.displayID))
            self.wakeTask = Task { @MainActor [weak self] in
                defer {
                    self?.wakeTask = nil
                    self?.fullWakePending = false
                }
                // WindowServer needs 2 s to stabilize after wake.
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                dm.refreshDisplays()
                try? await Task.sleep(nanoseconds: 500_000_000)
                // WindowServer keeps settling after wake: ICC restore and link retraining can clobber a fresh
                // transfer table (#25). Three passes, increasing delays.
                for delay: UInt64 in [0, 4_000_000_000, 8_000_000_000] {
                    try? await Task.sleep(nanoseconds: delay)
                    VolumeService.shared.retryAfterWake(dm.displays)
                    for display in dm.displays {
                        BrightnessService.shared.reapplySoftwareBrightnessIfNeeded(for: display)
                        GammaService.shared.reapplyIfNeeded(for: display)
                        BrightnessService.shared.retryDDCBrightnessIfNeeded(for: display)
                        DisplayColorModeService.shared.restoreAfterWakeIfNeeded(for: display)
                    }
                    DitherService.shared.reapply()
                    // Once per wake, at the first pass that lists an external: toggle True Tone so
                    // macOS recomputes it (#131).
                    if self?.fullWakePending == true, dm.displays.contains(where: { !$0.isBuiltin }) {
                        self?.fullWakePending = false
                        if CoreBrightnessService.shared.reassertTrueTone() {
                            Self.log.notice("True Tone re-asserted after wake with an external display back (issue #131)")
                        }
                    }
                }
                BrightnessBoostService.shared.reapplyAll()
                self?.renewPanelSurface()
            }
        }
    }

    // MARK: - Status item + panel

    private func setupStatusItem() {
        // macOS 27 sizes a menu bar item around its image, and a square item is 11 pt narrower than a
        // native one, which a fixed length can't follow.
        let length = SystemLook.isMacOS27OrLater ? NSStatusItem.variableLength : NSStatusItem.squareLength
        let item = NSStatusBar.system.statusItem(withLength: length)
        item.button?.image = MenuBarIcon.symbol("sparkles.tv", description: "Crisp")
        // Action stays wired for accessibility (AXPress); real clicks are
        // intercepted below and never reach the button.
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        // NSStatusBarButton's click tracking fights a persistent highlight: intercept and swallow clicks
        // so showPanel/closePanel own it. Cmd-clicks pass through. Under an expanded interface session
        // (macOS 27) the system owns the left click and light; a right click asks for one.
        clickInterceptor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self,
                  let button = self.statusItem?.button,
                  event.window === button.window,
                  !event.modifierFlags.contains(.command) else { return event }
            if self.usesStatusItemSession, event.type == .leftMouseDown { return nil }
            self.togglePanel()
            return nil
        }
        statusItem = item
        MenuBarIconVisibility.shared.item = item
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) { item.expandedInterfaceDelegate = self }
        #endif
        DispatchQueue.main.async { [weak item] in
            StatusItemHighlight.makeRoom(for: item?.button)
        }
        if #available(macOS 26.0, *) {
            OSDBannerService.shared.statusItem = item
            OSDBannerService.shared.setHighlight = { [weak self] lit in
                guard let self else { return }
                self.bannerLightsStatusItem = lit
                self.refreshStatusItemLight()
            }
            OSDBannerService.shared.onSlide = { [weak self] displayID, image, fraction in
                guard let display = self?.displayManager.displays.first(where: { $0.displayID == displayID })
                else { return }
                switch image {
                case .volume, .mute:
                    VolumeService.shared.setVolume(fraction * 100, for: display)
                case .brightness, .eject:
                    let target = fraction * display.maxBrightness
                    display.brightness = target
                    Task { await BrightnessService.shared.setBrightness(target, for: display) }
                }
            }
        }

        updateStatusIcon(active: KeepAwakeService.shared.isActive, animated: false)
        // The cup (#266) already says Keep Awake is on, so the dot hides while it shows.
        keepAwakeCancellable = KeepAwakeService.shared.$isActive
            .combineLatest(SettingsService.shared.$showKeepAwakeInMenuBar)
            .sink { [weak self] active, cup in self?.updateStatusIcon(active: active && !cup, animated: true) }
        keepAwakeItem = KeepAwakeStatusItem()
    }

    private func updateStatusIcon(active: Bool, animated: Bool) {
        guard let button = statusItem?.button else { return }
        let badge = keepAwakeBadge ?? makeKeepAwakeBadge(on: button)
        keepAwakeBadge = badge
        let target: CGFloat = active ? 1 : 0
        guard animated else { badge.alphaValue = target; return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            badge.animator().alphaValue = target
        }
    }

    private func makeKeepAwakeBadge(on button: NSStatusBarButton) -> NSView {
        let d: CGFloat = 6
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        dot.layer?.cornerRadius = d / 2
        dot.alphaValue = 0
        dot.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(dot)
        let icon = button.image?.size ?? .zero
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: d),
            dot.heightAnchor.constraint(equalToConstant: d),
            dot.trailingAnchor.constraint(equalTo: button.centerXAnchor, constant: icon.width / 2 + 1),
            dot.bottomAnchor.constraint(equalTo: button.centerYAnchor, constant: icon.height / 2 + 1)
        ])
        return dot
    }

    private var isWarmed = false
    private var hasShownOnce = false

    private let canvas = PanelCanvas()
    private let sectionState = PanelSectionState()
    private var canvasCancellables = Set<AnyCancellable>()
    private var blocksSignature = ""

    private func warmPanel() {
        let p = panel ?? makePanel()
        panel = p
        guard !isWarmed else { return }
        isWarmed = true
        // Static-window architecture (docs/panel-resize.md): the window never
        // resizes mid-animation; the shell inside it animates as pure layer
        // work, with the shadow as a CALayer twin resizing in the same commit.
        let windowW = canvas.width + canvas.sideMargin * 2
        let root = PanelRootView(frame: NSRect(x: 0, y: 0, width: windowW, height: 480))
        let shadow = NSView(frame: .zero)
        let shadowLayer = CALayer()
        shadowLayer.masksToBounds = false
        shadowLayer.borderWidth = 2
        shadowLayer.borderColor = NSColor.black.withAlphaComponent(0.29).cgColor
        shadowLayer.cornerRadius = 17
        // Knockout mask: the glass backdrop never samples the shadow (docs/panel-resize.md, Shadow twin).
        let knockout = CAShapeLayer()
        knockout.fillRule = .evenOdd
        shadowLayer.mask = knockout
        shadow.layer = shadowLayer
        shadow.wantsLayer = true
        // Set through the view API: AppKit syncs shadow to layer only on a display pass
        // (docs/panel-resize.md,
        // Shadow twin).
        let menuShadow = NSShadow()
        menuShadow.shadowColor = NSColor.black.withAlphaComponent(0.21)
        menuShadow.shadowBlurRadius = 8.5
        menuShadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.shadow = menuShadow
        root.addSubview(shadow)

        // Blocks live inside a plain container: as contentView, NSHostingView's sizing fights manual resizes.
        let shell = NSView(frame: NSRect(x: canvas.sideMargin, y: 0, width: canvas.width, height: 400))
        // Clip the whole container to the panel shape: the glass view's
        // square bounds otherwise peek past the rounded corners (double edge).
        shell.wantsLayer = true
        shell.layer?.cornerRadius = 16
        shell.layer?.masksToBounds = true
        // Flights redraw the native rim's white line as this border; the black line is on the twin.
        shell.layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
        // macOS 26 Liquid Glass, the material Control Center panels use. Its
        // materialize bloom plays only once, here during hidden warm-up; the
        // panel never orders out afterwards.
        let backdrop: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: shell.bounds)
            glass.cornerRadius = 16
            backdrop = glass
        } else {
            // Pre-Tahoe: .popover matches native menus and Control Center on macOS 15.
            let material = NSVisualEffectView(frame: shell.bounds)
            material.material = .popover
            material.state = .active
            material.wantsLayer = true
            material.layer?.cornerRadius = 16
            material.layer?.masksToBounds = true
            backdrop = material
        }
        // Oversized canvas glued to the shell top: resizing the shell only moves the glass layer.
        let backdropHeight: CGFloat = 2200
        backdrop.frame = NSRect(x: 0, y: shell.bounds.height - backdropHeight,
                                width: canvas.width, height: backdropHeight)
        backdrop.autoresizingMask = [.minYMargin]
        shell.addSubview(backdrop)
        root.addSubview(shell)
        root.shell = shell
        root.onOutsideClick = { [weak self] in self?.closePanel() }

        p.setFrame(NSRect(x: 0, y: -4000, width: windowW, height: 480), display: false)
        p.contentView = root
        canvas.install(shell: shell, shadow: shadow, panel: p)
        canvas.shadowMask = knockout
        canvas.isShown = { [weak self] in self?.isPanelShown ?? false }
        canvas.setAnchor(topY: -4000, x: 0)
        rebuildBlocksIfNeeded(force: true)
        wireCanvasSubscriptions()

        // Bring the surface on screen invisibly so the bloom and every block's first paint happen unseen.
        p.alphaValue = 0
        p.ignoresMouseEvents = true
        p.orderFrontRegardless()
        canvas.prePaint()
        canvas.parkSpring()
    }

    private func visibleDisplays() -> [DisplayInfo] {
        let active = displayManager.activePanelDisplayID
        return displayManager.displays
            .filter { !VirtualDisplayService.shared.isVirtualDisplay($0.displayID) }
            .sorted {
                if ($0.displayID == active) != ($1.displayID == active) { return $0.displayID == active }
                if $0.isBuiltin != $1.isBuiltin { return $0.isBuiltin }
                let a = CGDisplayBounds($0.displayID), b = CGDisplayBounds($1.displayID)
                return a.minY != b.minY ? a.minY < b.minY : a.minX < b.minX
            }
    }

    private func rebuildBlocksIfNeeded(force: Bool = false) {
        let vis = visibleDisplays()
        // The object too: reused sections must not keep a replaced DisplayInfo.
        let signature = vis.map { "\($0.displayUUID)@\(ObjectIdentifier($0).hashValue)" }.joined(separator: "|")
        guard force || signature != blocksSignature else { return }
        if reorderedSections(vis, from: blocksSignature, to: signature, force: force) { blocksSignature = signature; return }
        blocksSignature = signature

        let dm = displayManager
        let state = sectionState
        let settings = SettingsService.shared
        func block<V: View>(_ id: String, isOpen: @escaping () -> Bool = { true },
                            @ViewBuilder _ content: () -> V) -> PanelBlock {
            PanelBlock(id: id, host: hostPanelBlock(id, content), isOpen: isOpen)
        }

        var blocks: [PanelBlock] = []
        for display in vis {
            let id = display.displayID
            let uuid = display.displayUUID
            let dhead = block("dhead-\(uuid)") {
                DisplayHeaderBlock(display: display, state: state)
            }
            dhead.liveInFlight = true   // display row chevron
            blocks.append(dhead)
            // Each dropdown is its own block: the canvas clips content rendered once at natural height
            // (the 120Hz fix; docs/panel-resize.md). Detail blocks paint their band on the clip layer.
            let modeC = DisplayModeController(display: display, displayManager: dm)
            let profC = DisplayProfileController(display: display)
            let detailOpen = { state.expandedDisplayIDs.contains(id) }
            func detail<V: View>(_ sub: String, isOpen: @escaping () -> Bool,
                                 live: Bool = false,
                                 @ViewBuilder _ content: () -> V) -> PanelBlock {
                detailBlock("\(sub)-\(uuid)", isOpen: isOpen, live: live, content)
            }
            blocks.append(detail("dgroup-picture", isOpen: detailOpen) {
                GroupHeaderBlock(title: "Picture")
            })
            blocks.append(detail("dres-head", isOpen: detailOpen, live: true) {
                ResolutionHeadBlock(controller: modeC, state: state)
            })
            blocks.append(detail("dres-body", isOpen: {
                detailOpen() && state.resolutionOpenIDs.contains(id)
            }) {
                ResolutionSliderBlock(controller: modeC, state: state)
            })
            blocks.append(detail("dres-all", isOpen: {
                detailOpen() && state.resolutionOpenIDs.contains(id)
                    && state.allResolutionsOpenIDs.contains(id)
            }) {
                ResolutionFullListBlock(controller: modeC)
            })
            blocks.append(detail("dref-head", isOpen: detailOpen, live: true) {
                RefreshHeadBlock(controller: modeC, state: state)
            })
            blocks.append(detail("dref-body", isOpen: {
                detailOpen() && state.refreshOpenIDs.contains(id)
            }) {
                RefreshListBlock(controller: modeC)
            })
            blocks += rotationBlocks(display, detailOpen: detailOpen)
            blocks.append(detail("dmode-tail", isOpen: detailOpen) {
                ModeTailBlock(controller: modeC)
            })
            blocks.append(detail("dgroup-color", isOpen: detailOpen) {
                GroupHeaderBlock(title: "Color")
            })
            blocks.append(detail("dprof-head", isOpen: detailOpen, live: true) {
                ProfileHeadBlock(controller: profC, state: state)
            })
            blocks.append(detail("dprof-body", isOpen: {
                detailOpen() && state.profileOpenIDs.contains(id)
            }) {
                ProfileBodyBlock(controller: profC)
            })
            blocks.append(detail("dimg-head", isOpen: detailOpen, live: true) {
                ImageHeadBlock(display: display, state: state)
            })
            blocks.append(detail("dimg-body", isOpen: {
                detailOpen() && state.imageOpenIDs.contains(id)
            }) {
                ImageBodyBlock(display: display, state: state)
            })
            blocks += oledProtectionBlocks(display, detailOpen: detailOpen)
            blocks.append(detail("dmid", isOpen: detailOpen) {
                DetailMiddleBlock(display: display)
            })
            blocks.append(detailBlock("dinput-head-\(uuid)", isOpen: detailOpen, live: true, eager: true) {
                InputHeadBlock(display: display, state: state)
            })
            blocks.append(detail("dinput-body", isOpen: {
                detailOpen() && state.inputOpenIDs.contains(id)
            }) {
                InputBodyBlock(display: display, state: state)
            })
            blocks.append(detail("dtail", isOpen: detailOpen) {
                DetailTailBlock(display: display)
            })
        }
        blocks.append(block("reconnect") { ReconnectDisplaysSection() })
        let visCount = vis.count
        let combinedShown = { settings.showCombinedBrightness && visCount > 1 }
        blocks.append(block("combinedHeader", isOpen: { combinedShown() || CombinedVolumeBlock.isShown(vis) }) { CombinedHeaderBlock() })
        blocks.append(block("combined", isOpen: combinedShown) { CombinedBrightnessView(displays: vis) })
        blocks.append(block("combinedVolume", isOpen: { CombinedVolumeBlock.isShown(vis) }) { CombinedVolumeBlock(displays: vis) })
        if CoreBrightnessService.shared.darkModeAvailable
            || CoreBrightnessService.shared.nightShiftAvailable
            || CoreBrightnessService.shared.trueToneAvailable {
            blocks.append(block("effects") { ScreenEffectsView() })
        }
        blocks.append(block("presets") {
            VStack(alignment: .leading, spacing: 0) {
                SectionDivider()
                SectionHeader(title: "Presets")
                PresetListView()
            }
        })
        let toolshead = block("toolshead") {
            VStack(alignment: .leading, spacing: 0) {
                SectionDivider()
                ExpandableRowStateful(icon: "wrench.and.screwdriver.fill", iconActive: false,
                                      label: "Tools", state: state, key: \.showTools)
            }
        }
        toolshead.liveInFlight = true
        blocks.append(toolshead)
        blocks += keepAwakeBlocks()
        let toolsA = block("toolsA", isOpen: { state.showTools }) {
            VStack(alignment: .leading, spacing: 0) {
                EdgeCrossingRow()
                ExpandableRowStateful(icon: "display.2", iconActive: false,
                                      label: "Virtual Displays", state: state, key: \.showVirtualDisplays)
            }
            .padding(.leading, 8)
        }
        toolsA.liveInFlight = true   // Virtual Displays chevron
        blocks.append(toolsA)
        blocks.append(block("vdrows", isOpen: { state.showTools && state.showVirtualDisplays }) {
            VirtualDisplayView(openManager: { [weak self] in
                self?.closePanel()
                self?.advancedSettings.show(tab: AdvancedSettingsWindowController.virtualDisplaysTab)
            })
                .padding(.leading, 16)
        })
        let toolsB = block("toolsB", isOpen: { [weak dm] in
            state.showTools && (dm?.displays.count ?? 0) > 1
        }) {
            ExpandableRowStateful(icon: "rectangle.3.offgrid", iconActive: false,
                                  label: "Arrange Displays", state: state, key: \.showArrangement)
                .padding(.leading, 8)
        }
        toolsB.liveInFlight = true
        blocks.append(toolsB)
        blocks.append(block("arrangerows", isOpen: { [weak dm] in
            state.showTools && state.showArrangement && (dm?.displays.count ?? 0) > 1
        }) {
            ArrangementView()
                .padding(.leading, 8)
        })
        let settingshead = block("settingshead") {
            ExpandableRowStateful(icon: "gearshape.fill", iconActive: false,
                                  label: "Settings", state: state, key: \.showSettings)
        }
        settingshead.liveInFlight = true
        blocks.append(settingshead)
        blocks.append(block("settingsrows", isOpen: { state.showSettings }) {
            SettingsView(openAdvancedSettings: { [weak self] in self?.openAdvancedSettings() })
            .padding(.leading, 8)
        })
        blocks.append(block("update") { UpdateBlockView() })

        let footer = block("footer") { PanelFooterBlock() }
        canvas.setBlocks(blocks, footer: footer)
        canvas.snapToTargets()
    }

    /// Everything that drives the canvas: section state, combined brightness, display list, and
    /// the deferred Resolution expand after a soft-reconnect.
    private func wireCanvasSubscriptions() {
        sectionState.objectWillChange
            .sink { [weak self] _ in self?.canvas.requestApply() }
            .store(in: &canvasCancellables)
        // Light/dark switch while open: re-tint rim and shadow (the hop lets effectiveAppearance settle).
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.canvas.refreshAppearance() }
        }
        let settings = SettingsService.shared
        for setting in [settings.$showCombinedBrightness, settings.$showCombinedVolume, settings.$showVolumeSliders] {
            setting
                .dropFirst()
                .sink { [weak self] _ in self?.canvas.requestApply() }
                .store(in: &canvasCancellables)
        }
        displayManager.$displays
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newDisplays in
                guard let self else { return }
                let validIDs = Set(newDisplays.map { $0.displayID })
                self.sectionState.retainDisplays(validIDs)
                self.rebuildBlocksIfNeeded()
                self.canvas.requestApply()
            }
            .store(in: &canvasCancellables)
        displayManager.$pendingResolutionExpandUUID
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] uuid in
                // A smooth-scaling reconnect rebuilt this row collapsed: re-expand its detail and Resolution.
                guard let self,
                      let d = self.displayManager.displays.first(where: { $0.displayUUID == uuid })
                else { return }
                self.sectionState.expandedDisplayIDs.insert(d.displayID)
                self.sectionState.resolutionOpenIDs.insert(d.displayID)
                DispatchQueue.main.async { self.displayManager.pendingResolutionExpandUUID = nil }
            }
            .store(in: &canvasCancellables)
        NotificationCenter.default.publisher(for: .crispPanelDidClose)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sectionState.collapseAll() }
            .store(in: &canvasCancellables)
    }

    /// True while the pointer is over Crisp's status item: the click interceptor owns those presses.
    private var isPointerOverStatusItem: Bool {
        StatusItemHighlight.isPointerOver(statusItem?.button, at: PressTap.location)
    }

    /// Lights the menu bar item while the panel or banner is up; in an expanded interface
    /// session the system draws it.
    private func refreshStatusItemLight() {
        // Drawn in the item's window, which may be on another screen after a right click: no light
        // until it moves.
        let itemOnPanelScreen = statusItem?.button?.window?.screen == panel?.screen
        StatusItemHighlight.apply((isPanelShown && !hasStatusItemSession && itemOnPanelScreen) || bannerLightsStatusItem,
                                  to: statusItem?.button)
    }

    /// Display the panel was opened on, by UUID (displayIDs change across a soft-reconnect);
    /// `preferOrigin` re-anchors there once it is back online.
    private var panelOriginDisplayUUID: String?

    private func positionPanel(_ p: MenuPanel, preferOrigin: Bool = false) {
        guard let btnWindow = statusItem?.button?.window else { return }
        let btnFrame = btnWindow.frame
        let btnScreen = btnWindow.screen ?? NSScreen.main
        var screen = btnScreen
        var anchorMidX = btnFrame.midX
        var topY = btnFrame.minY - 1
        // macOS 27's status item window reaches 3 pt past the menu bar: anchor to the bar's
        // bottom edge when there is one.
        if SystemLook.isMacOS27OrLater, let screen = btnScreen,
           screen.frame.maxY - screen.visibleFrame.maxY > 1 {
            topY = screen.visibleFrame.maxY - 1
        }
        // After a reconnect storm prefer the display the panel opened on, or the screen of a press on the
        // item. The menu bar mirrors across displays: mirror the item's offset from the right edge.
        let target = preferOrigin
            ? NSScreen.screens.first { CGHelpers.uuidString(for: $0.displayID) == panelOriginDisplayUUID }
            : Self.pressedScreen
        if let origin = target, let bs = btnScreen, origin != bs {
            screen = origin
            anchorMidX = origin.frame.maxX - (bs.frame.maxX - btnFrame.midX)
            topY = origin.visibleFrame.maxY - 1
        }
        displayManager.activePanelDisplayID = screen?.displayID
        let width = canvas.width
        var x = anchorMidX - width / 2
        if let vis = screen?.visibleFrame {
            x = min(max(x, vis.minX + 8), vis.maxX - width - 8)
        }
        if let vis = screen?.visibleFrame {
            // Cap like the native Wi-Fi panel: ~80% of the drop below the status item, then scroll.
            PanelMetrics.maxContentHeight = max(400, (topY - vis.minY) * 0.8)
        }
        canvas.setAnchor(topY: topY, x: x)
        canvas.snapToTargets()
    }

    private func showPanel() {
        warmPanel()
        guard let p = panel else { return }

        // Refresh drift-prone state at the click: reads run off main and land during the fade-in.
        refreshExternalState()

        positionPanel(p)
        Self.pressedScreen = nil
        relightWhenItemWindowMoves()
        collapseIfOtherScreen()
        canvas.retargetLinkIfNeeded()
        canvas.wakeSpring()
        rebuildBlocksIfNeeded()
        panelOriginDisplayUUID = displayManager.activePanelDisplayID.flatMap { CGHelpers.uuidString(for: $0) }

        // Re-applies appearance-tied rim/shadow before becoming visible: colors
        // are otherwise only refreshed on a flight, so first open or a mode
        // switch would show the wrong rim until an expansion fixed it.
        canvas.refreshAppearance()

        p.ignoresMouseEvents = false
        // First open only: a brief fade hides one-time costs (Liquid Glass bloom, first rasterization).
        let appearDuration: TimeInterval = hasShownOnce ? 0 : 0.12
        hasShownOnce = true
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = appearDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().alphaValue = 1
        }
        p.orderFrontRegardless()
        repairPanelSpaceIfStuck()
        p.takeKey()
        isPanelShown = true
        // The panel has its own brightness and volume sliders, so the OSD stays away.
        BrightnessHUDService.shared.suppressed = true
        // Native items keep the menu bar button lit while their panel is open.
        refreshStatusItemLight()

        // Re-sync views that mirror live external state (e.g. system auto-brightness) on every open:
        // content mounts once, so .onAppear won't re-fire.
        NotificationCenter.default.post(name: .crispPanelDidOpen, object: nil)
        BrightnessKeyService.shared.startIfTrusted()

        VolumeService.shared.panelOpened(visibleDisplays())

        PanelOpenGuard.openedAt = Date()

        if externalStatePollTask == nil {
            externalStatePollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    self?.pollExternalState()
                }
            }
        }

        PressTap.start()
        if clickMonitor == nil {
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.panel != nil else { return }
                    // Not for our admin auth dialog, an in-panel alert or a tracking menu: an outside
                    // click there
                    // cancels the menu, not the panel. Excludes the shadow margins.
                    let visible = self.canvas.visibleScreenFrame()
                    if PanelOpenGuard.isMenuTracking {
                        if !visible.contains(PressTap.location) {
                            self.trackingMenu?.cancelTracking()
                        }
                        return
                    }
                    if PanelOpenGuard.suppressAutoDismiss
                        || PanelOpenGuard.isConfirmationActive { return }
                    // Global monitors fire only for other apps' clicks, but the crossfade's snapshot overlay
                    // intercepts every click: close only when the cursor is outside the panel and item.
                    if visible.contains(PressTap.location) { return }
                    // During a session the menu bar takes the click and leaves ending it to the app (#236).
                    if self.isPointerOverStatusItem, !self.hasStatusItemSession { return }
                    // The item on another screen: the menu bar ends the session and the panel moves there.
                    // Cancelling here made it open and end a new session, so the panel flashed.
                    if self.hasStatusItemSession, self.isPointerOverStatusItemOnOtherScreen { return }
                    self.closePanel()
                }
            }
        }
    }

    private func closePanel(fade: Bool = true) {
        guard let p = panel, isPanelShown else { return }
        isPanelShown = false
        endStatusItemSession()
        BrightnessHUDService.shared.suppressed = false
        refreshStatusItemLight()
        canvas.parkSpring()
        externalStatePollTask?.cancel()
        externalStatePollTask = nil
        // Hide with a quick fade, like native menus; never order out (see
        // isPanelShown comment). Click-through is immediate.
        p.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = fade ? 0.18 : 0
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // Hidden now: collapse tool/nav sections for a fresh next open, unless it reopened during
            // the fade.
            MainActor.assumeIsolated {
                guard let self, !self.isPanelShown else { return }
                NotificationCenter.default.post(name: .crispPanelDidClose, object: nil)
            }
        })
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }
        PressTap.stop()
        p.handBackKey()
    }
}

private extension AppDelegate {
    static func prepareForSleep() {
        VolumeService.shared.screensWillSleep()
        ResolutionService.shared.snapshotModesForSleep()
    }
}

// MARK: - Panel window

extension AppDelegate {
    private func detailBlock<V: View>(_ id: String, isOpen: @escaping () -> Bool, live: Bool,
                                      eager: Bool = false,
                                      @ViewBuilder _ content: () -> V) -> PanelBlock {
        let b = PanelBlock(id: id, host: hostPanelBlock(id, eager: eager) { content().padding(.leading, 4) },
                           isOpen: isOpen)
        b.banded = true
        b.liveInFlight = live
        return b
    }

    /// Keep Awake row and time limits (#274). Built here: rebuildBlocksIfNeeded is at its length cap.
    private func keepAwakeBlocks() -> [PanelBlock] {
        guard !KeepAwakeService.isDisabledByPolicy else { return [] }
        let state = sectionState
        let row = PanelBlock(id: "keepawake", host: hostPanelBlock("keepawake") {
            KeepAwakeRow(state: state).padding(.leading, 8)
        }, isOpen: { state.showTools })
        row.liveInFlight = true   // chevron
        let list = PanelBlock(id: "keepawake-times", host: hostPanelBlock("keepawake-times") {
            KeepAwakeTimesBlock(state: state).padding(.leading, 8)
        }, isOpen: { state.showTools && state.showKeepAwakeTimes })
        return [row, list]
    }

    private func oledProtectionBlocks(_ display: DisplayInfo, detailOpen: @escaping () -> Bool) -> [PanelBlock] {
        guard !display.isBuiltin else { return [] }
        let uuid = display.displayUUID
        return [
            detailBlock("doled-\(uuid)", isOpen: detailOpen, live: true) {
                OLEDProtectionRow(service: OLEDProtection.controller(for: uuid))
            }
        ]
    }

    /// Rotation row head and list (#258). Built here: rebuildBlocksIfNeeded is at its length cap.
    private func rotationBlocks(_ display: DisplayInfo, detailOpen: @escaping () -> Bool) -> [PanelBlock] {
        let id = display.displayID, uuid = display.displayUUID, state = sectionState
        let controller = RotationController(display: display, displayManager: displayManager)
        let listOpen = { detailOpen() && state.rotationOpenIDs.contains(id) }
        return [
            detailBlock("drot-head-\(uuid)", isOpen: detailOpen, live: true) {
                RotationHeadBlock(controller: controller, state: state)
            },
            detailBlock("drot-body-\(uuid)", isOpen: listOpen, live: false) {
                RotationListBlock(controller: controller)
            }
        ]
    }

    /// Content waits in `pending` until first open, unless `eager` (its view works while closed).
    private func hostPanelBlock<V: View>(_ id: String, eager: Bool = false,
                                         @ViewBuilder _ content: () -> V) -> NSView {
        let root = AnyView(
            BlockHost(onHeight: { [weak self] h in self?.canvas.contentChanged(id, height: h) }) {
                content()
            }
            .environmentObject(displayManager)
            // The panel never activates Crisp, so macOS 15 switches drew inactive grey (as the OSD slider).
            .environment(\.controlActiveState, .key)
        )
        let h = CountedHostingView(rootView: eager ? root : AnyView(EmptyView()))
        if !eager { h.pending = root }
        // Blocks near the window's edges get a phantom safe-area inset, misplacing clicks
        // (docs/panel-resize.md,
        // failure map #9).
        h.safeAreaRegions = []
        return h
    }

    private func makePanel() -> MenuPanel {
        let p = MenuPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // Order matters: isFloatingPanel assigns the window level (.floating, 3); setting it after
        // discards it.
        p.isFloatingPanel = true
        p.level = .popUpMenu
        p.hidesOnDeactivate = false
        p.isMovable = false
        p.isOpaque = false
        p.backgroundColor = .clear
        // Shadow is a CALayer twin (docs/panel-resize.md, Shadow twin).
        p.hasShadow = false
        p.animationBehavior = .none
        p.isReleasedWhenClosed = false
        // Must join a full-screen app's Space, or the panel lands invisibly on the desktop Space.
        // Stationary, not transient: Show Desktop swept the closed panel aside (#186).
        p.collectionBehavior = [.stationary, .ignoresCycle, .canJoinAllSpaces, .fullScreenAuxiliary]
        p.delegate = self
        p.onCancel = { [weak self] in self?.closePanel() }
        p.onOpenSettings = { [weak self] in self?.openAdvancedSettings() }
        return p
    }

    func openAdvancedSettings() {
        closePanel()
        DispatchQueue.main.async { [weak self] in
            self?.advancedSettings.show()
        }
    }

    /// After a wake, a panel at alpha 0 can open with no WindowServer surface (invisible, takes clicks)
    /// or a faint one. An order-out and in while hidden renews it; the log says if a surface was there.
    private func renewPanelSurface() {
        guard let p = panel, !isPanelShown else { return }
        let before = Self.windowHasSurface(p)
        p.orderOut(nil)
        // One run-loop turn did not always renew it (#302); the Accessibility hide/show that cures it
        // waits 300 ms between. An open in the gap orders the panel in itself.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.panel === p, !self.isPanelShown else { return }
            p.orderFrontRegardless()
            p.display()
            Self.log.notice("panel surface renewed after wake, surface before: \(before, privacy: .public)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                Self.log.notice("panel surface after renewal: \(Self.windowHasSurface(p), privacy: .public)")
            }
        }
    }

    /// Whether WindowServer can image the window. Through dlsym: the API is deprecated and warnings
    /// are errors; ScreenCaptureKit asks for Screen Recording.
    private static func windowHasSurface(_ window: NSWindow) -> Bool {
        typealias CreateImage = @convention(c)
            (CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption) -> Unmanaged<CGImage>?
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return false }
        let create = unsafeBitCast(sym, to: CreateImage.self)
        let image = create(.null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming])
        image?.release()
        return image != nil
    }
}

extension AppDelegate {
    /// Marks the top section; true when the displays only changed order and the canvas moved the
    /// sections, false leaves the blocks to be rebuilt.
    func reorderedSections(_ vis: [DisplayInfo], from old: String, to new: String, force: Bool) -> Bool {
        sectionState.firstDisplayUUID = vis.first?.displayUUID
        return !force && Set(old.split(separator: "|")) == Set(new.split(separator: "|"))
            && canvas.reorderSections(vis.map(\.displayUUID))
    }
}

// MARK: - NSWindowDelegate

extension AppDelegate {
    func windowDidResignKey(_ notification: Notification) {
        if (notification.object as? MenuPanel) === panel {
            // Not while our admin auth dialog, a tracking menu or an in-panel alert is up: they take key.
            if PanelOpenGuard.suppressAutoDismiss || PanelOpenGuard.isMenuTracking
                || PanelOpenGuard.isConfirmationActive { return }
            // A soft-reconnect just settled: focus steals are noise (real click-aways use the click monitor).
            if Date() < PanelOpenGuard.resignKeyGraceUntil { return }
            // Press on Crisp's own item: its interceptor owns the toggle; closing here would reopen it.
            if isPointerOverStatusItem { return }
            if hasStatusItemSession, isPointerOverStatusItemOnOtherScreen { return }
            // Same crossfade caveat: the snapshot window can steal key mid-click. Test the visible shell
            // (the frame includes shadow margins).
            if canvas.visibleScreenFrame().contains(PressTap.location) { return }
            closePanel()
        }
    }
}

// MARK: - Expanded interface session (#236)

extension AppDelegate {
    @objc private func togglePanel() {
        // A right click starts no session and the item's window may be on another screen: place the panel
        // under the pressed copy, as a left click does.
        if isPanelShown {
            guard let other = pressedOtherScreen else { closePanel(); return }
            Self.pressedScreen = other
            closePanel(fade: false)
            openOnPressedScreen()
        } else {
            let pressed = pressedItemScreen(excluding: nil)
            Self.pressedScreen = pressed
            // The system would light the copy on the item window's screen.
            let elsewhere = pressed != nil && pressed != statusItem?.button?.window?.screen
            if elsewhere || !(usesStatusItemSession && requestStatusItemSession()) { showPanel() }
        }
    }

    var usesStatusItemSession: Bool {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) { return statusItem?.expandedInterfaceDelegate != nil }
        #endif
        return false
    }

    var isPointerOverStatusItemOnOtherScreen: Bool { pressedOtherScreen != nil }

    var pressedOtherScreen: NSScreen? {
        guard let panelScreen = panel?.screen else { return nil }
        return pressedItemScreen(excluding: panelScreen)
    }

    func pressedItemScreen(excluding excluded: NSScreen?) -> NSScreen? {
        guard let itemWindow = statusItem?.button?.window, let itemScreen = itemWindow.screen else { return nil }
        let mouse = PressTap.location
        return NSScreen.screens.first { screen in
            screen != excluded
                && StatusItemMirror.frame(of: itemWindow.frame, on: itemScreen.frame, mirroredTo: screen.frame)
                    .insetBy(dx: -2, dy: -2).contains(mouse)
        }
    }

    /// After a display mode change WindowServer can keep the panel in the previous screen's Space
    /// (WindowSpace). It normally follows within 0.3 s, so Crisp moves it only then: a move at every
    /// open made AeroSpace switch workspaces (docs/ui-notes.md, AppDelegate: panel Space).
    func repairPanelSpaceIfStuck() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.isPanelShown, let p = self.panel,
                  let from = WindowSpace.moveIntoScreenSpace(p) else { return }
            Self.log.info("panel moved into its screen's Space from display \(from, privacy: .public)")
        }
    }

    /// An open on another display starts fresh: a quick reopen would keep the open rows, since a close
    /// resets them only once its fade ends.
    func collapseIfOtherScreen() {
        guard let last = panelOriginDisplayUUID,
              last != displayManager.activePanelDisplayID.flatMap({ CGHelpers.uuidString(for: $0) }) else { return }
        sectionState.collapseAll()
        NotificationCenter.default.post(name: .crispPanelDidClose, object: nil)
    }

    /// The item window moves a few points after a session ends (5 pt measured) and the light is
    /// placed by its frame: draw it again.
    func relightWhenItemWindowMoves() {
        guard Self.itemMoveObserver == nil, let window = statusItem?.button?.window else { return }
        Self.itemMoveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStatusItemLight() }
        }
    }

    static var itemMoveObserver: NSObjectProtocol?

    /// A press on the item on another screen moved the panel there; the menu bar sometimes opens its
    /// own session for that press right after.
    static var otherScreenPressAt: CFTimeInterval?
    /// The screen of that press: the item window moves there, but not always before the panel opens.
    static var pressedScreen: NSScreen?

    /// True when a session begins within 0.3 s of that press: the menu bar's own (15 to 25 ms after
    /// its end), not a new click. The press isn't in CGEventSource's last-event times.
    static func isSamePressAsOtherScreenMove() -> Bool {
        guard let pressed = otherScreenPressAt else { return false }
        otherScreenPressAt = nil
        return CACurrentMediaTime() - pressed < 0.3
    }

    /// Opens the panel under the item on the screen just pressed, without waiting for
    /// the menu bar: it opens its own session for that press only sometimes. The panel
    /// moves there while still invisible and shows a run-loop turn later, or the window
    /// would show the wrong frame it passes through on its way (docs/ui-notes.md).
    func openOnPressedScreen() {
        guard let p = panel, !isPanelShown else { Self.pressedScreen = nil; return }
        relightWhenItemWindowMoves()
        positionPanel(p)
        DispatchQueue.main.async { [weak self] in
            defer { Self.pressedScreen = nil }
            guard let self, !self.isPanelShown else { return }
            self.showPanel()
        }
    }

    var hasStatusItemSession: Bool {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) { return statusItem?.expandedInterfaceSession != nil }
        #endif
        return false
    }

    /// Asks the menu bar for the session a left click starts, so a right click gets the same light.
    /// Private (`_requestExpandedInterfaceSession`, macOS 27); false if the item doesn't answer.
    func requestStatusItemSession() -> Bool {
        let selector = NSSelectorFromString("_requestExpandedInterfaceSession")
        guard let item = statusItem, item.responds(to: selector) else { return false }
        item.perform(selector)
        return true
    }

    /// The panel closed another way (outside click, Escape, hotkey): end the session, or the item stays lit.
    func endStatusItemSession() {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) { statusItem?.expandedInterfaceSession?.cancel() }
        #endif
    }
}

#if compiler(>=6.4)
/// macOS 27's path for an item that shows a window: the system lights and tracks it like a menu,
/// so nothing covers the item (that window took the overflow control's clicks, #236).
/// See docs/ui-notes.md (AppDelegate: expanded interface session).
@available(macOS 27.0, *)
extension AppDelegate: @MainActor NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        // The menu bar's own session for the press that moved the panel: keep it open,
        // and let the system's light replace Crisp's own.
        if Self.isSamePressAsOtherScreenMove(), isPanelShown {
            DispatchQueue.main.async { self.refreshStatusItemLight() }
            return
        }
        // Opened by a hotkey or a right click, the panel is up without a session;
        // a left click then closes it, as it always has.
        if isPanelShown {
            closePanel()
        } else {
            showPanel()
        }
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        guard isPanelShown else { return }
        Self.pressedScreen = pressedOtherScreen
        let moveToPressedScreen = Self.pressedScreen != nil
        closePanel(fade: !moveToPressedScreen)
        if moveToPressedScreen {
            Self.otherScreenPressAt = CACurrentMediaTime()
            DispatchQueue.main.async { self.openOnPressedScreen() }
        }
    }
}
#endif
