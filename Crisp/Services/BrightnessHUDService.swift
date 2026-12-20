import AppKit
import CoreGraphics

// MARK: - OSDUIHelper Protocol (Private API)

/// Glyph vocabulary shared by both OSD paths; the raw values are what OSDUIHelper expects.
@objc enum OSDImage: CLong {
    case brightness = 1
    case volume = 3
    case mute = 4
    case eject = 6
}

/// XPC protocol matching OSDUIHelper; this version (filledChiclets/totalChiclets) shows the level bar.
@objc protocol OSDUIHelperProtocol {
    func showImage(
        _ img: OSDImage,
        onDisplayID displayID: CGDirectDisplayID,
        priority: CUnsignedInt,
        msecUntilFade: CUnsignedInt,
        filledChiclets: CUnsignedInt,
        totalChiclets: CUnsignedInt,
        locked: Bool
    )
}

// MARK: - BrightnessHUDService

/// Shows the brightness/volume OSD: Crisp's own banner on macOS 26 (OSDBannerService), the OSDUIHelper
/// bezel before (the XPC path MonitorControl and BetterDisplay use).
@MainActor
final class BrightnessHUDService: @unchecked Sendable {
    static let shared = BrightnessHUDService()
    private init() {}

    /// Held while Crisp's own panel is open (it has its own slider). AppDelegate sets it.
    var suppressed = false {
        didSet {
            // A banner already up floats over the panel, and the pointer on it takes key from the panel.
            guard suppressed, suppressed != oldValue else { return }
            if #available(macOS 26.0, *) { OSDBannerService.shared.hideVisible() }
        }
    }

    // MARK: - Public API

    func show(brightness: Double, on screen: NSScreen) {
        show(level: brightness, image: .brightness, on: screen)
    }

    /// Shows a banner with words instead of a level (the HiDPI shortcut, #369).
    /// macOS 26 and later only: the OSDUIHelper bezel on 14 and 15 has no text.
    func show(title: String, detail: String, symbol: String = "display", on screen: NSScreen) {
        guard !suppressed else { return }
        if #available(macOS 26.0, *) {
            OSDBannerService.shared.show(title: title, detail: detail, symbol: symbol, on: screen)
        }
    }

    func show(level: Double, image: OSDImage, on screen: NSScreen) {
        guard !suppressed else { return }
        // macOS 26 draws the pre-Tahoe bezel for OSDUIHelper callers while its own HUD is a capsule under
        // the menu bar, so Crisp draws the capsule (#76); 14 and 15 keep the helper.
        if #available(macOS 26.0, *) {
            OSDBannerService.shared.show(level: level, image: image, on: screen)
            return
        }
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            return
        }

        // The bezel fills in proportion to filled/total (measured on 14.8.7 and 15.7.7), so four units per
        // chiclet put the edge on the Option+Shift quarter steps; it still draws sixteen segments.
        let totalChiclets: CUnsignedInt = 64
        let filledChiclets = CUnsignedInt((level / 100.0 * Double(totalChiclets)).rounded())

        let conn = NSXPCConnection(machServiceName: "com.apple.OSDUIHelper", options: [])
        conn.remoteObjectInterface = NSXPCInterface(with: OSDUIHelperProtocol.self)
        conn.resume()

        let proxy = conn.remoteObjectProxyWithErrorHandler { _ in }

        guard let helper = proxy as? OSDUIHelperProtocol else {
            conn.invalidate()
            return
        }

        helper.showImage(
            image,
            onDisplayID: displayID,
            priority: 0x1f4,
            msecUntilFade: 1500,
            filledChiclets: filledChiclets,
            totalChiclets: totalChiclets,
            locked: false
        )

        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            conn.invalidate()
        }
    }
}
