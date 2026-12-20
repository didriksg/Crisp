import Foundation

/// One CADisplay color-format variant for an otherwise identical display timing.
struct DisplayColorMode: Identifiable, Equatable, Sendable {
    let id: UInt64
    let width: Int
    let height: Int
    let refreshRate: Double
    let bitDepth: Int
    let colorMode: String
    let hdrMode: String
    /// macOS lists each format twice at a rate with variable refresh, once fixed and once VRR.
    var isVRR = false

    var bitDepthLabel: String {
        String(format: NSLocalizedString("%d-bit", comment: "Display color mode bit depth"), bitDepth)
    }

    /// The format names the row: on one timing the rows differ mostly by encoding and range.
    var title: String {
        let format = [colorEncoding, rangeLabel].compactMap { $0 }.filter { !$0.isEmpty }
        return format.isEmpty ? bitDepthLabel : format.joined(separator: ", ")
    }

    /// HDR modes name the subsampling without "YCbCr" ("HDR10_422LimitedRange").
    var colorEncoding: String {
        if colorMode.contains("444") { return "YCbCr 4:4:4" }
        if colorMode.contains("422") { return "YCbCr 4:2:2" }
        if colorMode.contains("420") { return "YCbCr 4:2:0" }
        if colorMode.localizedCaseInsensitiveContains("YCbCr") { return "YCbCr" }
        if colorMode.localizedCaseInsensitiveContains("RGB") { return "RGB" }
        return colorMode
    }

    var rangeLabel: String? {
        if colorMode.localizedCaseInsensitiveContains("FullRange") {
            return String(localized: "Full Range")
        }
        if colorMode.localizedCaseInsensitiveContains("LimitedRange") {
            return String(localized: "Limited Range")
        }
        return nil
    }

    var detailLabel: String { bitDepthLabel }

    func sameTiming(as other: DisplayColorMode) -> Bool {
        width == other.width && height == other.height
            && abs(refreshRate - other.refreshRate) < 0.02
            && hdrMode.caseInsensitiveCompare(other.hdrMode) == .orderedSame
            && isVRR == other.isVRR
    }

    /// Automatic: the mode at the current timing with the format macOS prefers. CADisplay's
    /// preferred mode can be at another refresh rate, so only its format is used.
    static func automatic(in modes: [DisplayColorMode], preferred: DisplayColorMode) -> DisplayColorMode? {
        modes.first {
            $0.bitDepth == preferred.bitDepth
                && $0.colorMode.caseInsensitiveCompare(preferred.colorMode) == .orderedSame
        }
    }

    var summary: String {
        [bitDepthLabel, colorEncoding, rangeLabel ?? "", hdrMode].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The section subtitle: enough to tell the active format apart while Automatic is checked.
    var shortSummary: String {
        [bitDepthLabel, colorEncoding].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// List order: RGB, then YCbCr from least to most subsampled, highest bit depth first,
    /// full range before limited.
    static func menuOrder(_ a: DisplayColorMode, _ b: DisplayColorMode) -> Bool {
        let rank = ["RGB": 0, "YCbCr 4:4:4": 1, "YCbCr 4:2:2": 2, "YCbCr 4:2:0": 3, "YCbCr": 4]
        let ra = rank[a.colorEncoding] ?? 5, rb = rank[b.colorEncoding] ?? 5
        if ra != rb { return ra < rb }
        if a.bitDepth != b.bitDepth { return a.bitDepth > b.bitDepth }
        let full = { (m: DisplayColorMode) in m.colorMode.localizedCaseInsensitiveContains("FullRange") }
        return full(a) && !full(b)
    }
}

struct DisplayColorModeSnapshot: Equatable, Sendable {
    /// The display's current mode after refreshing its CADisplay instance.
    let current: DisplayColorMode
    let compatibleModes: [DisplayColorMode]
    /// Setting is available when the current timing has another compatible mode ID.
    var canSet: Bool { compatibleModes.contains { $0.id != current.id } }
}

/// Public display geometry recorded alongside a private color-format choice.
struct DisplayTiming: Codable, Equatable, Sendable {
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double

    /// The size only: a chosen format holds at every refresh rate of that size (#384).
    func matches(_ other: DisplayTiming) -> Bool {
        width == other.width && height == other.height
            && pixelWidth == other.pixelWidth && pixelHeight == other.pixelHeight
    }
}

/// Color-mode IDs can change when WindowServer rebuilds the mode list.
struct SavedColorMode: Codable, Sendable {
    let width: Int
    let height: Int
    let refreshRate: Double
    let bitDepth: Int
    let colorMode: String
    let hdrMode: String
    let timing: DisplayTiming?

    init(_ mode: DisplayColorMode, timing: DisplayTiming?) {
        width = mode.width
        height = mode.height
        refreshRate = mode.refreshRate
        bitDepth = mode.bitDepth
        colorMode = mode.colorMode
        hdrMode = mode.hdrMode
        self.timing = timing
    }

    func matchesCurrentTiming(_ current: DisplayTiming?) -> Bool {
        guard let timing else { return true }
        guard let current else { return false }
        return timing.matches(current)
    }

    /// The format at any refresh rate of the saved size: macOS picks its own format
    /// at a new rate, and the choice should follow (#384).
    func matches(_ mode: DisplayColorMode) -> Bool {
        width == mode.width && height == mode.height
            && bitDepth == mode.bitDepth
            && colorMode.caseInsensitiveCompare(mode.colorMode) == .orderedSame
            && hdrMode.caseInsensitiveCompare(mode.hdrMode) == .orderedSame
    }
}
