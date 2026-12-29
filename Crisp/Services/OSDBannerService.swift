import AppKit
import SwiftUI
import CoreImage

/// Crisp's own OSD capsule on macOS 26 (#76); 14 and 15 use OSDUIHelper (BrightnessHUDService). One panel
/// per screen, never ordered out (alpha 0 when hidden): showing it again replays the materialize bloom.
@available(macOS 26.0, *)
@MainActor
final class OSDBannerService {
    static let shared = OSDBannerService()
    private init() {}

    /// Capsule geometry at rest, fitted to the native capsule on 26.5.1; macOS 27 moves the trailing inset
    /// from 10 to 17, and 27.2's is only bounded (9.5 or less).
    /// Measured: see docs/osd-notes.md (Capsule geometry, macOS 27.2 capsule shape and content).
    static var trailingInset: CGFloat { drawsSegmentedCapsule ? 9.5 : drawsMacOS27Capsule ? 17 : 10 }
    static let topInset: CGFloat = 10
    static var cornerRadius: CGFloat { drawsSegmentedCapsule ? OSDBannerView.size.height / 2 : 20 }
    /// The capsule's tone: one grey fitted to the system HUD; lighter on macOS 27.
    /// Measured: see docs/osd-notes.md (Capsule tone).
    static var scrimColor: NSColor {
        drawsMacOS27Capsule ? NSColor(white: 0.386, alpha: 0.325)
                            : NSColor(white: 0.355, alpha: 0.343)
    }
    /// Saturates the backdrop back up, or a coloured window under the scrim reads duller than behind the HUD.
    /// Measured: see docs/osd-notes.md (Backdrop saturation).
    static let backdropSaturation = 1.26 / (1 - 0.343)

