import CoreGraphics

/// The level bar and glyph of the system HUD on macOS 27.2: one bar cut into
/// 16 segments, filled by the level times the whole bar (not a share of each
/// segment), and a glyph that changes with the level.
/// Measured: see docs/osd-notes.md (macOS 27.2 capsule shape and content).
enum OSDSegmentedLevel {
    enum Kind { case brightness, volume, mute }

    static let segmentCount = 16
    static let barLength: CGFloat = 214
    static let gap: CGFloat = 1
    static var segmentWidth: CGFloat { (barLength - gap * CGFloat(segmentCount - 1)) / CGFloat(segmentCount) }

    /// Where each segment starts along the bar.
    static func segmentStart(_ index: Int) -> CGFloat {
        CGFloat(index) * (segmentWidth + gap)
    }

    /// How much of the bar the fill covers, before the gaps cut it.
    static func fillLength(level: Double) -> CGFloat {
        barLength * CGFloat(min(max(level, 0), 1))
    }

    /// Whether a press bounces the glyph: it took the level to an end of its
    /// range, or muted, on a banner already up for the same control. The
    /// press that brings the banner in, and more presses at the end, do not.
    /// Measured: see docs/osd-notes.md (macOS 27.2 glyph bounce at the ends).
    static func bounces(wasUp: Bool, from old: Kind, _ oldLevel: Double, to new: Kind, _ newLevel: Double) -> Bool {
        guard wasUp else { return false }
        if new == .mute { return old == .volume }
        guard old == new else { return false }
        return (newLevel >= 1 && oldLevel < 1) || (newLevel <= 0 && oldLevel > 0)
    }

    /// Whether the fill slides to a new level instead of jumping there: only
    /// on a banner already up for the same control, so a press from hidden
    /// shows the level at once and a switch between controls never slides
    /// from the other one's level.
    static func slides(wasUp: Bool, from old: Kind, to new: Kind) -> Bool {
        wasUp && old == new
    }

    static func symbolName(_ kind: Kind, level: Double) -> String {
        switch kind {
        case .brightness:
            return level < 1.0 / 3 ? "sun.min.fill" : "sun.max.fill"
        case .mute:
            return "speaker.slash.fill"
        case .volume:
            if level <= 0 { return "speaker.slash.fill" }
            if level < 1.0 / 3 { return "speaker.wave.1.fill" }
            return level < 2.0 / 3 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        }
    }
}
