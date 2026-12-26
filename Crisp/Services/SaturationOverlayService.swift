import AppKit
import QuartzCore

/// Saturation mixes color channels, so the per-channel gamma tables cannot implement it.
/// Like the OSD backdrop, this uses a WindowServer-aware private Core Animation filter.
@MainActor
final class SaturationOverlayService {
    static let shared = SaturationOverlayService()
    private var values: [CGDirectDisplayID: Double] = [:]
    private var windows: [CGDirectDisplayID: NSWindow] = [:]
    private var sleeping = false

    private init() {
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(terminate),
            name: NSApplication.willTerminateNotification, object: nil)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            center.addObserver(self, selector: #selector(sleep), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            center.addObserver(self, selector: #selector(wake), name: name, object: nil)
        }
    }

    func set(_ value: Double, for displayID: CGDirectDisplayID) {
        let amount = value.isFinite ? min(100, max(-100, value)) : 0
        if amount == 0 {
            values.removeValue(forKey: displayID)
            remove(displayID)
            return
        }
        let changed = values[displayID] != amount
        values[displayID] = amount
        if !sleeping, changed || windows[displayID] == nil { render(displayID) }
    }

    private func remove(_ id: CGDirectDisplayID) {
        windows.removeValue(forKey: id)?.close()
    }

    @objc private func sleep() {
        sleeping = true
        for id in Array(windows.keys) { remove(id) }
    }

    @objc private func wake() {
        sleeping = false
        refresh()
    }

    @objc private func terminate() {
        values.removeAll()
        for id in Array(windows.keys) { remove(id) }
    }

    @objc private func refresh() {
        for id in Array(windows.keys) { remove(id) }
        guard !sleeping else { return }
        for id in values.keys { render(id) }
    }

    private func render(_ id: CGDirectDisplayID) {
        // A mirrored desktop would copy the overlay to another screen as well.
        guard let value = values[id], let screen = NSScreen.screen(for: id),
              CGDisplayIsInMirrorSet(id) == 0 else { remove(id); return }
        guard let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
              filterClass.responds(to: NSSelectorFromString("filterTypes")),
              let types = filterClass.perform(NSSelectorFromString("filterTypes"))?
                .takeUnretainedValue() as? [String], types.contains("colorSaturate"),
              filterClass.responds(to: NSSelectorFromString("filterWithName:")),
              let filter = filterClass.perform(NSSelectorFromString("filterWithName:"), with: "colorSaturate")?
                .takeUnretainedValue() as? NSObject,
              let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type
        else { remove(id); return }
        let backdrop = backdropClass.init()
        guard backdrop.value(forKey: "windowServerAware") != nil,
              backdrop.value(forKey: "scale") != nil else { remove(id); return }
        backdrop.setValue(true, forKey: "windowServerAware")
        backdrop.setValue(1.0, forKey: "scale")
        filter.setValue(1 + value / 100, forKey: "inputAmount")
        backdrop.filters = [filter]

        let window: NSWindow
        if let existing = windows[id] { window = existing }
        else {
            window = NSWindow(contentRect: screen.frame, styleMask: .borderless,
                              backing: .buffered, defer: false, screen: screen)
            window.isReleasedWhenClosed = false
            window.isOpaque = false
            window.backgroundColor = .clear
            window.ignoresMouseEvents = true
            window.hasShadow = false
            window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            window.collectionBehavior = [.stationary, .canJoinAllSpaces, .ignoresCycle, .fullScreenAuxiliary]
            window.contentView?.wantsLayer = true
            windows[id] = window
        }
        window.setFrame(screen.frame, display: false)
        guard let host = window.contentView?.layer else { remove(id); return }
        // Replace the filter AND backdrop on each commit: changing inputAmount in place
        // alone did not refresh the whole-screen compositor in the tested prototype.
        backdrop.frame = host.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        host.sublayers?.forEach { $0.removeFromSuperlayer() }
        host.addSublayer(backdrop)
        CATransaction.commit()
        CATransaction.flush()
        window.orderFrontRegardless()
    }
}