    /// Reduce Transparency: values fitted to the system HUD under that setting.
    /// Measured: see docs/osd-notes.md (Reduce transparency).
    static let reducedScrimColor = NSColor(white: 0.135, alpha: 0.753)
    static let reducedSaturation = 1.65
    static let reducedBlurRadius: CGFloat = 20
    static func reducedBadgeDisc(dark: Bool) -> NSColor {
        NSColor(white: dark ? 0.078 : 0.949, alpha: 1)
    }
    static func reducedBadgeInk(dark: Bool) -> NSColor {
        NSColor(white: dark ? 0.584 : 0.478, alpha: 1)
    }
    static var reduceTransparency: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }
    /// Backdrop blur: sampled at reduced resolution, heavier on macOS 27.
    /// Measured: see docs/osd-notes.md (Backdrop blur radius).
    static let backdropScale = 0.5
    static var backdropBlurRadius: Double { drawsMacOS27Capsule ? 2.0 : 1.0 }
    /// True from macOS 27 on, where the system redrew the capsule: softer
    /// backdrop, and a rim that follows the edge instead of a flat white ring.
    static let drawsMacOS27Capsule = SystemLook.isMacOS27OrLater
    /// macOS 27.2: one glyph, a 16-segment bar, no label or close badge, taller full capsule.
    static let drawsSegmentedCapsule = SystemLook.isMacOS27Point2OrLater
    /// Fill slide on a level change of a banner already up (docs/osd-notes.md, macOS 27.2 timing).
    static let segmentedFillSlide: TimeInterval = 0.13
    static let rimWidth: CGFloat = 1.15
    /// Additive white line on the top and bottom edge only, with a short inner glow.
    /// Measured: see docs/osd-notes.md (Rim colour and glow).
    static let rimEdgeColor = NSColor(white: 1, alpha: 0.27)
    static let rimGlowColor = NSColor(white: 1, alpha: 0.15)
    static let rimGlowShare = 0.10
    static let rimEdgeShare = 0.06
    /// Edge bend of the backdrop, fitted to the HUD.
    /// Measured: see docs/osd-notes.md (Refraction amount and height).
    static let refractionAmount = -80.0
    static let refractionHeight = 20.0
    /// The window level OSDUIHelper and Control Center draw their capsule at.
    static let windowLevel = NSWindow.Level(rawValue: 2005)
    /// Timings and curves fitted frame by frame to the system HUD; macOS 27 is slower. Change by measuring.
    /// Measured: see docs/osd-notes.md (Entry, hold and exit timings).
    static var visibleDuration: TimeInterval { drawsMacOS27Capsule ? 0.98 : 1.0 }
    static var fadeInDuration: TimeInterval { drawsMacOS27Capsule ? 0.68 : 0.55 }
    static let fadeInCurve = CAMediaTimingFunction(controlPoints: 0.4, 0.05, 0.2, 0.9)
    static var growDuration: TimeInterval { drawsMacOS27Capsule ? glassGrowInDuration : 0.35 }
    static let fadeOutDuration: TimeInterval = 0.54
    static let fadeOutCurve = CAMediaTimingFunction(controlPoints: 0.2, 0.65, 0.35, 1)
    static let exitShrinkDuration: TimeInterval = 0.45
    static let exitShrinkCurve = CAMediaTimingFunction(controlPoints: 0.2, 0.4, 0.3, 1)
    static var entryInset: CGSize { drawsMacOS27Capsule ? CGSize(width: 38, height: 8) : CGSize(width: 11, height: 2) }
    static let exitInset = CGSize(width: 14, height: 3)
    static let hiddenLift: CGFloat = 5.5

    private var panels: [CGDirectDisplayID: OSDBannerPanel] = [:]
    private var builtReduced = OSDBannerService.reduceTransparency

    /// Crisp's menu bar item, set by AppDelegate; the banner hangs under it, as the system does.
    weak var statusItem: NSStatusItem?

    /// Lights the item while the banner is up, as the system does for Sound (AppDelegate; an open panel
    /// holds the same highlight).
    var setHighlight: ((Bool) -> Void)?

    var onSlide: ((CGDirectDisplayID, OSDImage, Double) -> Void)?

    private var unlightWork: DispatchWorkItem?

    /// `level` is 0...100: a percent of the extended maximum for brightness, the DDC value for volume.
    func show(level: Double, image: OSDImage, on screen: NSScreen) {
        guard let displayID = Self.displayID(of: screen) else { return }
        let panel = panel(for: displayID)
        panel.model.title = screen.localizedName
        panel.model.detail = nil
        let newLevel = max(0, min(1, level / 100))
        if Self.drawsSegmentedCapsule {
            let wasUp = panel.alphaValue > 0 && !panel.exiting
            let old = panel.model.image.segmentedKind, oldLevel = panel.model.level
            let new = image.segmentedKind
            panel.model.image = image
            if OSDSegmentedLevel.slides(wasUp: wasUp, from: old, to: new) {
                withAnimation(.easeInOut(duration: Self.segmentedFillSlide)) { panel.model.level = newLevel }
            } else {
                panel.model.level = newLevel
            }
            if OSDSegmentedLevel.bounces(wasUp: wasUp, from: old, oldLevel, to: new, newLevel) {
                panel.model.bounce += 1
            }
        } else {
            panel.model.image = image
            panel.model.level = newLevel
        }
        panel.model.slide = { [weak self] fraction in self?.onSlide?(displayID, image, fraction) }
        panel.model.dismiss = { [weak panel] in panel?.dismiss() }
        panel.reveal(at: Self.frame(on: screen, centredOn: anchorMidX(on: screen)))
        light()
    }

    /// Shows a banner with words and no track on `screen`: `title` in bold
    /// over `detail`. Same place and timing as the level banner (#369).
    func show(title: String, detail: String, symbol: String, on screen: NSScreen) {
        guard let displayID = Self.displayID(of: screen) else { return }
        let panel = panel(for: displayID)
        panel.model.title = title
        panel.model.textSymbol = symbol
        panel.model.detail = detail
        panel.model.slide = nil
        panel.model.dismiss = { [weak panel] in panel?.dismiss() }
        panel.reveal(at: Self.frame(on: screen, centredOn: anchorMidX(on: screen)))
        light()
    }

    private func panel(for displayID: CGDirectDisplayID) -> OSDBannerPanel {
        prunePanels()
        dropPanelsIfTransparencyChanged()
        if let existing = panels[displayID] { return existing }
        let panel = makePanel()
        panels[displayID] = panel
        return panel
    }

    /// Centred on Crisp's menu bar item below the menu bar (visibleFrame), within `trailingInset` of the
    /// side edges; top right with no item.
    /// Measured: see docs/osd-notes.md (Capsule geometry).
    static func frame(on screen: NSScreen, centredOn midX: CGFloat?) -> NSRect {
        let width = OSDBannerView.size.width
        let corner = screen.frame.maxX - trailingInset - width
        var x = corner
        if showsFullScreenWindow(screen) {
            x = screen.frame.midX - width / 2
        } else if let midX {
            x = min(max(midX - width / 2, screen.frame.minX + trailingInset), corner)
        }
        return NSRect(x: x,
                      y: screen.visibleFrame.maxY - topInset - OSDBannerView.size.height,
                      width: width, height: OSDBannerView.size.height)
            .insetBy(dx: -windowMargin, dy: -windowMargin)
    }

    private static var fullScreenCache: [CGDirectDisplayID: (value: Bool, at: Date)] = [:]
    private static let fullScreenCacheLife: TimeInterval = 0.5

    /// Whether `screen` shows a full-screen space (the system then centres its capsule). Only an app with a
    /// Dock tile counts, or a borderless overlay misdetects. Cached: the window list is a WindowServer
    /// round trip.
    /// Measured: see docs/osd-notes.md (Full-screen detection).
    private static func showsFullScreenWindow(_ screen: NSScreen) -> Bool {
        guard let displayID = displayID(of: screen) else { return false }
        if let hit = fullScreenCache[displayID],
           Date().timeIntervalSince(hit.at) < fullScreenCacheLife {
            return hit.value
        }
        let bounds = CGDisplayBounds(displayID)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [[String: Any]] ?? []
        let covered = windows.contains { window in
            guard window[kCGWindowLayer as String] as? Int == 0,
                  let frame = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = frame["X"], let y = frame["Y"],
                  let width = frame["Width"], let height = frame["Height"] else { return false }
            guard abs(x - bounds.minX) < 2, abs(y - bounds.minY) < 2,
                  abs(width - bounds.width) < 2, abs(height - bounds.height) < 2,
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t else { return false }
            return NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
        }
        fullScreenCache[displayID] = (covered, Date())
        return covered
    }

    /// Where Crisp's menu bar item sits on `screen`, or nil with nothing to hang under. The offset from the
    /// right edge holds across screens (AppDelegate.positionPanel mirrors it).
    private func anchorMidX(on screen: NSScreen) -> CGFloat? {
        guard let window = statusItem?.button?.window,
              let itemScreen = window.screen,
              window.frame.maxY >= itemScreen.frame.maxY - 1 else { return nil }
        return screen.frame.maxX - (itemScreen.frame.maxX - window.frame.midX)
    }

    /// Lights the item while the banner holds and dims it as the banner starts to leave, as the system
    /// does. One timer for all screens.
    /// Measured: see docs/osd-notes.md (Menu bar item light).
    private func light() {
        unlightWork?.cancel()
        setHighlight?(true)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !self.panels.values.contains(where: { $0.model.hovering }) else { return }
            self.setHighlight?(false)
        }
        unlightWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.visibleDuration, execute: work)
    }

    func hoverChanged(_ hovering: Bool) {
        if hovering {
            unlightWork?.cancel()
            setHighlight?(true)
        } else {
            light()
        }
    }

    func dismissed(_ panel: OSDBannerPanel) {
        guard !panels.values.contains(where: { $0 !== panel && $0.alphaValue > 0 && !$0.exiting })
        else { return }
        unlightWork?.cancel()
        setHighlight?(false)
    }

    /// Takes every banner away at once. Called by BrightnessHUDService.suppressed
    /// when Crisp's own panel opens, since a banner already up would float above it.
    func hideVisible() {
        for panel in panels.values where panel.alphaValue > 0 {
            panel.dismiss()
        }
    }

    /// CABackdropLayer is looked up by name (private, so any step may fail). Without it the banner falls
    /// back to the scrim alone: right tone, sharp backdrop.
    /// Measured: see docs/osd-notes.md (Backdrop layer).
    private static func makeBackdrop(frame: NSRect) -> CALayer? {
        guard let tone = makeToneFilters() else { return nil }
        let blur = reduceTransparency ? reducedBlurRadius : backdropBlurRadius
        return makeBackdrop(frame: frame, blur: blur, tone: tone, refract: true)
    }

    private static func makeGlassView(frame: NSRect) -> NSGlassEffectView? {
        guard NSGlassEffectView.instancesRespond(to: NSSelectorFromString("set_variant:")) else { return nil }
        let glass = drawsSegmentedCapsule ? OSDCapsuleGlassView(frame: frame) : NSGlassEffectView(frame: frame)
        glass.cornerRadius = cornerRadius
        glass.setValue(glassVariant, forKey: "_variant")
        glass.appearance = NSAppearance(named: .darkAqua)
        glass.autoresizingMask = [.width, .height]
        return glass
    }

    private static func makeBackdrop(frame: NSRect, blur: CGFloat,
                                     tone: [NSObject], refract: Bool) -> CALayer? {
        guard let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type
        else { return nil }
        let backdrop = backdropClass.init()
        backdrop.frame = frame
        // Also private; each set only where it exists. Without windowServerAware the sample goes stale
        // (docs/osd-notes.md, Backdrop layer).
        if backdrop.value(forKey: "scale") != nil {
            backdrop.setValue(backdropScale, forKey: "scale")
        }
        if backdrop.value(forKey: "windowServerAware") != nil {
            backdrop.setValue(true, forKey: "windowServerAware")
        }
        var filters: [Any] = []
        if let blurFilter = makeFilter("gaussianBlur") {
            blurFilter.setValue(blur, forKey: "inputRadius")
            // Or the blur pulls in the transparent outside and thins the edge.
            blurFilter.setValue(true, forKey: "inputNormalizeEdges")
            filters.append(blurFilter)
        }
        filters.append(contentsOf: tone)
        if refract, let refraction = makeRefraction(on: backdrop, frame: frame) {
            filters.append(refraction)
        }
        backdrop.filters = filters
        return backdrop
    }

    /// The badge's tone line: it samples the desktop like the capsule, fitted per appearance since the
    /// badge follows light/dark independently.
    /// Not matched near the far end of an appearance, where the system swaps look at no fixed threshold.
    /// Measured: see docs/osd-notes.md (Badge tone).
    private static func badgeTone(dark: Bool) -> (multiply: Double, add: Double) {
        dark ? (multiply: 0.636, add: 0.012) : (multiply: 0.562, add: 0.539)
    }
    /// Heavier than the capsule's blur (docs/osd-notes.md, Badge tone).
    private static let badgeBlurRadius: CGFloat = 8
    private static func makeBadgeBackdrop(frame: NSRect, dark: Bool) -> CALayer? {
        guard let multiply = makeFilter("multiplyColor"),
              let add = makeFilter("colorAdd") else { return nil }
        let tone = badgeTone(dark: dark)
        multiply.setValue(NSColor(white: tone.multiply, alpha: 1).cgColor, forKey: "inputColor")
        add.setValue(NSColor(white: tone.add, alpha: 1).cgColor, forKey: "inputColor")
        return makeBackdrop(frame: frame, blur: badgeBlurRadius,
                            tone: [multiply, add], refract: false)
    }

    /// Order matters: multiply before saturate, or saturating a strong colour first clips it past black in
    /// one channel.
    private static func makeToneFilters() -> [NSObject]? {
        guard let multiply = makeFilter("multiplyColor"),
              let add = makeFilter("colorAdd"),
              let saturate = makeFilter("colorSaturate") else { return nil }
        let scrim = reduceTransparency ? reducedScrimColor : scrimColor
        let alpha = scrim.alphaComponent
        multiply.setValue(NSColor(white: 1 - alpha, alpha: 1).cgColor, forKey: "inputColor")
        add.setValue(NSColor(white: alpha * scrim.whiteComponent, alpha: 1).cgColor, forKey: "inputColor")
        saturate.setValue(reduceTransparency ? reducedSaturation : backdropSaturation,
                          forKey: "inputAmount")
        return [multiply, add, saturate]
    }

    /// Every fallback depends on this returning nil for a filter the system lacks. The selector is checked
    /// first (performing a missing one crashes), then the name against the system's list (filterWithName:
    /// returns an inert object for any name).
    private static func makeFilter(_ name: String) -> NSObject? {
        guard let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
              filterClass.responds(to: NSSelectorFromString("filterWithName:")),
              filterTypes.contains(name)
        else { return nil }
        return filterClass.perform(NSSelectorFromString("filterWithName:"), with: name)?
            .takeUnretainedValue() as? NSObject
    }

    private static let filterTypes: Set<String> = {
        guard let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
              filterClass.responds(to: NSSelectorFromString("filterTypes")),
              let names = filterClass.perform(NSSelectorFromString("filterTypes"))?
                .takeUnretainedValue() as? [String]
        else { return [] }
        return Set(names)
    }()

    /// Bends the backdrop into the capsule's edge; on a pattern it is the last thing that tells the capsule
    /// from the HUD. The system's glass filter reads its bend shape from a distance-field sublayer.
    /// Every class and key is private; if one is missing the banner keeps the blur and no bend.
    private static func makeRefraction(on backdrop: CALayer, frame: NSRect) -> NSObject? {
        guard let sdfClass = NSClassFromString("CASDFLayer") as? CALayer.Type,
              let elementClass = NSClassFromString("CASDFElementLayer") as? CALayer.Type,
              let effectClass = NSClassFromString("CASDFOutputEffect") as? NSObject.Type,
              let filter = makeFilter("glassBackground") else { return nil }
        let shapeName = "@0"
        let shape = sdfClass.init()
        shape.name = shapeName
        shape.frame = frame
        shape.setValue(effectClass.init(), forKey: "effect")
        let element = elementClass.init()
        element.frame = frame
        element.cornerRadius = cornerRadius
        element.cornerCurve = .continuous
        // The element hangs off a plain layer as in the system's tree; directly off the shape layer it is
        // not picked up.
        let holder = CALayer()
        holder.addSublayer(element)
        shape.addSublayer(holder)
        backdrop.addSublayer(shape)
        filter.setValue(shapeName, forKey: "inputSourceSublayerName")
        // This filter's own blur is heavy by default; the gaussian above is the fitted one
        // (docs/osd-notes.md, Refraction amount and height), so this is off.
        filter.setValue(0.0, forKey: "inputBlurRadius")
        filter.setValue(1.0, forKey: "inputRefractionOpacity")
        filter.setValue(refractionAmount, forKey: "inputInnerRefractionAmount")
        filter.setValue(refractionHeight, forKey: "inputInnerRefractionHeight")
        filter.setValue(0.0, forKey: "inputOuterRefractionAmount")
        filter.setValue(0.0, forKey: "inputOuterRefractionHeight")
        filter.setValue(-1.0, forKey: "inputRefractionDistance0")
        filter.setValue(0.0, forKey: "inputRefractionDistance1")
        filter.setValue(0.0, forKey: "inputFaceOpacity")
        return filter
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.displayIDIfKnown
    }

    /// Filters are baked in when the layers are made, so panels are rebuilt on the first banner after
    /// Reduce Transparency changes.
    private func dropPanelsIfTransparencyChanged() {
        guard builtReduced != Self.reduceTransparency else { return }
        builtReduced = Self.reduceTransparency
        for (id, panel) in panels {
            panel.close()
            panels[id] = nil
        }
    }

    private func prunePanels() {
        let live = Set(NSScreen.screens.compactMap(Self.displayID(of:)))
        for (id, panel) in panels where !live.contains(id) {
            panel.close()
            panels[id] = nil
        }
    }

    /// Reach of the window past the capsule on every side, for the close badge and its shadow.
    /// Measured: see docs/osd-notes.md (Window margin and badge).
    static let windowMargin: CGFloat = 30

    private static var windowSize: CGSize {
        CGSize(width: OSDBannerView.size.width + 2 * Self.windowMargin,
               height: OSDBannerView.size.height + 2 * Self.windowMargin)
    }

    private static func capsuleRect(in root: NSView) -> NSRect {
        root.bounds.insetBy(dx: Self.windowMargin, dy: Self.windowMargin)
    }

    /// Measured: see docs/osd-notes.md (Window margin and badge).
    private static func badgeRect(in root: NSView) -> NSRect {
        let capsule = capsuleRect(in: root)
        return NSRect(x: capsule.minX + OSDBadgeView.centreInset - OSDBadgeView.size / 2,
                      y: capsule.maxY - OSDBadgeView.centreInset - OSDBadgeView.size / 2,
                      width: OSDBadgeView.size, height: OSDBadgeView.size)
    }

    private func makePanel() -> OSDBannerPanel {
        let p = OSDBannerPanel(
            contentRect: NSRect(origin: .zero, size: Self.windowSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Set the level explicitly, never isFloatingPanel: that setter resets it to floating (3), under the
        // menu bar.
        p.level = Self.windowLevel
        p.hidesOnDeactivate = false
        p.isMovable = false
        p.isOpaque = false
        p.backgroundColor = .clear
        // The masked capsule carries the shape: its edge matched the native one within two pixels without a
        // WindowServer shadow.
        p.hasShadow = false
        p.animationBehavior = .none
        p.isReleasedWhenClosed = false
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.transient, .ignoresCycle, .canJoinAllSpaces, .fullScreenAuxiliary]
        p.alphaValue = 0

        let root = BannerRootView(frame: NSRect(origin: .zero, size: Self.windowSize))
        root.wantsLayer = true

        // The capsule is the backdrop, softened and toned, in a layer masked to the capsule shape; the
        // content above keeps its own tone.
        let clip = Self.drawsSegmentedCapsule ? OSDCapsuleClipView(frame: Self.capsuleRect(in: root))
                                              : NSView(frame: Self.capsuleRect(in: root))
        clip.wantsLayer = true
        clip.layer?.cornerRadius = Self.cornerRadius
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        clip.autoresizingMask = [.width, .height]
        let glassView = Self.drawsMacOS27Capsule && !Self.reduceTransparency
            ? Self.makeGlassView(frame: clip.frame) : nil
        if glassView != nil {
            // The system glass is the whole capsule, see glassVariant.
        } else if let backdrop = Self.makeBackdrop(frame: clip.bounds) {
            clip.layer?.addSublayer(backdrop)
            p.backdrop = backdrop
        } else {
            let scrim = CALayer()
            scrim.frame = clip.bounds
            scrim.backgroundColor = (Self.reduceTransparency ? Self.reducedScrimColor
                                                              : Self.scrimColor).cgColor
            clip.layer?.addSublayer(scrim)
        }
        root.addSubview(glassView ?? clip)

        let hosting = NSHostingView(rootView: OSDBannerView(model: p.model))
        // Colours are explicit except the held knob's glass, which needs the light appearance (dark glass
        // over the capsule's tone is invisible).
        // Set here, not on the panel: a panel appearance would also tint the grey.
        hosting.appearance = NSAppearance(named: .darkAqua)
        hosting.sizingOptions = []
        hosting.frame = Self.capsuleRect(in: root)
        hosting.autoresizingMask = [.width, .height]
        root.addSubview(hosting)

        // Read here, not with SwiftUI's onHover (it wants a key window; this panel is key only once the
        // pointer is on it). hitTest returns nil so clicks reach the track and badge.
        // Three points wider so the corner-hanging badge stays inside.
        let hover = BannerHoverView(frame: Self.capsuleRect(in: root).insetBy(dx: -3, dy: -3))
        hover.autoresizingMask = [.width, .height]
        hover.onHover = { [weak p] inside in p?.setHovering(inside) }
        root.addSubview(hover)

        // Drawn here, not in SwiftUI: it samples the desktop like the system's, which no fill can, and
        // hangs over the capsule's corner (windowMargin). 27.2 has no badge.
        if !Self.drawsSegmentedCapsule {
            let badge = OSDBadgeView(frame: Self.badgeRect(in: root))
            badge.alphaValue = 0
            badge.onClick = { [weak p] in p?.dismiss() }
            badge.retone = { [weak badge, weak p] dark in
                guard let badge else { return }
                p?.badgeBackdrop?.removeFromSuperlayer()
                p?.badgeBackdrop = nil
                if Self.reduceTransparency {
                    badge.disc.backgroundColor = Self.reducedBadgeDisc(dark: dark).cgColor
                } else if let sample = Self.makeBadgeBackdrop(frame: badge.bounds, dark: dark) {
                    badge.disc.backgroundColor = nil
                    badge.disc.addSublayer(sample)
                    p?.badgeBackdrop = sample
                } else {
                    badge.disc.backgroundColor = NSColor.white.withAlphaComponent(0.65).cgColor
                }
            }
            badge.addGlyph()
            root.addSubview(badge)
            p.badge = badge
        }

        // Rim, one point, over the capsule and content. macOS 27 redrew it (bright on straight edges, dark
        // at the ends), so OSDBevelView draws it there; the flat white is the 26.5.1 fit.
        // Measured: see docs/osd-notes.md (Rim colour and glow).
        let bevel: NSView
        if Self.drawsMacOS27Capsule {
            bevel = OSDBevelView(frame: Self.capsuleRect(in: root))
        } else {
            bevel = NSView(frame: Self.capsuleRect(in: root))
            bevel.wantsLayer = true
            bevel.layer?.cornerRadius = Self.cornerRadius
            bevel.layer?.cornerCurve = .continuous
            bevel.layer?.borderWidth = 1
            bevel.layer?.borderColor = NSColor.white.withAlphaComponent(0.36).cgColor
        }
        bevel.autoresizingMask = [.width, .height]
        root.addSubview(bevel, positioned: .below, relativeTo: hosting)

        // The rim is not faded with the content (the system's is there from frame one); on exit it goes
        // with the glass.
        if let glassView, let content = hosting.layer,
           let rim = (bevel as? OSDBevelView)?.rings ?? bevel.layer {
            content.opacity = 0
            glassView.alphaValue = 0
            // 27.2's glow comes in late with the ring, else it reads opaque (docs/osd-notes.md, macOS 27.2
            // timing).
            let glow = Self.drawsSegmentedCapsule ? (bevel as? OSDBevelView)?.inner : nil
            p.glass = OSDGlass(view: glassView, faded: [content], rims: [rim] + [glow].compactMap { $0 }, bevel: bevel)
        }

        p.contentView = root
        return p
    }
}

