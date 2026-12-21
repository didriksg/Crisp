import AppKit

/// The lit pill behind the menu bar icon while the panel or banner is up. On macOS 27
/// `NSStatusBarButton.highlight(_:)` paints nothing, so it is drawn here in the button's layer.
/// Measured shape and colors: docs/panel-resize.md (StatusItemHighlight).
enum StatusItemHighlight {
    private static let barInset: CGFloat = 3
    private static let overhang: CGFloat = 2

    private static let lift: CGFloat = 11

    @MainActor
    static func apply(_ lit: Bool, to button: NSStatusBarButton?) {
        guard let button else { return }
        guard SystemLook.isMacOS27OrLater else {
            button.highlight(lit)
            return
        }
        draw(lit, on: button)
    }

    @MainActor
    static func isPointerOver(_ button: NSStatusBarButton?, at point: NSPoint) -> Bool {
        guard let window = button?.window else { return false }
        return window.frame.contains(point)
    }

    @MainActor
    private static func draw(_ lit: Bool, on button: NSStatusBarButton) {
        button.wantsLayer = true
        guard let host = button.layer else { return }
        // A layer change alone didn't reach the menu bar copy on a screen without focus, which kept
        // showing the pill after close (seen once, 2026-12-01): redraw the button too.
        defer { button.needsDisplay = true }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard lit, let frame = frame(in: button) else {
            pill(in: host)?.removeFromSuperlayer()
            return
        }
        let layer = pill(in: host) ?? add(to: host)
        layer.frame = frame
        layer.cornerRadius = frame.height / 2
    }

    @MainActor
    private static func frame(in button: NSStatusBarButton) -> CGRect? {
        guard let window = button.window, let screen = window.screen else { return nil }
        let barHeight = screen.frame.maxY - screen.visibleFrame.maxY
        guard barHeight > 2 * barInset else { return nil }
        let height = barHeight - 2 * barInset
        let buttonTop = window.convertToScreen(button.convert(button.bounds, to: nil)).maxY
        let top = buttonTop - (screen.frame.maxY - barInset)
        return CGRect(x: 0,
                      y: button.layer?.isGeometryFlipped == true ? top : button.bounds.height - top - height,
                      width: button.bounds.width,
                      height: height)
    }

    /// Widens the item's window by the overhang, once, so the pill isn't clipped. Call before the
    /// item is first lit: widening later visibly shifts the icon.
    @MainActor
    static func makeRoom(for button: NSStatusBarButton?) {
        guard SystemLook.isMacOS27OrLater, let button, let window = button.window else { return }
        guard button.bounds.width < window.frame.width || widened != window.frame.width else { return }
        var frame = window.frame
        frame.origin.x -= overhang
        frame.size.width += 2 * overhang
        window.setFrame(frame, display: false)
        widened = frame.width
        button.frame = NSRect(x: 0, y: button.frame.minY, width: frame.width, height: button.frame.height)
    }

    @MainActor private static var widened: CGFloat = 0

    private static let name = "crisp.statusItemHighlight"

    private static func pill(in host: CALayer) -> CALayer? {
        host.sublayers?.first { $0.name == name }
    }

    private static func add(to host: CALayer) -> CALayer {
        let layer = CALayer()
        layer.name = name
        layer.backgroundColor = NSColor(white: 1, alpha: lift / 255).cgColor
        layer.compositingFilter = "plusL"
        host.addSublayer(layer)
        return layer
    }
}
