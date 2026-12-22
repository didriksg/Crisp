import AppKit
import SwiftUI
import os.log

// Split-canvas panel resize engine (docs/panel-resize.md has the architecture and failure map).
// The shell layer, not the window, is the per-tick animator; SwiftUI never animates geometry;
// blocks are stacked by explicit integral frames, and the window frame changes only at rest.

class FlippedView: NSView {
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        // Do NOT disable postsFrameChangedNotifications: NSHostingView needs them for hit-zone
        // mapping (docs/panel-resize.md, failure map #8).
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Window-filling root, larger than the panel: transparent margins host the layer shadow so
/// the window never resizes mid-animation. Margin clicks are outside-clicks.
final class PanelRootView: NSView {
    weak var shell: NSView?
    var onOutsideClick: (() -> Void)?

    private func isOutsideShell(_ event: NSEvent) -> Bool {
        guard let shell else { return false }
        return !shell.frame.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        if isOutsideShell(event) { onOutsideClick?() } else { super.mouseDown(with: event) }
    }

    override func rightMouseDown(with event: NSEvent) {
        if isOutsideShell(event) { onOutsideClick?() } else { super.rightMouseDown(with: event) }
    }
}

/// ponytail: raw wheel deltas only; add momentum if it ever feels off.
final class PanelViewport: FlippedView {
    var onScroll: ((CGFloat) -> Void)?
    var isScrollable: () -> Bool = { false }
    override func scrollWheel(with event: NSEvent) {
        guard isScrollable() else { return }
        onScroll?(event.scrollingDeltaY)
    }
}

/// Vsync-locked critically damped spring on the blocks' total height. Every rule here is
/// load-bearing (docs/panel-resize.md). Main actor: the link ticks on the main run loop.
@MainActor
final class FrameSpring: NSObject {
    private var link: CADisplayLink?
    private var active = false
    private var lastTick: CFTimeInterval = 0
    private var t: Double = 0
    private var from: Double = 0
    private var target: Double = 0
    private var v0: Double = 0
    private(set) var velocity: Double = 0
    private let omega = 2 * Double.pi / Animation.panelResizeDuration
    var onTick: ((Double) -> Void)?
    var onSettle: (() -> Void)?

    func warm(view: NSView) {
        guard link == nil else { return }
        let l = view.displayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
    }

    /// The link syncs to the display it was created on: recreate it when the panel moves screens,
    /// or a 165Hz monitor gets 120Hz updates (judder).
    func retarget(view: NSView) {
        link?.invalidate()
        link = nil
        warm(view: view)
    }

    func animate(from f: CGFloat, to tg: CGFloat) {
        from = Double(f)
        target = Double(tg)
        v0 = velocity
        t = 0
        // Resets lastTick: the link ticks even while idle, so skipping this burns a stale frame off t.
        lastTick = CACurrentMediaTime()
        active = true
    }

    func cancel() {
        active = false
        velocity = 0
    }

    var isAnimating: Bool { active }

    /// Pauses (never invalidates) the link while hidden (docs/panel-resize.md, failure map #2).
    func setPaused(_ paused: Bool) {
        link?.isPaused = paused
    }

