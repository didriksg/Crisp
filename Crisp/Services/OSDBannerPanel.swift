import AppKit
import SwiftUI

@available(macOS 26.0, *)
@MainActor
final class OSDBannerPanel: NSPanel {
    /// Key only while the pointer is on the capsule; never on macOS 27 (key changes the glass).
    override var canBecomeKey: Bool { !OSDBannerService.drawsMacOS27Capsule }

    let model = OSDBannerModel()
    /// The capsule's backdrop layer; nil when the private class is missing (see startKeepAlive).
    var backdrop: CALayer?
    var glass: OSDGlass?
    var badge: OSDBadgeView?
    var badgeBackdrop: CALayer?
    private var hideWork: DispatchWorkItem?
    private var crispWasActive = false
    private var keepAliveWork: DispatchWorkItem?
    private var restFrame: NSRect = .zero
    private var growTimer: Timer?
    private var growBegin = 0.0

    /// A window frame animation is pixel-snapped and jumps, so the views inside carry the grow.
    private func growCapsule() {
        growTimer?.invalidate()
        growBegin = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 120, target: self, selector: #selector(growStep), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        growTimer = timer
        growStep()
    }

    @objc private func growStep() {
        guard let glass, let root = contentView else { growTimer?.invalidate(); return }
        let t = CACurrentMediaTime() - growBegin
        let p = OSDBannerService.glassGrowInCurve.solve(min(t / OSDBannerService.glassGrowInDuration, 1))
        let final = root.bounds.insetBy(dx: OSDBannerService.windowMargin, dy: OSDBannerService.windowMargin)
        // Pinned at the middle of its top edge. Glass and rim are resized; the content is drawn at final
        // size and scaled, or its refraction band draws thinner than it settles at, a hard line that lifts
        // as the grow ends.
        // Measured: see docs/osd-notes.md (Capsule grow (macOS 27)).
        let inset = CGSize(width: OSDBannerService.entryInset.width * (1 - p),
                           height: OSDBannerService.entryInset.height * (1 - p))
        let size = CGSize(width: final.width - inset.width, height: final.height - inset.height)
        let rect = CGRect(x: final.midX - size.width / 2, y: final.maxY - size.height,
                          width: size.width, height: size.height)
        let scale = size.width / final.width
        CATransaction.begin(); CATransaction.setDisableActions(true)
        glass.view.frame = rect
        glass.bevel.frame = rect
        if let content = glass.faded.first?.delegate as? NSView {
            content.frame = final
            if let layer = content.layer {
                let pivot = CGPoint(x: content.bounds.width / 2, y: content.bounds.height)
                var transform = CATransform3DMakeTranslation(pivot.x, pivot.y, 0)
                transform = CATransform3DScale(transform, scale, scale, 1)
                layer.transform = CATransform3DTranslate(transform, -pivot.x, -pivot.y, 0)
            }
        }
        CATransaction.commit()
        if t >= OSDBannerService.glassGrowInDuration { growTimer?.invalidate(); growTimer = nil }
    }
    /// When the running entry ends: `alphaValue` reads the interpolated value during a window animation, so
    /// a second press would restart from the shrunk frame.
    private var entryEnds = Date.distantPast
    /// Whether an exit has run since the last reveal. Nothing clears it when the exit ends on its own:
    /// stopping is then a pair of no-ops.
    var exiting = false