/// The system glass view tuned to the HUD (glassInputs) plus the layers that fade with it.
@available(macOS 26.0, *)
@MainActor
struct OSDGlass {
    let view: NSGlassEffectView
    let faded: [CALayer]
    /// The rim's rings, ramped on entry; the glow stays up except on 27.2 (OSDBevelView.rings).
    let rims: [CALayer]
    let bevel: NSView

    /// The layer carrying the view's glass filter, tuned as it is set. The view rewrites its filter on
    /// every size change, after any layout hook, so a tuning applied from outside is lost on alternate
    /// frames (the glass flashed); this tunes at write time. Nil without the filter.
    func tunedBackdrop() -> CALayer? {
        view.layoutSubtreeIfNeeded()
        guard let layer = Self.backdrop(in: view.layer),
              let tunedClass = Self.tunedClass(for: type(of: layer)) else { return nil }
        if layer.value(forKey: Self.targetsKey) == nil {
            layer.setValue([
                "inputBlurRadius": OSDBannerService.glassBlur.closed,
                "inputInnerRefractionAmount": OSDBannerService.glassBend.closed,
                "inputFaceOpacity": OSDBannerService.glassTint.closed,
                "inputInnerRefractionHeight": OSDBannerService.glassRefractionHeight.closed,
                "inputKeyFillHighlightAmount": OSDBannerService.glassHighlight.closed,
                "backdropScale": OSDBannerService.glassBackdropScale
            ], forKey: Self.targetsKey)
        }
        if !layer.isKind(of: tunedClass) { object_setClass(layer, tunedClass) }
        layer.filters = layer.filters
        return layer
    }