    @objc private func tick(_ l: CADisplayLink) {
        let now = CACurrentMediaTime()
        let gap = (now - lastTick) * 1000
        lastTick = now
        guard active else { return }
        // Wall time clamped to a short catch-up window (docs/panel-resize.md, failure map #3).
        let period = l.targetTimestamp - l.timestamp
        t += min(gap / 1000, 0.021)
        let e = exp(-omega * t)
        let d0 = from - target
        let a = v0 + omega * d0
        let x = target + (d0 + a * t) * e
        if abs(x - target) < 0.25 {
            active = false
            velocity = 0
            onTick?(target)
            PanelCanvas.log.log("settle gap=\(gap, format: .fixed(precision: 1))ms")
            onSettle?()
        } else {
            velocity = (a - omega * (d0 + a * t)) * e
            let start = CACurrentMediaTime()
            onTick?(x)
            let cost = (CACurrentMediaTime() - start) * 1000
            let periodMs = (period > 0 && period < 0.05) ? period * 1000 : 8.3
            if gap > periodMs * 1.7 {
                PanelCanvas.log.log("miss gap=\(gap, format: .fixed(precision: 1))ms period=\(periodMs, format: .fixed(precision: 1))ms x=\(x, format: .fixed(precision: 1)) cost=\(cost, format: .fixed(precision: 1))ms")
            }
        }
    }
}

/// Hosting view for panel blocks; counts layout() passes so a flight can
/// report SwiftUI re-layouts triggered (issue #28). Read/reset on the main
/// thread only.
final class CountedHostingView: NSHostingView<AnyView> {
    nonisolated(unsafe) static var layoutCount = 0
    /// #28: mutes a static block's SwiftUI layout during a flight; forced live again at settle.
    var muteLayout = false
    /// The block's content until its first open: building every closed section at launch cost ~40 MB.
    var pending: AnyView?

    func buildIfNeeded() -> Bool {
        guard let pending else { return false }
        self.pending = nil
        rootView = pending
        return true
    }

    override func layout() {
        Self.layoutCount += 1
        if muteLayout { return }
        super.layout()
    }
}

/// A block's clip. A closed block keeps its content, clipped to height 0, and VoiceOver would still reach
/// those controls, so a clip with no height reports no children.
final class BlockClip: FlippedView {
    override func accessibilityChildren() -> [Any]? {
        bounds.height < 0.5 ? [] : super.accessibilityChildren()
    }
}

@MainActor
final class PanelBlock {
    let id: String
    let clip: FlippedView
    let host: NSView
    var contentHeight: CGFloat = 0
    let isOpen: () -> Bool
    var current: CGFloat = 0
    /// Detail blocks paint their band on the clip layer (tintBands): fading it with the content left a
    /// bare-glass hole mid-collapse.
    var banded = false
    /// Keeps SwiftUI layout live during a flight even at static height: a chevron's rotation needs
    /// per-frame render.
    var liveInFlight = false
    var target: CGFloat { isOpen() ? contentHeight : 0 }

    init(id: String, host: NSView, isOpen: @escaping () -> Bool) {
        self.id = id
        self.host = host
        self.isOpen = isOpen
        clip = BlockClip(frame: .zero)
        clip.addSubview(host)
    }
}

@MainActor
final class PanelCanvas {
    nonisolated static let log = Logger(subsystem: "com.crisp.app", category: "panelcanvas")

    let width: CGFloat = 308
    let sideMargin: CGFloat = 40
    let bottomMargin: CGFloat = 48
    /// Room above the shell for the twin's rim stroke: flush to the window top, the top rim line
    /// would clip in flight.
    let topMargin: CGFloat = 2
    private let topInset: CGFloat = 8
    private let docTopInset: CGFloat = 4
    private let docBottomInset: CGFloat = 4
    /// Slack above each block's content so BlockHost's top-glue pins content to the top during a
    /// curtain (docs/panel-resize.md, hostSlack).
    private let hostSlack: CGFloat = 1200

    private(set) var blocks: [PanelBlock] = []
    private var footer: PanelBlock?
    let viewport = PanelViewport(frame: .zero)
    let doc = FlippedView(frame: .zero)
    private let spring = FrameSpring()
    private weak var panel: NSPanel?
    private weak var shellView: NSView?
    private weak var shadowView: NSView?
    weak var shadowMask: CAShapeLayer?
    /// macOS 27's bottom rim line, drawn here since the system doesn't (docs/panel-resize.md, bottomEdge).
    private let bottomEdge = CALayer()
    /// True when the twin's bottom stroke is cut (macOS 27 dark mode); cached, not read per tick.
    private var hidesBottomRim = false
    /// Fitted against a native menu bar pill (docs/panel-resize.md, bottomEdge).
    private static let bottomEdgeColor = NSColor(white: 1, alpha: 0.175)
    private static let bottomEdgeWidth: CGFloat = 1
    private var lastShellH: CGFloat = 0
    var isShown: () -> Bool = { false }

