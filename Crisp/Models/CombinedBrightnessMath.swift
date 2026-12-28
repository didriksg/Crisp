import Foundation

/// Absolute-luminance mapping for the combined brightness control. Slider percentages aren't
/// comparable: Apple panels use a strongly perceptual curve, DDC exposes luminance directly.
enum CombinedBrightnessMath {
    /// Fine tuning after the nits match; 1.0 means equal estimated nits.
    static let builtinAdjustmentRange: ClosedRange<Double> = 0.1...1.5
    static let defaultBuiltinAdjustment = 1.0
    /// Must stay aligned with BrightnessService's DDC + gamma blend boundary.
    static let externalGammaBlendThreshold = 15.0

    /// The gamma level (percent) layered on a DDC write of `brightness`: 100 is no dim. A `threshold` of 0
    /// never dims, so the backlight does the whole range (#455).
    static func gammaBlendPercent(brightness: Double, threshold: Double) -> Double {
        guard threshold > 0, brightness < threshold else { return 100.0 }
        return brightness / threshold * 100.0
    }

    static func targetNits(combined: Double, referenceMaxNits: Double) -> Double {
        guard combined.isFinite, referenceMaxNits.isFinite, referenceMaxNits > 0 else { return 0 }
        return min(100.0, max(0.0, combined)) / 100.0 * referenceMaxNits
    }

    static func targetBrightness(
        combined: Double,
        maxBrightness: Double,
        displayMaxNits: Double?,
        referenceMaxNits: Double?,
        dimsLowBrightness: Bool = true
    ) -> Double {
        guard maxBrightness.isFinite, maxBrightness > 0, combined.isFinite else { return 0 }
        // Combined 0...100% stays in the SDR range even when Extra Brightness raises
        // display.maxBrightness; the boost region is the display's own slider.
        let sdrMax = min(maxBrightness, 100.0)
        guard let displayMaxNits, displayMaxNits.isFinite, displayMaxNits > 0,
              let referenceMaxNits, referenceMaxNits.isFinite, referenceMaxNits > 0 else {
            return min(sdrMax, max(0.0, combined / 100.0 * sdrMax))
        }
        let fraction = targetNits(combined: combined, referenceMaxNits: referenceMaxNits)
            / displayMaxNits
        let percent = externalBrightness(forLuminanceFraction: fraction, dimsLowBrightness: dimsLowBrightness)
        return min(sdrMax, max(0.0, percent))
    }

    static func controlValue(
        brightness: Double,
        maxBrightness: Double,
        displayMaxNits: Double?,
        referenceMaxNits: Double?,
        dimsLowBrightness: Bool = true
    ) -> Double {
        guard brightness.isFinite, maxBrightness.isFinite, maxBrightness > 0 else { return 0 }
        let sdrMax = min(maxBrightness, 100.0)
        let clampedBrightness = min(sdrMax, max(0.0, brightness))
        guard let displayMaxNits, displayMaxNits.isFinite, displayMaxNits > 0,
              let referenceMaxNits, referenceMaxNits.isFinite, referenceMaxNits > 0 else {
            return min(100.0, max(0.0, clampedBrightness / sdrMax * 100.0))
        }
        let fraction = externalLuminanceFraction(
            forBrightness: clampedBrightness, dimsLowBrightness: dimsLowBrightness)
        let nits = fraction * displayMaxNits
        return min(100.0, max(0.0, nits / referenceMaxNits * 100.0))
    }

    /// Forced-software counterpart of `targetBrightness`: the whole range goes through the gamma
    /// table, whose factors the panel curves into luminance ∝ factor², so the percent for a
    /// luminance fraction is its square root (DDC-linear leaves such a display far darker).
    /// Without nits metadata the root stays 1:1 (the curve belongs to the route).
    static func forcedSoftwareTargetBrightness(
        combined: Double,
        maxBrightness: Double,
        displayMaxNits: Double?,
        referenceMaxNits: Double?
    ) -> Double {
        guard maxBrightness.isFinite, maxBrightness > 0 else { return 0 }
        let sdrMax = min(maxBrightness, 100.0)
        if let displayMaxNits, displayMaxNits.isFinite, displayMaxNits > 0,
           let referenceMaxNits, referenceMaxNits.isFinite, referenceMaxNits > 0 {
            let fraction = targetNits(combined: combined, referenceMaxNits: referenceMaxNits) / displayMaxNits
            let percent = sqrt(min(1.0, max(0.0, fraction))) * 100.0
            return min(sdrMax, max(0.0, percent))
        }
        let proportional = combined.isFinite ? combined / 100.0 : 0
        let percent = sqrt(min(1.0, max(0.0, proportional))) * sdrMax
        return min(sdrMax, max(0.0, percent))
    }

