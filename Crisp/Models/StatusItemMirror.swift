import CoreGraphics

/// Each screen has its own menu bar copy laid out from the right edge, so a status item keeps
/// its distance from the top right corner. Crisp knows only the copy it was last shown under;
/// this gives the others. Wrong when the item is hidden in the overflow on one screen.
enum StatusItemMirror {
    /// The item's frame on `other`, from its frame on `screen`. Any one coordinate space.
    static func frame(of item: CGRect, on screen: CGRect, mirroredTo other: CGRect) -> CGRect {
        item.offsetBy(dx: other.maxX - screen.maxX, dy: other.maxY - screen.maxY)
    }
}