    private var anchorTopY: CGFloat = 0
    private var anchorX: CGFloat = 0

    private var animFrom: [CGFloat] = []
    /// Captured at animate start; per-tick math must never read live block targets (failure map #7).
    private var animTarget: [CGFloat] = []
    private var animTargetSum: CGFloat = 0
    private var animFromSum: CGFloat = 0
    /// Blocks fading with this flight (in from zero, out to zero), mirroring SwiftUI's in-block curtain.
    private var fadeInIdx: Set<Int> = []
    private var fadeOutIdx: Set<Int> = []
    private var scrollOffset: CGFloat = 0
    private var animatePending = false
    /// The shell presents its frame change in the current CATransaction, SwiftUI its curtain render one
    /// frame later: applying each tick one frame late lands both together. Reset per flight.
    private var pendingScalar: CGFloat?
    private var flightTicks = 0
    private var flightHostLayouts0 = 0
    /// Window height last handed to setFrame; a mismatch at the next layout means someone else
    /// resized the window (EXT in the log).
    private var lastSetWindowH: CGFloat = -1
    private var ignoreCap = false

    func install(shell: NSView, shadow: NSView, panel: NSPanel) {
        self.panel = panel
        self.shellView = shell
        self.shadowView = shadow
        viewport.addSubview(doc)
        shell.addSubview(viewport)
        if SystemLook.isMacOS27OrLater {
            bottomEdge.backgroundColor = Self.bottomEdgeColor.cgColor
            bottomEdge.zPosition = 1
            shell.layer?.addSublayer(bottomEdge)
        }
        viewport.onScroll = { [weak self] delta in
            guard let self else { return }
            self.scrollOffset -= delta
            self.layoutNow()
        }
        viewport.isScrollable = { [weak self] in
            guard let self else { return false }
            return self.doc.frame.height > self.viewport.frame.height + 0.5
        }
        spring.warm(view: shell)
        spring.onTick = { [weak self] x in
            guard let self else { return }
            self.flightTicks += 1
            // One-frame buffer: apply the previous tick, hold this one (pendingScalar). onSettle
            // supersedes with exact targets.
            if let prev = self.pendingScalar { self.applyScalar(prev) }
            self.pendingScalar = CGFloat(x)
        }
        spring.onSettle = { [weak self] in
            guard let self, self.animTarget.count == self.blocks.count else { return }
            for (i, b) in self.blocks.enumerated() { b.current = self.animTarget[i] }
            PanelCanvas.log.log("flight ticks=\(self.flightTicks) hostLayouts=\(CountedHostingView.layoutCount - self.flightHostLayouts0) blocks=\(self.blocks.count)")
            self.layoutNow()
            // Unmute and replay frame notifications: one full host resync at rest refreshes the hit-zone
            // mappings deferred during the flight.
            self.endFlightMuting()
            self.windowTight()
            self.useRestShadow()
        }
    }

    func setBlocks(_ newBlocks: [PanelBlock], footer newFooter: PanelBlock) {
        for b in blocks { b.clip.removeFromSuperview() }
        footer?.clip.removeFromSuperview()
        blocks = newBlocks
        footer = newFooter
        for b in blocks { doc.addSubview(b.clip) }
        if let shell = viewport.superview { shell.addSubview(newFooter.clip) }
        tintBands()
        for b in blocks + [newFooter] where b.isOpen() { _ = (b.host as? CountedHostingView)?.buildIfNeeded() }
        measureAll()
        for b in blocks { b.current = b.target }
        footer?.current = footer?.target ?? 0
    }