    /// Places the banner at `frame` at full opacity and restarts the hide timer. A hidden or fading banner
    /// plays the entry; a visible one only moves, so key repeat animates nothing.
    func reveal(at frame: NSRect) {
        hideWork?.cancel()
        keepAliveWork?.cancel()
        startKeepAlive()
        restFrame = frame
        ignoresMouseEvents = !model.hovering
        if exiting {
            // A second animation does not replace one in flight (the banner would blink out and back): stop
            // it where it is (alphaValue still reads 1 for the first frames, hence the flag) and go up.
            stopAnimations()
            exiting = false
            entryEnds = .distantPast
        }
        if Date() < entryEnds {
            // Re-aim a grow in flight: its target frame may be stale.
            if frame != self.frame { setFrame(frame, display: false, animate: true) }
        } else if alphaValue < 1 {
            entryEnds = Date().addingTimeInterval(OSDBannerService.fadeInDuration)
            // Only from hidden: dropping a banner caught mid-exit to the entry frame is a visible jump.
            if alphaValue == 0 {
                setFrame(Self.hidden(frame, inset: OSDBannerService.entryInset), display: false)
                if let glass {
                    CATransaction.begin(); CATransaction.setDisableActions(true)
                    for rim in glass.rims { rim.opacity = Float(OSDBannerService.glassRimStart) }
                    CATransaction.commit()
                }
            }
            orderFrontRegardless()
            if glass != nil {
                setFrame(frame, display: false)
                growCapsule()
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = OSDBannerService.growDuration
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    animator().setFrame(frame, display: true)
                }
            }
            if glass != nil {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = OSDBannerService.glassWindowInDuration
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.19, 0.26, 0.35, 1)
                    animator().alphaValue = 1
                }
                showGlass(true)
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = OSDBannerService.fadeInDuration
                    ctx.timingFunction = OSDBannerService.fadeInCurve
                    animator().alphaValue = 1
                }
            }
        } else {
            setFrame(frame, display: false)
        }
        scheduleHide()
    }

    private func scheduleHide() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.model.hovering else { return }
            self.fadeOut()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + OSDBannerService.visibleDuration, execute: work)
    }

    /// The pointer arriving or leaving holds the banner up, as the system HUD does.
    /// Measured: see docs/osd-notes.md (Hover hold).
    func setHovering(_ hovering: Bool) {
        // Hidden means alpha 0, not gone: a stray hover must not un-hide it, and a banner fading under
        // Crisp's panel must not steal key.
        if hovering && (alphaValue == 0 || BrightnessHUDService.shared.suppressed) { return }
        guard model.hovering != hovering else { return }
        model.hovering = hovering
        // The window is wider than the capsule and takes every click regardless of hitTest, so clickability
        // is gated here on the hover state.
        ignoresMouseEvents = !hovering
        // AppKit draws the real slider (glass knob, bright line) only in a key window
        // (OSDBannerView.track). Key only while the pointer is on the capsule, or every press steals the
        // keyboard. Not on macOS 27: key changes the glass there, and the slider uses the
        // controlActiveState override.
        // Measured: see docs/osd-notes.md (Track (inactive vs. key window)).
        if hovering && !OSDBannerService.drawsMacOS27Capsule {
            // Hand the keyboard back only to the app it came from.
            crispWasActive = NSApp.isActive
            makeKey()
        } else if isKeyWindow && !crispWasActive {
            NSApp.deactivate()
        }
        OSDBannerService.shared.hoverChanged(hovering)
        fadeBadge(to: hovering)
        if hovering {
            hideWork?.cancel()
            if exiting || alphaValue < 1 { reveal(at: restFrame) }
        } else {
            scheduleHide()
        }
    }

    /// The badge only fades; the knob and fill are not animated.
    /// Measured: see docs/osd-notes.md (Badge fade).
    private func fadeBadge(to shown: Bool) {
        guard let badge else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = shown ? 0.29 : 0.35
            ctx.timingFunction = shown
                ? CAMediaTimingFunction(controlPoints: 0, 0, 0.58, 1)
                : CAMediaTimingFunction(name: .linear)
            badge.animator().alphaValue = shown ? 1 : 0
        }
    }

    func dismiss() {
        setHovering(false)
        hideWork?.cancel()
        OSDBannerService.shared.dismissed(self)
        fadeOut()
    }

    /// Keeps the backdrop sampling while the banner is up: WindowServer stops compositing a screen with
    /// nothing changing, so a still backdrop goes dark and stays dark. An animation too small to see keeps
    /// it rendering (EDROverlayManager fights the same with 5 fps re-presenting).
    private static let keepAliveKey = "crispBannerKeepAlive"

    private func startKeepAlive() {
        for layer in [backdrop, badgeBackdrop].compactMap({ $0 })
        where layer.animation(forKey: Self.keepAliveKey) == nil {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.999
            pulse.duration = 0.25
            pulse.autoreverses = true
            pulse.repeatCount = .greatestFiniteMagnitude
            layer.add(pulse, forKey: Self.keepAliveKey)
        }
    }

    private func showGlass(_ shown: Bool) {
        guard let glass else { return }
        let service = OSDBannerService.self
        // The label sits where it settles from the first frame: a sub-pixel hold on a 1x screen moves text
        // a whole pixel, which reads as a pop.
        for layer in glass.faded {
            Self.ramp(layer, "opacity", to: shown ? 1.0 : 0.0,
                      duration: shown ? service.glassContentInDuration : service.glassOutDuration,
                      curve: shown ? service.glassContentInCurve : service.glassOutCurve)
        }
        if shown {
            // The rim ramps on top of the window's fade: a rise from reveal()'s reset on a cold entry, a
            // catch-up on a press mid-exit.
            for rim in glass.rims {
                Self.ramp(rim, "opacity", to: 1.0,
                          duration: service.glassRimInDuration, curve: service.glassRimInCurve)
            }
        } else {
            for rim in glass.rims {
                Self.ramp(rim, "opacity", to: 0.0,
                          duration: service.glassRimOutDuration, curve: service.glassOutCurve)
            }
        }
        openGlass(shown)
    }

    /// Layers exist only once the window is on screen; retried on later run loop turns.
    private func openGlass(_ shown: Bool, attempt: Int = 0) {
        guard let glass else { return }
        let service = OSDBannerService.self
        guard let layer = glass.tunedBackdrop() else {
            if shown && attempt < 10 {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.exiting else { return }
                    self.openGlass(true, attempt: attempt + 1)
                }
            }
            return
        }
        glass.view.alphaValue = 1
        if backdrop !== layer {
            backdrop = layer
            startKeepAlive()
        }
        let curve = shown ? service.glassInCurve : service.glassOutCurve
        let inTime = service.glassInDuration
        glass.ramp(layer, [
            .init("inputBlurRadius", shown ? service.glassBlurStep : service.glassBlur.closed,
                  shown ? service.glassBlurStepDuration : service.glassBlurOutDuration,
                  shown ? service.glassInCurve : curve),
            .init("inputBlurRadius", shown ? service.glassBlur.open : service.glassBlur.closed,
                  shown ? service.glassBlurRiseDuration : 0.01,
                  shown ? service.glassBlurInCurve : curve,
                  delay: shown ? service.glassBlurRiseDelay : 0.01),
            .init("inputInnerRefractionHeight",
                  shown ? service.glassRefractionHeight.open : service.glassRefractionHeight.closed,
                  shown ? service.glassRefractionHeightDuration : service.glassBendOutDuration,
                  shown ? service.glassBendInCurve : curve),
            .init("inputInnerRefractionAmount", shown ? service.glassBend.open : service.glassBend.closed,
                  shown ? service.glassBendInDuration : service.glassBendOutDuration,
                  shown ? service.glassBendInCurve : curve),
            .init("inputFaceOpacity", shown ? service.glassTint.open : service.glassTint.closed,
                  shown ? inTime : service.glassTintOutDuration, curve),
            .init("inputKeyFillHighlightAmount",
                  shown ? service.glassHighlight.open : service.glassHighlight.closed,
                  shown ? service.glassRimInDuration : service.glassRimOutDuration,
                  shown ? service.glassRimInCurve : curve)
        ] + shimmerLegs(shown: shown, curve: curve))
    }

    private func shimmerLegs(shown: Bool, curve: CAMediaTimingFunction) -> [OSDGlassRamp.Leg] {
        let service = OSDBannerService.self
        guard service.drawsMacOS27Capsule else { return [] }
        guard shown else {
            // Nothing on the way out: sharpening under a leaving capsule reads as a pop. The entry's first
            // leg resets it at alpha 0.
            return []
        }
        return [
            .init("backdropScale", service.glassBackdropScale, 0.01, curve),
            .init("backdropScale", service.glassShimmerScale, service.glassShimmerDuration,
                  service.glassSettleInCurve, delay: service.glassShimmerDelay),
            .init("backdropScale", service.glassBackdropScale, service.glassShimmerReturnDuration,
                  service.glassSettleInCurve, delay: service.glassShimmerReturnDelay)
        ]
    }

    private static func ramp(_ layer: CALayer, _ keyPath: String, to value: Any,
                             duration: TimeInterval, curve: CAMediaTimingFunction) {
        let from = layer.presentation()?.value(forKeyPath: keyPath) ?? layer.value(forKeyPath: keyPath)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(value, forKeyPath: keyPath)
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = value
        animation.duration = duration
        animation.timingFunction = curve
        // Held at its end value, not removed: a finished ramp coming off the glass during the window fade
        // drew a wide untoned blur.
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: keyPath)
        CATransaction.commit()
    }

    private func stopAnimations() {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            animator().alphaValue = alphaValue
            animator().setFrame(frame, display: false)
        }
    }

    private func fadeOut() {
        exiting = true
        // A second dismissal inside the exit: the first one's work would fire into a banner shown since.
        keepAliveWork?.cancel()
        let service = OSDBannerService.self
        let reversed = glass != nil
        let duration = reversed ? service.glassWindowOutDuration : service.fadeOutDuration
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = reversed ? service.glassWindowOutCurve : service.fadeOutCurve
            animator().alphaValue = 0
        }
        showGlass(false)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reversed ? service.glassOutDuration : service.exitShrinkDuration
            ctx.timingFunction = reversed ? service.glassOutCurve : service.exitShrinkCurve
            animator().setFrame(Self.hidden(frame,
                                            inset: reversed ? service.glassExitInset : service.exitInset,
                                            lift: reversed ? service.glassExitInset.height : service.hiddenLift),
                                display: true)
        }
        let work = DispatchWorkItem { [weak self] in
            self?.backdrop?.removeAnimation(forKey: Self.keepAliveKey)
            self?.badgeBackdrop?.removeAnimation(forKey: Self.keepAliveKey)
            // Hidden is alpha 0, not off screen: the window would still take a stray click.
            self?.ignoresMouseEvents = true
            self?.model.hovering = false
            self?.badge?.alphaValue = 0
        }
        keepAliveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    /// Inset and lifted by the inset height, which anchors the top edge, as the system does.
    private static func hidden(_ frame: NSRect, inset: CGSize,
                               lift: CGFloat = OSDBannerService.hiddenLift) -> NSRect {
        frame.insetBy(dx: inset.width, dy: inset.height).offsetBy(dx: 0, dy: lift)
    }
}