    /// Steps each input along its curve: the window server runs no Core Animation animation on this filter.
    func ramp(_ layer: CALayer, _ legs: [OSDGlassRamp.Leg]) {
        Self.ramps.object(forKey: layer)?.stop()
        let ramp = OSDGlassRamp(layer: layer, legs: legs,
                                from: layer.value(forKey: Self.targetsKey) as? [String: Double] ?? [:])
        Self.ramps.setObject(ramp, forKey: layer)
        ramp.start()
    }

    /// Weak both ways: a running ramp is kept by its timer, and a finished one lets go of its layer.
    private static let ramps = NSMapTable<CALayer, OSDGlassRamp>.weakToWeakObjects()

    static let filterName = "glassBackground"
    fileprivate nonisolated static let targetsKey = "crispGlassTargets"

    /// setFilters: passes on a tuned copy of the filter; a change in place never reaches the window server.
    private static func tunedClass(for base: AnyClass) -> AnyClass? {
        let name = "CrispTuned" + NSStringFromClass(base)
        if let existing = NSClassFromString(name) { return existing }
        if NSStringFromClass(base).hasPrefix("CrispTuned") { return base }
        guard let tuned = objc_allocateClassPair(base, name, 0) else { return nil }
        let selector = NSSelectorFromString("setFilters:")
        typealias SetFilters = @convention(c) (AnyObject, Selector, NSArray?) -> Void
        let inherited = unsafeBitCast(class_getMethodImplementation(base, selector), to: SetFilters.self)
        let setFilters: @convention(block) (CALayer, NSArray?) -> Void = { layer, filters in
            let targets = layer.value(forKey: targetsKey) as? [String: Double] ?? [:]
            let scale = targets["backdropScale"] ?? OSDBannerService.glassBackdropScale
            if layer.value(forKey: "scale") as? Double != scale {
                layer.setValue(scale, forKey: "scale")
            }
            inherited(layer, selector, tunedFilters(filters, targets: targets))
        }
        class_addMethod(tuned, selector, imp_implementationWithBlock(setFilters), "v@:@")
        objc_registerClassPair(tuned)
        return tuned
    }