    /// Reorders the existing display sections (an open on another screen puts that display first).
    /// Building anew costs 140 to 200 ms, nearly all first layout of 54 hosting views (measured
    /// 2026-12-01). A display section is every block whose id ends in "-<uuid>"; false when they
    /// don't match `uuids`.
    func reorderSections(_ uuids: [String]) -> Bool {
        func owner(_ b: PanelBlock) -> String? { uuids.first { b.id.hasSuffix("-\($0)") } }
        let sections = Dictionary(grouping: blocks.filter { owner($0) != nil }, by: { owner($0) ?? "" })
        guard sections.count == uuids.count else { return false }
        blocks = uuids.flatMap { sections[$0] ?? [] } + blocks.filter { owner($0) == nil }
        for header in uuids.compactMap({ sections[$0]?.first }) {
            header.host.layoutSubtreeIfNeeded()
            header.contentHeight = header.host.fittingSize.height
        }
        snapToTargets()
        return true
    }

    /// fittingSize right after init is nondeterministic; force layout first (docs/panel-resize.md,
    /// failure map #5).
    func measureAll() {
        for b in blocks + [footer].compactMap({ $0 }) {
            b.host.layoutSubtreeIfNeeded()
            b.contentHeight = b.host.fittingSize.height
        }
    }

    /// Builds the blocks opened since the last pass and measures them. A block drawn the first time
    /// paints a frame late (failure map #6): give it one display pass at full size, clip still at 0.
    private func buildOpenedBlocks() {
        for b in blocks where b.isOpen() {
            guard let host = b.host as? CountedHostingView, host.buildIfNeeded() else { continue }
            host.layoutSubtreeIfNeeded()
            b.contentHeight = host.fittingSize.height
            host.frame = NSRect(x: 0, y: 0, width: width, height: (b.contentHeight + hostSlack).rounded(.up))
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
        }
    }

    /// SwiftUI reports a block's natural height once (initial layout, nested reveal end state,
    /// presets changing); the spring then animates the clip to it.
    func contentChanged(_ id: String, height: CGFloat) {
        if let f = footer, f.id == id {
            guard abs(f.contentHeight - height) > 0.5 else { return }
            f.contentHeight = height
            f.current = height
            requestApply()
            return
        }
        guard let b = blocks.first(where: { $0.id == id }),
              abs(b.contentHeight - height) > 0.5 else { return }
        b.contentHeight = height
        // A height report is a nested curtain animating inside the block: it needs live layout, so lift
        // its mute.
        if let host = b.host as? CountedHostingView, host.muteLayout {
            host.muteLayout = false
            host.needsLayout = true
        }
        requestApply()
    }

    /// Animate to targets when visible, snap silently when hidden. Coalesces bursts.
    func requestApply() {
        guard !animatePending else { return }
        animatePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.animatePending = false
            if self.isShown() { self.animateToTargets() } else { self.snapToTargets() }
        }
    }

    func snapToTargets() {
        buildOpenedBlocks()
        spring.cancel()
        pendingScalar = nil
        for b in blocks { b.current = b.target }
        if let f = footer { f.current = f.target }
        layoutNow()
        endFlightMuting()
        windowTight()
        useRestShadow()
    }

