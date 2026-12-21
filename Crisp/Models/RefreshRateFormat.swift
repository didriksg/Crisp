import Foundation

/// Refresh-rate label, matching System Settings: 0 renders as `60Hz` (display default), whole
/// rates clean, NTSC rates keep two decimals (`59.94Hz`) so they don't collapse together.
enum RefreshRateFormat {
    static func label(_ refreshRate: Double) -> String {
        // The built-in's variable refresh is relabelled "ProMotion" upstream, so this only sees 0 as
        // an external's default timing.
        guard refreshRate > 0 else { return "60Hz" }
        let rounded = refreshRate.rounded()
        if abs(refreshRate - rounded) < 0.01 { return "\(Int(rounded))Hz" }
        return String(format: "%.2fHz", refreshRate)
    }
}