    private nonisolated static func tunedFilters(_ filters: NSArray?, targets: [String: Double]) -> NSArray? {
        guard let filters = filters as? [NSObject],
              let filterClass = NSClassFromString("CAFilter") as? NSObject.Type else { return filters as NSArray? }
        let make = NSSelectorFromString("filterWithName:"), inputKeys = NSSelectorFromString("inputKeys")
        // Private selectors: without them the system's own filters stay, as for a missing class.
        guard filterClass.responds(to: make) else { return filters as NSArray }
        return filters.map { filter -> NSObject in
            guard filter.value(forKey: "name") as? String == "glassBackground", filter.responds(to: inputKeys),
                  let copy = filterClass.perform(make, with: "glassBackground")?.takeUnretainedValue() as? NSObject,
                  let keys = filter.perform(inputKeys)?.takeUnretainedValue() as? [String]
            else { return filter }
            for key in keys { copy.setValue(filter.value(forKey: key), forKey: key) }
            copy.setValue("glassBackground", forKey: "name")
            for (key, value) in OSDBannerService.glassInputs { copy.setValue(value, forKey: key) }
            for (key, value) in targets where key.hasPrefix("input") { copy.setValue(value, forKey: key) }
            return copy
        } as NSArray
    }

    private static func backdrop(in layer: CALayer?) -> CALayer? {
        guard let layer else { return nil }
        if (layer.filters as? [NSObject])?.contains(where: { $0.value(forKey: "name") as? String == filterName }) == true {
            return layer
        }
        for sublayer in layer.sublayers ?? [] {
            if let found = backdrop(in: sublayer) { return found }
        }
        return nil
    }
}