/// Reads the pointer arriving and leaving. SwiftUI's onHover tracks in the key window, which this panel
/// often is not, so the tracking area is always-active. hitTest returns nil so clicks reach the track and
/// badge.
@available(macOS 26.0, *)
final class BannerHoverView: NSView {
    var onHover: ((Bool) -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    private var releaseWait: Timer?

    override func mouseEntered(with event: NSEvent) {
        releaseWait?.invalidate()
        releaseWait = nil
        onHover?(true)
    }

    /// A drag leaving the capsule keeps the banner up until release, as the system HUD does; the leave
    /// counts only if the pointer is still outside then. The timer runs in the default mode, so it first
    /// fires after the drag.
    override func mouseExited(with event: NSEvent) {
        guard NSEvent.pressedMouseButtons & 1 != 0 else {
            onHover?(false)
            return
        }
        releaseWait?.invalidate()
        releaseWait = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.checkRelease() }
        }
    }

    private func checkRelease() {
        guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
        releaseWait?.invalidate()
        releaseWait = nil
        guard let window else { return }
        if !bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
            onHover?(false)
        }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Capsule rim on macOS 27, where the system stopped drawing one flat white line: bright on the top and
/// bottom, dark at the rounded ends (the glass view's own edge draws those). Added on, the only blend that
/// reaches a window-server-composited backdrop.
/// Measured: see docs/osd-notes.md (Rim (macOS 27, OSDBevelView)).
@available(macOS 26.0, *)
final class OSDBevelView: NSView {
    /// The ring only, not the glow: the rim's entry ramp runs on this layer, and a ramping glow would lift
    /// the bottom edge band late.
    let rings = CALayer()
    private let edgeRing = CALayer()
    private let edges = CAGradientLayer()
    private let innerMask = CALayer()
    let inner = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        guard let layer else { return }
        let clear = NSColor.clear.cgColor
        // Bright on the top and bottom only, added on rather than blended.
        let edgeStop = OSDBannerService.rimEdgeShare
        let colour = OSDBannerService.rimEdgeColor.cgColor
        edges.colors = [clear, colour, colour, clear]
        edges.locations = [0, NSNumber(value: edgeStop), NSNumber(value: 1 - edgeStop), 1]
        edges.startPoint = CGPoint(x: 0, y: 0.5)
        edges.endPoint = CGPoint(x: 1, y: 0.5)
        edges.compositingFilter = "plusL"
        // A short inner glow, added on over the capsule, not the ring.
        inner.colors = [OSDBannerService.rimGlowColor.cgColor, clear,
                        clear, OSDBannerService.rimGlowColor.cgColor]
        let glow = OSDBannerService.rimGlowShare
        inner.locations = [0, NSNumber(value: glow), NSNumber(value: 1 - glow), 1]
        inner.startPoint = CGPoint(x: 0.5, y: 0)
        inner.endPoint = CGPoint(x: 0.5, y: 1)
        inner.compositingFilter = "plusL"
        innerMask.cornerRadius = OSDBannerService.cornerRadius
        innerMask.cornerCurve = .continuous
        innerMask.backgroundColor = NSColor.white.cgColor
        inner.mask = innerMask
        layer.addSublayer(inner)
        // A border-only mask layer, so the ring follows the capsule's continuous corner; a path would
        // rebuild that curve by hand.
        edgeRing.cornerRadius = OSDBannerService.cornerRadius
        edgeRing.cornerCurve = .continuous
        edgeRing.borderColor = NSColor.white.cgColor
        edges.mask = edgeRing
        rings.addSublayer(edges)
        layer.addSublayer(rings)
        layoutRim()
    }

    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutRim()
    }

    /// Layers do not follow the window's grow and shrink on their own.
    private func layoutRim() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeRing.frame = CGRect(origin: .zero, size: bounds.size)
        edgeRing.borderWidth = OSDBannerService.rimWidth
        edges.frame = CGRect(origin: .zero, size: bounds.size)
        rings.frame = CGRect(origin: .zero, size: bounds.size)
        inner.frame = CGRect(origin: .zero, size: bounds.size)
        innerMask.frame = CGRect(origin: .zero, size: bounds.size)
        if OSDBannerService.drawsSegmentedCapsule {
            edgeRing.cornerRadius = bounds.height / 2
            innerMask.cornerRadius = bounds.height / 2
        }
        CATransaction.commit()
    }
}

/// 27.2's capsule keeps round ends through the grow and shrink: a fixed radius draws pointed ends on the
/// shorter frames.
@available(macOS 26.0, *)
final class OSDCapsuleGlassView: NSGlassEffectView {
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        cornerRadius = newSize.height / 2
    }
}

/// The same for the capsule without the system glass (Reduce Transparency).
final class OSDCapsuleClipView: NSView {
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layer?.cornerRadius = newSize.height / 2
    }
}
