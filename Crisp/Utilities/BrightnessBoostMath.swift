// Crisp/Utilities/BrightnessBoostMath.swift
import Foundation

/// Mapping logic for Extra Brightness (EDR upscaling). Free of AppKit so
/// scripts/check-boost-math.swift can compile it standalone.
enum BrightnessBoostMath {
    static let hdrReadyThreshold = 1.05
    /// Used instead of the target factor while not HDR-ready: content slightly above 1.0
    /// prompts macOS to ramp EDR headroom.
    static let pendingHDRBrightnessFactor = 1.12

    /// UI slider ceiling from potential EDR headroom. Headroom at or below 1.05 is noise; capped at
    /// 200% so the exponential mapping spends the boost region evenly (docs/brightness-notes.md).
    static func sliderMax(potentialHeadroom: Double) -> Double {
        guard potentialHeadroom > 1.05 else { return 100 }
        return (100 * min(potentialHeadroom, 2.0)).rounded()
    }

    /// Overlay multiplier above 100: exponential onto 1.0...currentEDR (perception is roughly
    /// logarithmic). Below hdrReadyThreshold uses the pending nudge instead of clipping before EDR
    /// ramps (docs/brightness-notes.md, BrightnessBoostMath).
    static func overlayFactor(brightness: Double, sliderMax: Double, currentEDR: Double, potentialHeadroom: Double) -> Double {
        guard brightness > 100, sliderMax > 100 else { return 1.0 }
        guard potentialHeadroom > hdrReadyThreshold else { return 1.0 }
        guard currentEDR > hdrReadyThreshold else { return pendingHDRBrightnessFactor }
        let t = min(1.0, (brightness - 100) / (sliderMax - 100))
        return pow(currentEDR, t)
    }

    // ponytail: one fixed ceiling and gamma for all externals; make them
    // per-display (EDID maxFALL / measured gamma) if one constant fits some
    // panel badly.
    /// Gamma-table top for external HDR monitors: scales the transfer table, not the EDR overlay,
    /// since third-party headroom reporting isn't trustworthy. Linear luminance (4.0 = two stops);
    /// too high washes out (docs/brightness-notes.md).
    static let externalBoostCeilingLuminance = 4.0
    static let externalDisplayGamma = 2.2

    /// Exponential over the boost region like overlayFactor, against the fixed luminance ceiling,
    /// never live headroom. Returns the encoded-domain table scale (k^2.2, docs/brightness-notes.md).
    static func externalBoostFactor(brightness: Double, sliderMax: Double) -> Double {
        guard brightness > 100, sliderMax > 100 else { return 1.0 }
        let t = min(1.0, (brightness - 100) / (sliderMax - 100))
        return pow(pow(externalBoostCeilingLuminance, 1.0 / externalDisplayGamma), t)
    }
}