/// The window is bigger than the capsule (windowMargin): this hands back everything outside it, or the
/// margin swallows clicks.
@available(macOS 26.0, *)
final class BannerRootView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let live = bounds.insetBy(dx: OSDBannerService.windowMargin - 3,
                                  dy: OSDBannerService.windowMargin - 3)
        return live.contains(local) ? super.hitTest(point) : nil
    }
}

/// The close badge: a disc that samples the desktop through its own backdrop layer, with the system's
/// xmark. AppKit, not SwiftUI: a SwiftUI fill only blends with the capsule under it, and the system's badge
/// reads the desktop straight (see OSDBannerService.badgeTone).
@available(macOS 26.0, *)
final class OSDBadgeView: NSView {
    /// Measured on the system HUD: 18 points across, centre 6.5 points in from the capsule's top left corner.
    static let size: CGFloat = 18
    static let centreInset: CGFloat = 6.5

    var onClick: (() -> Void)?
    /// A sublayer, so the shadow can fall outside it (a circle mask would mask it away).
    private(set) var disc = CALayer()
    private var shadowLayer = CAGradientLayer()
    private weak var glyph: NSImageView?
    /// Rebuilds the disc's backdrop sample per appearance; set by OSDBannerService, which owns the tone.
    var retone: ((Bool) -> Void)? { didSet { applyAppearance() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        disc.frame = bounds
        disc.cornerRadius = frame.width / 2
        disc.masksToBounds = true
        disc.borderWidth = 1

        layer?.addSublayer(disc)
        shadowLayer = makeShadow()
        layer?.insertSublayer(shadowLayer, below: disc)
        applyAppearance()
    }

    /// Hand-made layers draw at 1x: on Retina the shadow was half resolution and its ramp stepped.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        layer?.contentsScale = scale
        disc.contentsScale = scale
        shadowLayer.contentsScale = scale
        shadowLayer.mask?.contentsScale = scale
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    /// The badge's two looks (light disc with dark cross, and the mirror). Disc tone:
    /// OSDBannerService.badgeTone.
    /// Measured: see docs/osd-notes.md (Badge tone).
    private func applyAppearance() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let reduced = OSDBannerService.reduceTransparency
        retone?(dark)
        disc.borderColor = reduced ? NSColor.clear.cgColor
                                   : NSColor(white: 1, alpha: dark ? 0.20 : 0.66).cgColor
        shadowLayer.colors = (dark ? Self.shadowAlphasDark : Self.shadowAlphasLight)
            .map { NSColor.black.withAlphaComponent($0).cgColor }
        glyph?.contentTintColor = reduced ? OSDBannerService.reducedBadgeInk(dark: dark)
                                          : Self.inkColour(dark: dark)
    }

