import Foundation

/// Pure absolute-luminance mapping for the combined brightness control.
/// Display slider percentages are not comparable: Apple panels use a strongly
/// perceptual curve while DDC exposes the monitor's luminance control directly.
enum CombinedBrightnessMath {
    /// Fine tuning after the nits-based match. 1.0 means equal estimated nits.
    static let builtinAdjustmentRange: ClosedRange<Double> = 0.1...1.5
    static let defaultBuiltinAdjustment = 1.0
    /// Must stay aligned with BrightnessService's DDC + gamma blend boundary.
    static let externalGammaBlendThreshold = 15.0

    static func targetNits(combined: Double, referenceMaxNits: Double) -> Double {
        guard combined.isFinite, referenceMaxNits.isFinite, referenceMaxNits > 0 else { return 0 }
        return min(100.0, max(0.0, combined)) / 100.0 * referenceMaxNits
    }

    static func targetBrightness(
        combined: Double,
        maxBrightness: Double,
        displayMaxNits: Double?,
        referenceMaxNits: Double?
    ) -> Double {
        guard maxBrightness.isFinite, maxBrightness > 0, combined.isFinite else { return 0 }
        // Combined 0...100% stays within the normal SDR range even when Extra Brightness
        // expands display.maxBrightness past 100%, leaving the boost region to the
        // display's own slider.
        let sdrMax = min(maxBrightness, 100.0)
        guard let displayMaxNits, displayMaxNits.isFinite, displayMaxNits > 0,
              let referenceMaxNits, referenceMaxNits.isFinite, referenceMaxNits > 0 else {
            return min(sdrMax, max(0.0, combined / 100.0 * sdrMax))
        }
        let fraction = targetNits(combined: combined, referenceMaxNits: referenceMaxNits)
            / displayMaxNits
        let percent = externalBrightness(forLuminanceFraction: fraction)
        return min(sdrMax, max(0.0, percent))
    }

    static func controlValue(
        brightness: Double,
        maxBrightness: Double,
        displayMaxNits: Double?,
        referenceMaxNits: Double?
    ) -> Double {
        guard brightness.isFinite, maxBrightness.isFinite, maxBrightness > 0 else { return 0 }
        let sdrMax = min(maxBrightness, 100.0)
        let clampedBrightness = min(sdrMax, max(0.0, brightness))
        guard let displayMaxNits, displayMaxNits.isFinite, displayMaxNits > 0,
              let referenceMaxNits, referenceMaxNits.isFinite, referenceMaxNits > 0 else {
            return min(100.0, max(0.0, clampedBrightness / sdrMax * 100.0))
        }
        let fraction = externalLuminanceFraction(forBrightness: clampedBrightness)
        let nits = fraction * displayMaxNits
        return min(100.0, max(0.0, nits / referenceMaxNits * 100.0))
    }

