import AppKit

enum MenuBarIcon {
    /// A template SF Symbol on a canvas of even whole points. The menu bar centres the
    /// image in an item of even size, so an odd size (sparkles.tv is 19x15) put it on a
    /// half point: the focused screen's menu bar drew it there and the other screen's
    /// copy rounded it, so the icon moved by a pixel whenever the focus changed screens.
    /// The padding goes right and below: centred, the symbol sat on a half point inside
    /// the image and blurred on a 1x screen; below, its top lines up with the system's
    /// own symbols (Displays) in the menu bar.
    static func symbol(_ name: String, description: String) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: description) else { return nil }
        let size = NSSize(width: (symbol.size.width / 2).rounded(.up) * 2,
                          height: (symbol.size.height / 2).rounded(.up) * 2)
        let image = NSImage(size: size, flipped: false) { _ in
            symbol.draw(in: NSRect(origin: NSPoint(x: 0, y: size.height - symbol.size.height), size: symbol.size))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }
}