    private static func inkColour(dark: Bool) -> NSColor {
        dark ? NSColor(white: 1, alpha: 0.552) : NSColor(white: 0, alpha: 0.498)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The shadow: a radial gradient masked to outside the disc (the disc is a backdrop sample and lets
    /// what is under it through), fitted to the system badge's drop profile, which differs in light and
    /// dark.
    /// Measured: see docs/osd-notes.md (Badge shadow).
    private static let shadowReach: CGFloat = 36
    private static let shadowLocations: [CGFloat] = [
        0.25, 0.278, 0.333, 0.389, 0.472, 0.556, 0.667, 0.778, 0.861, 0.944, 1.0
    ]
    private static let shadowAlphasLight: [CGFloat] = [
        0.085, 0.079, 0.058, 0.044, 0.031, 0.024, 0.016, 0.010, 0.007, 0.004, 0
    ]
    private static let shadowAlphasDark: [CGFloat] = [
        0.052, 0.048, 0.027, 0.016, 0.008, 0.006, 0.003, 0.001, 0, 0, 0
    ]

    private func makeShadow() -> CAGradientLayer {
        let reach = Self.shadowReach
        let shadow = CAGradientLayer()
        shadow.type = .radial
        shadow.frame = CGRect(x: bounds.midX - reach, y: bounds.midY - reach,
                              width: reach * 2, height: reach * 2)
        shadow.startPoint = CGPoint(x: 0.5, y: 0.5)
        shadow.endPoint = CGPoint(x: 1, y: 1)
        shadow.locations = Self.shadowLocations.map { NSNumber(value: Double($0)) }
        let hole = CGMutablePath()
        hole.addRect(CGRect(origin: .zero, size: shadow.frame.size))
        hole.addEllipse(in: CGRect(x: reach - bounds.width / 2, y: reach - bounds.height / 2,
                                   width: bounds.width, height: bounds.height))
        let mask = CAShapeLayer()
        mask.frame = CGRect(origin: .zero, size: shadow.frame.size)
        mask.path = hole
        mask.fillRule = .evenOdd
        mask.fillColor = NSColor.black.cgColor
        shadow.mask = mask
        return shadow
    }

    /// Weight fitted so the ink covers as much of the disc as the system's glyph.
    /// Measured: see docs/osd-notes.md (Badge glyph).
    func addGlyph() {
        let config = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)
        guard let image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return }
        let view = NSImageView(image: image)
        view.contentTintColor = Self.inkColour(
            dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        // Centred on the X's own crossing point, not the image's bounding box: SF Symbols carry their own
        // bearings, so a hand-measured nudge would not survive a size change.
        let ink = Self.inkOffset(of: image)
        view.frame = bounds.offsetBy(dx: -ink.x, dy: -ink.y)
        view.imageScaling = .scaleNone
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        glyph = view
    }

    /// Ink position in the image, in points from the centre.
    private static func inkOffset(of image: NSImage) -> CGPoint {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return .zero }
        var minX = rep.pixelsWide, maxX = -1, minY = rep.pixelsHigh, maxY = -1
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.15 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return .zero }
        let scaleX = image.size.width / CGFloat(rep.pixelsWide)
        let scaleY = image.size.height / CGFloat(rep.pixelsHigh)
        let midX = CGFloat(minX + maxX + 1) / 2 * scaleX
        let midY = CGFloat(minY + maxY + 1) / 2 * scaleY
        return CGPoint(x: midX - image.size.width / 2, y: image.size.height / 2 - midY)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard alphaValue > 0.5 else { return nil }
        let local = convert(point, from: superview)
        let radius = bounds.width / 2
        return hypot(local.x - bounds.midX, local.y - bounds.midY) <= radius ? self : nil
    }

    override func mouseDown(with event: NSEvent) { onClick?() }
}

