import AppKit

enum MenuBarIcon {
    /// A template SF Symbol, centred on a canvas of even whole points, with a 2x bitmap
    /// and a 1x bitmap scaled down from it. The menu bar centres the canvas on a whole
    /// point, and the 2x bitmap puts the symbol at its exact centre (a half point is a
    /// whole pixel there). The menu bar of the screen without focus shows a copy drawn
    /// for the focused screen, so a 1x screen shows the 2x bitmap scaled down while the
    /// other screen has the focus, and its own 1x bitmap while it has it. Rendered on
    /// its own, the 1x bitmap put the symbol's edges on other pixels, so the icon moved
    /// or changed width whenever the focus changed screens; scaled down from the 2x one,
    /// it is the same picture as the copy.
    static func symbol(_ name: String, description: String) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: description),
              let big = bitmap(width: Int((symbol.size.width / 2).rounded(.up)) * 4,
                               height: Int((symbol.size.height / 2).rounded(.up)) * 4) else { return nil }
        let size = NSSize(width: big.pixelsWide / 2, height: big.pixelsHigh / 2)
        big.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: big)
        symbol.draw(in: NSRect(x: (size.width - symbol.size.width) / 2, y: (size.height - symbol.size.height) / 2,
                               width: symbol.size.width, height: symbol.size.height))
        NSGraphicsContext.restoreGraphicsState()

        guard let small = bitmap(width: Int(size.width), height: Int(size.height)),
              let src = big.bitmapData, let dst = small.bitmapData else { return nil }
        small.size = size
        for y in 0..<small.pixelsHigh {
            for x in 0..<small.pixelsWide {
                for c in 0..<4 {
                    // Rows 2y-1 and 2y: the copy sits half a pixel lower than an even split.
                    let sum = (0..<4).reduce(0) { sum, i in
                        let row = 2 * y + i / 2 - 1
                        return row < 0 ? sum : sum + Int(src[row * big.bytesPerRow + (2 * x + i % 2) * 4 + c])
                    }
                    dst[y * small.bytesPerRow + x * 4 + c] = UInt8(sum / 4)
                }
            }
        }
        let image = NSImage(size: size)
        image.addRepresentation(small)
        image.addRepresentation(big)
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }

    private static func bitmap(width: Int, height: Int) -> NSBitmapImageRep? {
        NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                         bytesPerRow: 0, bitsPerPixel: 32)
    }
}