    private func animateToTargets() {
        buildOpenedBlocks()
        let fromSum = blocks.reduce(0) { $0 + $1.current }
        let targetSum = blocks.reduce(0) { $0 + $1.target }
        if let f = footer { f.current = f.target }
        guard abs(targetSum - fromSum) > 0.5 else {
            for b in blocks { b.current = b.target }
            layoutNow()
            return
        }
        animFrom = blocks.map { $0.current }
        animTarget = blocks.map { $0.target }
        animFromSum = fromSum
        animTargetSum = targetSum
        pendingScalar = nil
        // Reveals fade the host, not the clip (which carries the band): opening blocks start invisible;
        // the rest snap opaque in case a prior flight was mid-fade.
        fadeInIdx.removeAll()
        fadeOutIdx.removeAll()
        for i in blocks.indices {
            if animFrom[i] == 0, animTarget[i] > 0 {
                fadeInIdx.insert(i)
            } else if animFrom[i] > 0, animTarget[i] == 0 {
                fadeOutIdx.insert(i)
            }
            let a: CGFloat = fadeInIdx.contains(i) ? 0 : 1
            if blocks[i].host.alphaValue != a { blocks[i].host.alphaValue = a }
        }
        // Grows the window once per toggle, at rest, so its WindowServer cost can't cause a jump;
        // shadow swaps first so the grow's setFrame is shadowless.
        useFlightShadow()
        windowForFlight()
        flightTicks = 0
        flightHostLayouts0 = CountedHostingView.layoutCount
        // Mutes static blocks' SwiftUI layout during the flight (walking every host per clip resize
        // is too costly at 60-165Hz); the animating block stays live. Unmuted by endFlightMuting.
        for (i, b) in blocks.enumerated() {
            (b.host as? CountedHostingView)?.muteLayout =
                (animFrom[i] == animTarget[i]) && !b.liveInFlight
        }
        (footer?.host as? CountedHostingView)?.muteLayout = true
        PanelCanvas.log.log("animate from=\(fromSum, format: .fixed(precision: 1)) to=\(targetSum, format: .fixed(precision: 1)) v0=\(self.spring.velocity, format: .fixed(precision: 1))")
        spring.animate(from: fromSum, to: targetSum)
    }

    /// Unmute every host and force a layout pass so skipped mid-flight work (hover, hit-zone
    /// mappings) lands at rest.
    private func endFlightMuting() {
        for b in blocks where b.host.alphaValue != 1 { b.host.alphaValue = 1 }
        fadeInIdx.removeAll()
        fadeOutIdx.removeAll()
        for b in blocks {
            (b.host as? CountedHostingView)?.muteLayout = false
            b.host.needsLayout = true
        }
        if let f = footer {
            (f.host as? CountedHostingView)?.muteLayout = false
            f.host.needsLayout = true
        }
    }

    private func applyScalar(_ x: CGFloat) {
        let denom = animTargetSum - animFromSum
        guard abs(denom) > 0.001, animFrom.count == blocks.count,
              animTarget.count == blocks.count else { return }
        let s = (x - animFromSum) / denom
        let fade = min(max(s, 0), 1)
        for i in fadeInIdx { blocks[i].host.alphaValue = fade }
        for i in fadeOutIdx { blocks[i].host.alphaValue = 1 - fade }
        for (i, b) in blocks.enumerated() {
            let exact = animFrom[i] + s * (animTarget[i] - animFrom[i])
            // Bounded by the flight's start height, not current contentHeight: a nested reveal that
            // shrinks it before the flight must still collapse in step with the curtain.
            b.current = min(max(exact, 0), max(animFrom[i], animTarget[i]))
        }
        layoutNow()
    }

