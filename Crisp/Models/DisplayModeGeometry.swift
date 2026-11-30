import Foundation

struct DisplayModeGeometry: Equatable {
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int

    var isHiDPI: Bool { pixelWidth > width }

    static func nativeAspect(from modes: [DisplayModeGeometry]) -> Double {
        let unscaled = modes.filter {
            $0.pixelWidth == $0.width && $0.pixelHeight == $0.height
        }
        let candidates = unscaled.isEmpty ? modes : unscaled
        guard let largest = candidates.max(by: {
            $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight
        }), largest.height > 0 else { return 0 }
        return Double(largest.width) / Double(largest.height)
    }

    /// Parses preferred active pixel dimensions from EDID base block Detailed Timing
    /// Descriptor 1 (bytes 54..71), used on platforms without IOMobileFramebuffer metadata.
    static func preferredPixelSize(fromEDID edid: Data) -> (width: Int, height: Int)? {
        guard edid.count >= 72 else { return nil }
        let pixelClock = Int(edid[54]) | (Int(edid[55]) << 8)
        guard pixelClock != 0 else { return nil }
        let width = Int(edid[56]) | ((Int(edid[58]) & 0xF0) << 4)
        let height = Int(edid[59]) | ((Int(edid[61]) & 0xF0) << 4)
        guard width > 0, height > 0 else { return nil }
        return (width, height)
    }

    /// Resolves the panel's native resolution in mode-list (CG-rotated) space.
    /// When the hardware's physical pixel dimensions (in mode-list space) are known, they
    /// anchor native detection against wrong kDisplayModeNativeFlag stamps and larger
    /// EDID compatibility timings (e.g. a 1440p panel advertising a 4K compat mode).
    static func resolveNativeResolution(
        modes: [DisplayModeGeometry],
        physicalSize: (width: Int, height: Int)?,
        fallback: (width: Int, height: Int)
    ) -> (width: Int, height: Int) {
        if let physicalSize, physicalSize.width > 0, physicalSize.height > 0 {
            return physicalSize
        }
        let nativeMode = modes
            .filter { !$0.isHiDPI }
            .max(by: { ($0.width * $0.height) < ($1.width * $1.height) })
        return (nativeMode?.width ?? fallback.width, nativeMode?.height ?? fallback.height)
    }

    /// Whether a usable CGS-only mode (omitted from CG's mode list) should be surfaced.
    /// Normally only HiDPI (density >= 1.5) native-aspect modes are surfaced; when macOS
    /// hides a panel's 1x native mode behind a mis-flagged compatibility timing, a
    /// density < 1.5 mode matching the physical pixel dimensions is also allowed through.
    static func shouldIncludeCGSHiddenMode(
        width: Int,
        height: Int,
        density: Float,
        nativeAspect: Double,
        physicalSize: (width: Int, height: Int)?
    ) -> Bool {
        if let physicalSize, width == physicalSize.width, height == physicalSize.height {
            return true
        }
        guard density >= 1.5 else { return false }
        if nativeAspect > 0, !matchesNativeAspect(width: width, height: height, nativeAspect: nativeAspect) {
            return false
        }
        return true
    }

    /// Whether a standalone 1x group (not HiDPI, not default, not a low-res twin) should
    /// stay in the menu list: beyond-cap native-aspect sizes or a direct physical match.
    static func shouldKeepBeyondCapOneXGroup(
        width: Int,
        height: Int,
        maxEligibleHiDPIWidth: Int,
        nativeAspect: Double,
        physicalSize: (width: Int, height: Int)?
    ) -> Bool {
        if let physicalSize, width == physicalSize.width, height == physicalSize.height {
            return true
        }
        return width > maxEligibleHiDPIWidth
            && matchesNativeAspect(width: width, height: height, nativeAspect: nativeAspect)
    }

    static func isResolutionMenuEligible(width: Int, height: Int) -> Bool {
        min(width, height) >= 720 && max(width, height) >= 1280
    }

    static func hasSameOrientation(width: Int, height: Int,
                                   as referenceWidth: Int, _ referenceHeight: Int) -> Bool {
        if width == height || referenceWidth == referenceHeight { return true }
        return (width > height) == (referenceWidth > referenceHeight)
    }

    /// A notch narrows the native aspect (~1.54) well below the 16:10 every other Mac
    /// panel meets or exceeds, using the resolution list's 2% tolerance. The lower bound
    /// excludes portrait aspects, where rotated dims make the notch check meaningless.
    static func isNotchedPanelAspect(_ nativeAspect: Double) -> Bool {
        let sixteenTen = 16.0 / 10.0
        return nativeAspect > 1 && (sixteenTen - nativeAspect) / sixteenTen >= 0.02
    }

    /// Whether a mode size belongs to the panel's native-aspect family: on a
    /// notched panel these are the notch-including sizes (1512×982, ...), as
    /// opposed to the 16:10 letterboxed twins (1512×945, ...) that hide it.
    static func matchesNativeAspect(width: Int, height: Int, nativeAspect: Double) -> Bool {
        guard height > 0, nativeAspect > 0 else { return false }
        return abs(Double(width) / Double(height) - nativeAspect) / nativeAspect < 0.02
    }
}
