import Foundation

/// Shared combined-brightness evaluation and application used by both
/// `CombinedBrightnessView` and multi-display `BrightnessKeyService`.
extension BrightnessService {
    @MainActor
    func combinedDisplayState(
        for display: DisplayInfo,
        matchByLuminance: Bool,
        brightness: Double? = nil
    ) -> CombinedBrightnessMath.DisplayState {
        let usesGamma = matchByLuminance && brightnessControlRow(for: display).shown == .software
        return CombinedBrightnessMath.DisplayState(
            isBuiltin: display.isBuiltin,
            brightness: brightness ?? display.brightness,
            maxBrightness: display.maxBrightness,
            nominalMaxNits: display.nominalMaxNits,
            usesGammaCurve: usesGamma
        )
    }

    @MainActor
    func combinedControlValue(
        for displays: [DisplayInfo],
        matchByLuminance: Bool = SettingsService.shared.matchBrightnessByLuminance
    ) -> Double {
        let states = displays.map { combinedDisplayState(for: $0, matchByLuminance: matchByLuminance) }
        return CombinedBrightnessMath.groupControlValue(for: states, matchByLuminance: matchByLuminance)
    }

    /// Applies one display's combined target smoothly and returns its target HUD level (0...100).
    @MainActor
    @discardableResult
    func applyCombinedSmooth(
        _ combined: Double,
        to display: DisplayInfo,
        referenceMaxNits: Double?,
        matchByLuminance: Bool = SettingsService.shared.matchBrightnessByLuminance,
        builtinAdjustment: Double = SettingsService.shared.combinedBuiltinBrightnessFactor,
        onBuiltinSettled: (@MainActor @Sendable (Double) -> Void)? = nil
    ) -> Double {
        let state = combinedDisplayState(for: display, matchByLuminance: matchByLuminance)
        let target = CombinedBrightnessMath.groupTarget(
            combined: combined,
            for: state,
            referenceMaxNits: referenceMaxNits,
            matchByLuminance: matchByLuminance,
            builtinAdjustment: builtinAdjustment,
            supportsBuiltinLinear: Self.supportsLinearBrightness
        )
        let displayMax = max(100.0, display.maxBrightness)
        switch target {
        case .builtinLinear(let linear):
            setBuiltinLinearBrightnessSmooth(linear, for: display, onSettled: onBuiltinSettled)
            let estimatedUser = CombinedBrightnessMath.estimatedBuiltinPercent(forLinear: linear)
            return estimatedUser / displayMax * 100.0
        case .brightness(let value):
            setBrightnessSmooth(value, for: display)
            return value / displayMax * 100.0
        }
    }

    /// Applies one display's combined target immediately (used during live slider drags).
    @MainActor
    func applyCombinedImmediate(
        _ combined: Double,
        to display: DisplayInfo,
        referenceMaxNits: Double?,
        matchByLuminance: Bool = SettingsService.shared.matchBrightnessByLuminance,
        builtinAdjustment: Double = SettingsService.shared.combinedBuiltinBrightnessFactor
    ) async {
        let state = combinedDisplayState(for: display, matchByLuminance: matchByLuminance)
        let target = CombinedBrightnessMath.groupTarget(
            combined: combined,
            for: state,
            referenceMaxNits: referenceMaxNits,
            matchByLuminance: matchByLuminance,
            builtinAdjustment: builtinAdjustment,
            supportsBuiltinLinear: Self.supportsLinearBrightness
        )
        switch target {
        case .builtinLinear(let linear):
            await setBuiltinLinearBrightness(linear, for: display)
        case .brightness(let value):
            display.brightness = value
            await setBrightness(value, for: display)
        }
    }
}