@available(macOS 26.0, *)
@MainActor
final class OSDGlassRamp: NSObject {
    struct Leg {
        let key: String
        let to: Double
        let duration: TimeInterval
        let curve: CAMediaTimingFunction
        let delay: TimeInterval

        init(_ key: String, _ to: Double, _ duration: TimeInterval, _ curve: CAMediaTimingFunction,
             delay: TimeInterval = 0) {
            (self.key, self.to, self.duration, self.curve, self.delay) = (key, to, duration, curve, delay)
        }
    }

    private let layer: CALayer
    private let legs: [Leg]
    private let from: [String: Double]
    private let begin = CACurrentMediaTime()
    private var timer: Timer?

    init(layer: CALayer, legs: [Leg], from: [String: Double]) {
        (self.layer, self.legs, self.from) = (layer, legs, from)
    }

    func start() {
        let timer = Timer(timeInterval: 1.0 / 120, target: self, selector: #selector(step),
                          userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        step()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func step() {
        let elapsed = CACurrentMediaTime() - begin
        var values = layer.value(forKey: OSDGlass.targetsKey) as? [String: Double] ?? [:]
        var prior = from
        var seen = Set<String>()
        for leg in legs {
            let start = prior[leg.key] ?? leg.to
            if elapsed >= leg.delay || !seen.contains(leg.key) {
                values[leg.key] = start + (leg.to - start)
                    * leg.curve.solve(min(max(elapsed - leg.delay, 0) / leg.duration, 1))
            }
            prior[leg.key] = leg.to
            seen.insert(leg.key)
        }
        layer.setValue(values, forKey: OSDGlass.targetsKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.filters = layer.filters
        CATransaction.commit()
        if legs.allSatisfy({ elapsed >= $0.delay + $0.duration }) { stop() }
    }
}

extension CAMediaTimingFunction {
    /// The timing curve's output at a time, 0...1 (Core Animation's own method).
    func solve(_ time: Double) -> Double {
        let selector = NSSelectorFromString("_solveForInput:")
        guard responds(to: selector) else { return time }
        typealias Solve = @convention(c) (AnyObject, Selector, Float) -> Float
        return Double(unsafeBitCast(method(for: selector), to: Solve.self)(self, selector, Float(time)))
    }
}
