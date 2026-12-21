import AppKit
import CoreGraphics

extension NSScreen {
    static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { $0.displayIDIfKnown == displayID }
    }

    /// nil when the screen has no display number.
    var displayIDIfKnown: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    var displayID: CGDirectDisplayID {
        displayIDIfKnown ?? 0
    }
}