    /// Forced-software counterpart of `controlValue`: percent back to the combined scale through
    /// the gamma square. Without nits metadata the square stays 1:1.
    static func forcedSoftwareControlValue(
        brightness: Double,
        displayMaxNits: Double?,
        referenceMaxNits: Double?
    ) -> Double {
        guard brightness.isFinite else { return 0 }
        let factor = min(1.0, max(0.0, brightness / 100.0))
        guard let displayMaxNits, displayMaxNits.isFinite, displayMaxNits > 0,
              let referenceMaxNits, referenceMaxNits.isFinite, referenceMaxNits > 0 else {
            return factor * factor * 100.0
        }
        let nits = factor * factor * displayMaxNits
        return min(100.0, max(0.0, nits / referenceMaxNits * 100.0))
    }

    /// Linear native-panel level (0...1) for the same target, passed to
    /// DisplayServicesSetLinearBrightness so macOS does its own nonlinear slider conversion.
    static func builtinLinearTarget(
        combined: Double,
        referenceMaxNits: Double,
        builtinMaxNits: Double,
        adjustment: Double
    ) -> Double {
        guard builtinMaxNits.isFinite, builtinMaxNits > 0 else { return 0 }
        let safeAdjustment = adjustment.isFinite
            ? min(builtinAdjustmentRange.upperBound, max(builtinAdjustmentRange.lowerBound, adjustment))
            : defaultBuiltinAdjustment
        let nits = targetNits(combined: combined, referenceMaxNits: referenceMaxNits) * safeAdjustment
        return min(1.0, max(0.0, nits / builtinMaxNits))
    }

    /// Estimated slider percent (0...100) for a built-in linear luminance (0...1), for HUD
    /// previews and key handoffs while DisplayServicesSetLinearBrightness still fades, so callers
    /// in 0...200 space never step from a raw 0...1 target.
    static func estimatedBuiltinPercent(forLinear linear: Double) -> Double {
        guard linear.isFinite else { return 0 }
        return sqrt(min(1.0, max(0.0, linear))) * 100.0
    }

    static func externalBrightnessMatchingBuiltin(
        builtinLinear: Double,
        builtinMaxNits: Double,
        externalMaxNits: Double,
        builtinAdjustment: Double,
        softwareRoute: Bool = false,
        dimsLowBrightness: Bool = true
    ) -> Double {
        guard builtinLinear.isFinite, builtinMaxNits.isFinite, builtinMaxNits > 0,
              externalMaxNits.isFinite, externalMaxNits > 0 else { return 0 }
        let safeAdjustment = builtinAdjustment.isFinite
            ? min(builtinAdjustmentRange.upperBound,
                  max(builtinAdjustmentRange.lowerBound, builtinAdjustment))
            : defaultBuiltinAdjustment
        let externalNits = builtinLinear * builtinMaxNits / safeAdjustment
        let fraction = externalNits / externalMaxNits
        guard !softwareRoute else { return sqrt(min(1.0, max(0.0, fraction))) * 100.0 }
        return externalBrightness(forLuminanceFraction: fraction, dimsLowBrightness: dimsLowBrightness)
    }

    /// Below 15% Crisp layers gamma dimming on DDC backlight dimming. The factors multiply, so
    /// this inverse square root is needed for the requested nits. Without that dim the DDC percent is the fraction.
    private static func externalBrightness(forLuminanceFraction fraction: Double, dimsLowBrightness: Bool) -> Double {
        let clamped = min(1.0, max(0.0, fraction))
        let thresholdFraction = externalGammaBlendThreshold / 100.0
        guard dimsLowBrightness, clamped < thresholdFraction else { return clamped * 100.0 }
        return sqrt(clamped * 100.0 * externalGammaBlendThreshold)
    }

    private static func externalLuminanceFraction(forBrightness brightness: Double, dimsLowBrightness: Bool) -> Double {
        let percent = min(100.0, max(0.0, brightness))
        guard dimsLowBrightness, percent < externalGammaBlendThreshold else { return percent / 100.0 }
        return percent / 100.0 * percent / externalGammaBlendThreshold
    }
}

// MARK: - Multi-Display Group Mapping

extension CombinedBrightnessMath {
    struct DisplayState: Equatable {
        let isBuiltin: Bool
        let brightness: Double
        let maxBrightness: Double
        let nominalMaxNits: Double?
        let usesGammaCurve: Bool
        /// Gamma dimming layers on the backlight at the low end. Only matters on DDC.
        var dimsLowBrightness = true
    }

    enum DisplayTarget: Equatable {
        case brightness(Double)
        case builtinLinear(Double)
    }

