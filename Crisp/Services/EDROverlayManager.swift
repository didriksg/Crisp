import AppKit
import CoreGraphics
import Metal
import QuartzCore

/// One invisible fullscreen, click-through EDR window per display that multiplies the content beneath it
/// into the HDR headroom (CAMetalLayer, multiply filter), torn down with the screen. Renders at 5fps for as
/// long as it exists, not only on factor changes (docs/brightness-notes.md, Extra Brightness).
@MainActor
final class EDROverlayManager {
    static let shared = EDROverlayManager()

    private struct Overlay {
        let window: NSWindow
        let layer: CAMetalLayer
        var factor: Double
        var timer: Timer?
        var revealed: Bool = false
        var presentsPending: Int = 0
        var lastPresentActivity: Date = Date()
        var renderPending: Bool = false
    }

    private var overlays: [CGDirectDisplayID: Overlay] = [:]
    private let device = MTLCreateSystemDefaultDevice()
    private lazy var commandQueue = device?.makeCommandQueue()

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    /// Once a window exists it stays at factor 1.0: reopening the EDR surface can flash the display, so crossing
    /// 100% must not churn windows (docs/brightness-notes.md). Teardown is removeOverlay. False when a needed
    /// overlay could not be created, so callers can revert the toggle.
    @discardableResult
    func setFactor(_ factor: Double, for displayID: CGDirectDisplayID) -> Bool {
        let clamped = max(1.0, factor)
        if overlays[displayID] == nil {
            guard clamped > 1.001 else { return true }
            guard makeOverlay(for: displayID) else { return false }
        }
        guard var overlay = overlays[displayID] else { return false }
        guard abs(overlay.factor - clamped) > 0.005 else { return true }
        overlay.factor = clamped
        overlays[displayID] = overlay
        render(for: displayID)
        return true
    }

    func removeOverlay(for displayID: CGDirectDisplayID) {
        overlays[displayID]?.timer?.invalidate()
        overlays[displayID]?.window.close()
        overlays.removeValue(forKey: displayID)
    }

    func removeAll() {
        for id in Array(overlays.keys) { removeOverlay(for: id) }
    }

    /// Metal drawables can be lost across sleep.
    func rerenderAll() {
        for displayID in Array(overlays.keys) { render(for: displayID) }
    }

    private func makeOverlay(for displayID: CGDirectDisplayID) -> Bool {
        guard let screen = NSScreen.screen(for: displayID),
              let device else { return false }

        let window = NSWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        // Shielding level keeps WindowServer's idle-promotion (which drops the compositingFilter) from mattering
        // (docs/brightness-notes.md, Extra Brightness).
        window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        window.ignoresMouseEvents = true
        window.collectionBehavior = [
            .stationary, .canJoinAllSpaces, .ignoresCycle,
            .canJoinAllApplications, .fullScreenAuxiliary
        ]
        window.hasShadow = false
        window.alphaValue = 0

        let metalLayer = CAMetalLayer()
        metalLayer.device = device
        metalLayer.pixelFormat = .rgba16Float
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        metalLayer.wantsExtendedDynamicRangeContent = true
        metalLayer.isOpaque = false
        metalLayer.frame = CGRect(origin: .zero, size: screen.frame.size)
        metalLayer.drawableSize = CGSize(width: 1, height: 1)
        metalLayer.compositingFilter = "multiply"

        let host = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        host.wantsLayer = true
        host.layer = metalLayer
        window.contentView = host
        window.orderFrontRegardless()

        overlays[displayID] = Overlay(window: window, layer: metalLayer, factor: 1.0, timer: nil, revealed: false)

        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.render(for: displayID) }
        }
        RunLoop.main.add(timer, forMode: .common)
        overlays[displayID]?.timer = timer

        // Anti-flash fallback: reveal after a beat in case the first frame's completion handler is slow.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.revealWindow(for: displayID)
        }
        return true
    }

    private func render(for displayID: CGDirectDisplayID) {
        guard var overlay = overlays[displayID] else { return }
        // Self-heal: a reconfiguration mid-transition can park the overlay over a neighboring display
        // (docs/brightness-notes.md). Re-align on every tick.
        if let screen = NSScreen.screen(for: displayID), overlay.window.frame != screen.frame {
            overlay.window.setFrame(screen.frame, display: true)
            overlay.layer.frame = CGRect(origin: .zero, size: screen.frame.size)
        }
        // At most two presents outstanding, so nextDrawable() never blocks main (docs/brightness-notes.md). The
        // counter resets after 1s of silence (display asleep mid-flight) so the keep-alive never stalls.
        if overlay.presentsPending >= 2 {
            if Date().timeIntervalSince(overlay.lastPresentActivity) < 1.0 {
                overlay.renderPending = true
                overlays[displayID] = overlay
                return
            }
            overlay.presentsPending = 0
            overlay.lastPresentActivity = Date()
        }
        guard let commandQueue,
              let drawable = overlay.layer.nextDrawable() else { return }
        overlay.presentsPending += 1
        overlay.renderPending = false
        overlays[displayID] = overlay
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let f = overlay.factor
        pass.colorAttachments[0].clearColor = MTLClearColor(red: f, green: f, blue: f, alpha: 1.0)
        guard let cmd = commandQueue.makeCommandBuffer(),
              let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.endEncoding()
        drawable.addPresentedHandler { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, var done = self.overlays[displayID] else { return }
                done.presentsPending = max(0, done.presentsPending - 1)
                done.lastPresentActivity = Date()
                self.overlays[displayID] = done
                if done.renderPending { self.render(for: displayID) }
            }
        }
        cmd.present(drawable)
        if !overlay.revealed {
            cmd.addCompletedHandler { [weak self] _ in
                DispatchQueue.main.async {
                    self?.revealWindow(for: displayID)
                }
            }
        }
        cmd.commit()
    }

    /// Visible once the first frame landed (or the fallback fires), so the raw EDR clear color never shows before the filter composites.
    private func revealWindow(for displayID: CGDirectDisplayID) {
        guard var overlay = overlays[displayID], !overlay.revealed else { return }
        overlay.revealed = true
        overlays[displayID] = overlay
        overlay.window.alphaValue = 1
    }

    @objc private func screenParametersChanged() {
        var toRemove: [CGDirectDisplayID] = []
        for (displayID, overlay) in overlays {
            guard let screen = NSScreen.screen(for: displayID) else {
                overlay.timer?.invalidate()
                overlay.window.close()
                toRemove.append(displayID)
                continue
            }
            overlay.window.setFrame(screen.frame, display: true)
            overlay.layer.frame = CGRect(origin: .zero, size: screen.frame.size)
        }
        for id in toRemove { overlays.removeValue(forKey: id) }
    }
}
