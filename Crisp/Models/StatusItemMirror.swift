import CoreGraphics

/// Every screen has its own copy of the menu bar, laid out from the right edge, so a
/// status item keeps its distance from the top right corner on each screen. Crisp knows
/// only the frame of the copy it was last shown under; this gives the others.
/// Ceiling: wrong when the item is hidden in the menu bar overflow on one of the screens.
enum StatusItemMirror {
    /// The item's frame on `other`, from its frame on `screen`. Any one coordinate space.
    static func frame(of item: CGRect, on screen: CGRect, mirroredTo other: CGRect) -> CGRect {
        item.offsetBy(dx: other.maxX - screen.maxX, dy: other.maxY - screen.maxY)
    }
}