    /// Externals define the shared scale when present: their DDC percentage is the reference.
    static func referenceDisplays(in states: [DisplayState]) -> [DisplayState] {
        let externals = states.filter { !$0.isBuiltin }
        return externals.isEmpty ? states : externals
    }

    /// Average rated nits across reference displays when luminance matching is on, else nil
    /// (every display takes the same percentage).
    static func referenceMaxNits(
        for states: [DisplayState],
        matchByLuminance: Bool
    ) -> Double? {
        guard matchByLuminance else { return nil }
        let values = referenceDisplays(in: states)
            .compactMap(\.nominalMaxNits)
            .filter { $0.isFinite && $0 > 0 }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    static func groupControlValue(
        for states: [DisplayState],
        matchByLuminance: Bool
    ) -> Double {
        let refs = referenceDisplays(in: states)
        guard !refs.isEmpty else { return 50.0 }
        let refNits = referenceMaxNits(for: states, matchByLuminance: matchByLuminance)
        let total = refs.reduce(0.0) { sum, state in
            if matchByLuminance && state.usesGammaCurve {
                return sum + forcedSoftwareControlValue(
                    brightness: state.brightness,
                    displayMaxNits: state.nominalMaxNits,
                    referenceMaxNits: refNits
                )
            }
            return sum + controlValue(
                brightness: state.brightness,
                maxBrightness: state.maxBrightness,
                displayMaxNits: state.nominalMaxNits,
                referenceMaxNits: refNits,
                dimsLowBrightness: state.dimsLowBrightness
            )
        }
        return min(100.0, max(0.0, total / Double(refs.count)))
    }

    enum MultiDisplayKeyMode: Equatable {
        case combined
        /// Each display on its own (one is boosted while the group is below 100%, or all are at max).
        case stepAll
        /// Only the displays at these indices (rising past Combined 100% without hammering displays
        /// at max, or stepping excess displays back to Combined 100% before dimming the rest).
        case stepSubset([Int])
    }

    static func multiDisplayKeyMode(
        levels: [Double],
        maxLevels: [Double],
        combinedCeilings: [Double],
        groupValue: Double,
        up: Bool,
        fine: Bool
    ) -> MultiDisplayKeyMode {
        let atCombinedTop = groupValue >= 100.0 - 0.001
        if up {
            if atCombinedTop {
                let canRise = levels.indices.filter { i in
                    i < maxLevels.count && levels[i] < maxLevels[i] - 0.001
                }
                return canRise.isEmpty ? .stepAll : .stepSubset(canRise)
            }
            return levels.contains { $0 > 100.0 } ? .stepAll : .combined
        }

        if atCombinedTop {
            let excess = levels.indices.filter { i in
                guard i < combinedCeilings.count else { return false }
                let ceiling = combinedCeilings[i]
                guard levels[i] > ceiling + 0.001 else { return false }
                let nextDown = BrightnessKeySteps.next(from: levels[i], up: false, fine: fine)
                return nextDown >= ceiling - 0.001
            }
            return excess.isEmpty ? .combined : .stepSubset(excess)
        }
        return levels.contains { $0 > 100.0 } ? .stepAll : .combined
    }

    static func groupTarget(
        combined: Double,
        for state: DisplayState,
        referenceMaxNits: Double?,
        matchByLuminance: Bool,
        builtinAdjustment: Double,
        supportsBuiltinLinear: Bool
    ) -> DisplayTarget {
        if state.isBuiltin {
            if matchByLuminance,
               supportsBuiltinLinear,
               let ref = referenceMaxNits,
               let builtinNits = state.nominalMaxNits,
               builtinNits.isFinite, builtinNits > 0 {
                return .builtinLinear(builtinLinearTarget(
                    combined: combined,
                    referenceMaxNits: ref,
                    builtinMaxNits: builtinNits,
                    adjustment: builtinAdjustment
                ))
            }
            return .brightness(targetBrightness(
                combined: combined,
                maxBrightness: state.maxBrightness,
                displayMaxNits: nil,
                referenceMaxNits: nil
            ))
        }
        if matchByLuminance && state.usesGammaCurve {
            return .brightness(forcedSoftwareTargetBrightness(
                combined: combined,
                maxBrightness: state.maxBrightness,
                displayMaxNits: state.nominalMaxNits,
                referenceMaxNits: referenceMaxNits
            ))
        }
        return .brightness(targetBrightness(
            combined: combined,
            maxBrightness: state.maxBrightness,
            displayMaxNits: state.nominalMaxNits,
            referenceMaxNits: referenceMaxNits,
            dimsLowBrightness: state.dimsLowBrightness
        ))
    }
}