    /// Stacks blocks with cumulative integral rounding, then derives the window frame; only integral
    /// frames reach AppKit (failure map #4).
    func layoutNow() {
        guard let panel else { return }
        var cursor = docTopInset
        var exact = docTopInset
        for b in blocks {
            exact += b.current
            let y = exact.rounded()
            let h = y - cursor
            let clipR = NSRect(x: 0, y: cursor, width: width, height: h)
            if b.clip.frame != clipR { b.clip.frame = clipR }
            // hostSlack keeps this canvas taller than the content so BlockHost's top-glue pins it to the
            // top; the clip reveals only `current`.
            let hostR = NSRect(x: 0, y: 0, width: width,
                               height: (b.contentHeight + hostSlack).rounded(.up))
            if b.host.frame != hostR { b.host.frame = hostR }
            cursor = y
        }
        let docH = cursor + docBottomInset
        let footerH = (footer?.current ?? 0).rounded()
        let cap = ignoreCap ? CGFloat.greatestFiniteMagnitude : PanelMetrics.maxContentHeight.rounded()
        let viewportH = min(docH, cap)
        let shellH = topInset + viewportH + footerH

        if lastSetWindowH >= 0, abs(panel.frame.height - lastSetWindowH) > 0.01 {
            PanelCanvas.log.log("EXT frame=\(panel.frame.height, format: .fixed(precision: 1)) expected=\(self.lastSetWindowH, format: .fixed(precision: 1))")
        }
        scrollOffset = min(max(scrollOffset, 0), max(0, docH - viewportH))
        let docR = NSRect(x: 0, y: -scrollOffset, width: width, height: docH)
        if doc.frame != docR { doc.frame = docR }
        let vpR = NSRect(x: 0, y: footerH, width: width, height: viewportH)
        if viewport.frame != vpR { viewport.frame = vpR }
        if let f = footer {
            let fR = NSRect(x: 0, y: 0, width: width, height: footerH)
            if f.clip.frame != fR { f.clip.frame = fR }
            let fhR = NSRect(x: 0, y: 0, width: width, height: f.contentHeight.rounded(.up))
            if f.host.frame != fhR { f.host.frame = fhR }
        }
        // The window itself never moves here; only the shell and its shadow
        // twin do, atomically. Window frames change only at rest.
        let rootH = panel.contentView?.bounds.height ?? 0
        let shellR = NSRect(x: sideMargin, y: (rootH - topMargin - shellH).rounded(),
                            width: width, height: shellH)
        if let shell = shellView, shell.frame != shellR { shell.frame = shellR }
        let edgeR = CGRect(x: 0, y: 0, width: width, height: Self.bottomEdgeWidth)
        if bottomEdge.frame != edgeR {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bottomEdge.frame = edgeR
            CATransaction.commit()
        }
        // Shadow twin geometry (outset px, macOS 27 dark-mode bottom stroke, blur cut above the top
        // row): docs/panel-resize.md (Shadow twin).
        let px = 1 / max(panel.backingScaleFactor, 1)
        let svR = hidesBottomRim ? NSRect(x: shellR.minX - px, y: shellR.minY,
                                          width: shellR.width + 2 * px, height: shellR.height + px)
                                 : shellR.insetBy(dx: -px, dy: -px)
        if let sv = shadowView, sv.frame != svR {
            sv.frame = svR
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let inner = CGRect(x: px, y: hidesBottomRim ? 0 : px, width: shellR.width, height: shellR.height)
            let innerPath = CGPath(roundedRect: inner, cornerWidth: 16, cornerHeight: 16, transform: nil)
            sv.layer?.shadowPath = innerPath
            sv.layer?.cornerRadius = 16 + px
            let maskR = CGRect(origin: .zero, size: svR.size)
            let p = CGMutablePath()
            p.addRect(CGRect(x: -60, y: -60, width: svR.width + 120, height: svR.height + 120))
            p.addPath(innerPath)
            p.addRect(CGRect(x: -60, y: svR.height + 3, width: svR.width + 120, height: 57))
            if let mask = shadowMask { mask.frame = maskR; mask.path = p }
            CATransaction.commit()
        }
        lastShellH = shellH
    }

    private func setWindowHeight(_ h: CGFloat) {
        guard let panel else { return }
        // h is the visible height below anchorTopY; the window extends topMargin above it (rim headroom).
        let fullHeight = h.rounded() + topMargin
        let f = NSRect(x: anchorX - sideMargin, y: anchorTopY + topMargin - fullHeight,
                       width: width + 2 * sideMargin, height: fullHeight)
        if panel.frame != f {
            panel.setFrame(f, display: false)
            lastSetWindowH = fullHeight
            layoutNow()
        }
    }

    private func windowForFlight() {
        let footerH = (footer?.contentHeight ?? 0).rounded()
        setWindowHeight(topInset + PanelMetrics.maxContentHeight.rounded() + footerH + bottomMargin)
    }