    /// Forced-software counterpart of `targetBrightness`: the whole range goes
    /// through the gamma table, whose linear factors the panel curves into
    /// luminance ∝ factor², so the percent for a desired luminance fraction is
    /// its square root — the DDC-linear mapping leaves such a display far
    /// darker than the combined handle asks for. Without nits metadata the
    /// square root stays on a 1:1 scale (the curve belongs to the route, not
    /// to the metadata).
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
        // No nits metadata: keep the route's curve on the display's own SDR scale,
        // like targetBrightness's proportional fallback.
        let proportional = combined.isFinite ? combined / 100.0 : 0
        let percent = sqrt(min(1.0, max(0.0, proportional))) * sdrMax
        return min(sdrMax, max(0.0, percent))
    }

    /// Forced-software counterpart of `controlValue`: brightness percent back
    /// to the combined scale through the gamma square instead of the DDC-
    /// linear percent. Without nits metadata the square stays on a 1:1 scale.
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

    /// Linear native-panel level (0...1) for the same absolute target. This is
    /// passed to DisplayServicesSetLinearBrightness so macOS performs its own
    /// nonlinear user-slider conversion instead of Crisp guessing the curve.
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

    /// Estimated user-slider percent (0...100) for a built-in linear luminance
    /// value (0...1). Used for HUD previews and in-flight key handoffs while
    /// `DisplayServicesSetLinearBrightness` is still fading, so callers in
    /// 0...200 percent space never step from a raw 0...1 linear target.
    static func estimatedBuiltinPercent(forLinear linear: Double) -> Double {
        guard linear.isFinite else { return 0 }
        return sqrt(min(1.0, max(0.0, linear))) * 100.0
    }

    /// Absolute-mode auto brightness runs in the opposite direction: derive
    /// the external target from the built-in panel's current linear level.
    static func externalBrightnessMatchingBuiltin(
        builtinLinear: Double,
        builtinMaxNits: Double,
        externalMaxNits: Double,
        builtinAdjustment: Double,
        softwareRoute: Bool = false
    ) -> Double {
        guard builtinLinear.isFinite, builtinMaxNits.isFinite, builtinMaxNits > 0,
              externalMaxNits.isFinite, externalMaxNits > 0 else { return 0 }
        let safeAdjustment = builtinAdjustment.isFinite
            ? min(builtinAdjustmentRange.upperBound,
                  max(builtinAdjustmentRange.lowerBound, builtinAdjustment))
            : defaultBuiltinAdjustment
        let externalNits = builtinLinear * builtinMaxNits / safeAdjustment
        let fraction = externalNits / externalMaxNits
        // The whole range goes through gamma on the Software route: the forced-software curve.
        guard !softwareRoute else { return sqrt(min(1.0, max(0.0, fraction))) * 100.0 }
        return externalBrightness(forLuminanceFraction: fraction)
    }

    /// Below 15%, Crisp layers gamma dimming on top of DDC backlight dimming.
    /// The two factors multiply, so this inverse square root is required for
    /// the requested nits instead of treating the low range as linear.
    private static func externalBrightness(forLuminanceFraction fraction: Double) -> Double {
        let clamped = min(1.0, max(0.0, fraction))
        let thresholdFraction = externalGammaBlendThreshold / 100.0
        guard clamped < thresholdFraction else { return clamped * 100.0 }
        return sqrt(clamped * 100.0 * externalGammaBlendThreshold)
    }

    private static func externalLuminanceFraction(forBrightness brightness: Double) -> Double {
        let percent = min(100.0, max(0.0, brightness))
        guard percent < externalGammaBlendThreshold else { return percent / 100.0 }
        return percent / 100.0 * percent / externalGammaBlendThreshold
    }
}

// MARK: - Multi-Display Group Mapping

extension CombinedBrightnessMath {
    /// Snapshot of one display's brightness state and route for combined control
    /// (shared by the Combined slider and multi-display brightness keys).
    struct DisplayState: Equatable {
        let isBuiltin: Bool
        let brightness: Double
        let maxBrightness: Double
        let nominalMaxNits: Double?
        let usesGammaCurve: Bool
    }

    /// Computed brightness command for one display at a given combined position (0...100).
    enum DisplayTarget: Equatable {
        case brightness(Double)
        case builtinLinear(Double)
    }

    /// Externals define the shared scale when present; unlike the built-in panel,
    /// their DDC percentage is already the combined control's reference.
    static func referenceDisplays(in states: [DisplayState]) -> [DisplayState] {
        let externals = states.filter { !$0.isBuiltin }
        return externals.isEmpty ? states : externals
    }

    /// Average rated nits across reference displays when luminance matching is on,
    /// or nil so every display takes the same percentage.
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

    /// Current combined position (0...100) for a group of displays.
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
                referenceMaxNits: refNits
            )
        }
        return min(100.0, max(0.0, total / Double(refs.count)))
    }

    /// How a multi-display brightness key press should be dispatched.
    enum MultiDisplayKeyMode: Equatable {
        /// Move all displays together on the 0...100 combined scale.
        case combined
        /// Step every display independently (e.g. a display is boosted while the
        /// group is below 100%, or every display is already at its maximum).
        case stepAll
        /// Step only the displays at these indices (rising past Combined 100%
        /// without hammering displays already at max, or stepping excess displays
        /// back down to Combined 100% before dimming the rest of the group).
        case stepSubset([Int])
    }

    /// Chooses whether a multi-display key press runs on the combined scale,
    /// steps all displays individually, or steps only the displays with headroom
    /// above Combined 100%.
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

    /// Target brightness command for `state` at `combined` (0...100).
    /// Matched by luminance when `matchByLuminance` is on; same SDR percentage
    /// on every display when off.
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
            referenceMaxNits: referenceMaxNits
        ))
    }
}