    /// Hug the settled shell again: margin clicks read as outside-clicks.
    private func windowTight() {
        setWindowHeight(lastShellH + bottomMargin)
    }

    /// The CA clone shadow is always worn: switching native/clone per frame flashes at settle
    /// (docs/panel-resize.md, Shadow twin).
    private func useFlightShadow() {
        // Disabled actions: raw layer changes animate implicitly (0.25s fade), but the native shadow
        // they replace vanishes instantly, reading as a rim flash.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowView?.isHidden = false
        // Appearance from NSApp, not the panel (off screen and unresolved when first applied). Values
        // are calibrated per mode (docs/panel-resize.md, Shadow twin).
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let flat = SystemLook.isMacOS27OrLater
        shellView?.layer?.borderWidth = dark && !flat ? 1 : 0
        bottomEdge.isHidden = !dark
        hidesBottomRim = flat && dark
        shadowView?.layer?.borderColor = NSColor.black
            .withAlphaComponent(dark ? (flat ? 0.58 : 0.85) : 0.29).cgColor
        // A whole NSShadow, not a mutated color: AppKit syncs the view's shadow to its layer only on
        // a display pass.
        let menuShadow = NSShadow()
        menuShadow.shadowColor = NSColor.black
            .withAlphaComponent(dark ? 0.37 : (flat ? 0.08 : 0.21))
        menuShadow.shadowBlurRadius = 8.5
        menuShadow.shadowOffset = NSSize(width: 0, height: -4)
        shadowView?.shadow = menuShadow
        CATransaction.commit()
        panel?.hasShadow = false
    }

    private func useRestShadow() {
        useFlightShadow()
    }

    /// Re-applies appearance-tied rim and shadow tints: useFlightShadow runs only on a flight or
    /// settle, so a light/dark switch or first open would show the wrong rim.
    func refreshAppearance() {
        guard panel != nil else { return }
        useRestShadow()
        tintBands()
    }

    /// Paints the detail band (labelColor at 8%, matching SwiftUI's Color.primary band) on banded
    /// blocks' clip layers, resolved against the current appearance.
    func tintBands() {
        let appearance = shellView?.effectiveAppearance ?? NSApp.effectiveAppearance
        var band = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        appearance.performAsCurrentDrawingAppearance {
            band = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        }
        for b in blocks where b.banded {
            b.clip.wantsLayer = true
            b.clip.layer?.backgroundColor = band
        }
    }

    func visibleScreenFrame() -> NSRect {
        guard let panel, let shell = shellView, let root = panel.contentView else { return .zero }
        return panel.convertToScreen(root.convert(shell.frame, to: nil))
    }

    func setAnchor(topY: CGFloat, x: CGFloat) {
        anchorTopY = topY.rounded()
        anchorX = x.rounded()
    }

    private weak var linkScreen: NSScreen?

    func retargetLinkIfNeeded() {
        guard let panel, let screen = panel.screen, let v = panel.contentView,
              screen !== linkScreen else { return }
        spring.retarget(view: v)
        linkScreen = screen
        PanelCanvas.log.log("link fps=\(screen.maximumFramesPerSecond)")
    }

    func parkSpring() {
        if spring.isAnimating { snapToTargets() }
        spring.setPaused(true)
    }

    func wakeSpring() {
        spring.setPaused(false)
    }

    /// Warm-up pre-paint: draw every block once while invisible (failure map #6).
    func prePaint() {
        ignoreCap = true
        for b in blocks { b.current = b.contentHeight }
        footer?.current = footer?.contentHeight ?? 0
        // The window must hold every block at full height for this one paint.
        let needed = blocks.reduce(topInset + docTopInset + docBottomInset) { $0 + $1.contentHeight }
            + (footer?.contentHeight ?? 0) + bottomMargin
        setWindowHeight(needed.rounded())
        layoutNow()
        panel?.display()
        ignoreCap = false
        snapToTargets()
    }
}
