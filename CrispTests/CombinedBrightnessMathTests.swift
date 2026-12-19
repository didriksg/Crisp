import XCTest

final class CombinedBrightnessMathTests: XCTestCase {
    func testCombinedValueMapsToReferenceNits() {
        XCTAssertEqual(
            CombinedBrightnessMath.targetNits(combined: 50, referenceMaxNits: 400),
            200,
            accuracy: 0.001
        )
    }

    func testExternalUsesItsOwnAbsoluteLuminanceRange() {
        XCTAssertEqual(
            CombinedBrightnessMath.targetBrightness(
                combined: 50,
                maxBrightness: 100,
                displayMaxNits: 300,
                referenceMaxNits: 400
            ),
            66.667,
            accuracy: 0.001
        )
    }

    func testExternalValueConvertsBackToReferenceScale() {
        XCTAssertEqual(
            CombinedBrightnessMath.controlValue(
                brightness: 66.667,
                maxBrightness: 100,
                displayMaxNits: 300,
                referenceMaxNits: 400
            ),
            50,
            accuracy: 0.001
        )
    }

    func testLowExternalRangeAccountsForStackedDDCAndGammaDimming() {
        let brightness = CombinedBrightnessMath.targetBrightness(
            combined: 2,
            maxBrightness: 100,
            displayMaxNits: 400,
            referenceMaxNits: 400
        )
        XCTAssertEqual(brightness, sqrt(30), accuracy: 0.001)
        XCTAssertEqual(
            CombinedBrightnessMath.controlValue(
                brightness: brightness,
                maxBrightness: 100,
                displayMaxNits: 400,
                referenceMaxNits: 400
            ),
            2,
            accuracy: 0.001
        )
    }

    func testBuiltinUsesLinearNitsInsteadOfNativeSliderPercent() {
        XCTAssertEqual(
            CombinedBrightnessMath.builtinLinearTarget(
                combined: 50,
                referenceMaxNits: 400,
                builtinMaxNits: 600,
                adjustment: 1
            ),
            1.0 / 3.0,
            accuracy: 0.001
        )
    }

    func testBuiltinFineTuningScalesAbsoluteTarget() {
        XCTAssertEqual(
            CombinedBrightnessMath.builtinLinearTarget(
                combined: 50,
                referenceMaxNits: 400,
                builtinMaxNits: 600,
                adjustment: 0.75
            ),
            0.25,
            accuracy: 0.001
        )
    }

    func testAbsoluteAutoBrightnessInvertsCombinedMapping() {
        XCTAssertEqual(
            CombinedBrightnessMath.externalBrightnessMatchingBuiltin(
                builtinLinear: 1.0 / 3.0,
                builtinMaxNits: 600,
                externalMaxNits: 400,
                builtinAdjustment: 1
            ),
            50,
            accuracy: 0.001
        )
    }

    func testAbsoluteAutoBrightnessUsesGammaCurveOnSoftwareRoute() {
        // 200 of 400 nits: half the luminance is sqrt(0.5) of the gamma factor, not 50%.
        XCTAssertEqual(
            CombinedBrightnessMath.externalBrightnessMatchingBuiltin(
                builtinLinear: 1.0 / 3.0,
                builtinMaxNits: 600,
                externalMaxNits: 400,
                builtinAdjustment: 1,
                softwareRoute: true
            ),
            sqrt(0.5) * 100,
            accuracy: 0.001
        )
    }

    func testMissingMetadataFallsBackToProportionalSDRMapping() {
        XCTAssertEqual(
            CombinedBrightnessMath.targetBrightness(
                combined: 50,
                maxBrightness: 100,
                displayMaxNits: nil,
                referenceMaxNits: nil
            ),
            50,
            accuracy: 0.001
        )
        // Extra Brightness expands maxBrightness past 100%, but Combined 0...100%
        // stays in the normal SDR range instead of scaling into boost.
        XCTAssertEqual(
            CombinedBrightnessMath.targetBrightness(
                combined: 50,
                maxBrightness: 200,
                displayMaxNits: nil,
                referenceMaxNits: nil
            ),
            50,
            accuracy: 0.001
        )
        XCTAssertEqual(
            CombinedBrightnessMath.targetBrightness(
                combined: 100,
                maxBrightness: 200,
                displayMaxNits: nil,
                referenceMaxNits: nil
            ),
            100,
            accuracy: 0.001
        )
    }

    func testExtraBrightnessPreservesLuminanceMatching() {
        XCTAssertEqual(
            CombinedBrightnessMath.targetBrightness(
                combined: 50,
                maxBrightness: 200,
                displayMaxNits: 300,
                referenceMaxNits: 400
            ),
            66.667,
            accuracy: 0.001
        )
        XCTAssertEqual(
            CombinedBrightnessMath.controlValue(
                brightness: 66.667,
                maxBrightness: 200,
                displayMaxNits: 300,
                referenceMaxNits: 400
            ),
            50,
            accuracy: 0.001
        )
    }

    func testExtraBrightnessControlValueUsesSDRScaleAndClampsBoost() {
        XCTAssertEqual(
            CombinedBrightnessMath.controlValue(
                brightness: 100,
                maxBrightness: 200,
                displayMaxNits: nil,
                referenceMaxNits: nil
            ),
            100,
            accuracy: 0.001
        )
        XCTAssertEqual(
            CombinedBrightnessMath.controlValue(
                brightness: 150,
                maxBrightness: 200,
                displayMaxNits: nil,
                referenceMaxNits: nil
            ),
            100,
            accuracy: 0.001
        )
    }

    func testForcedSoftwareWithoutMetadataStaysInSDRWithExtraBrightness() {
        XCTAssertEqual(
            CombinedBrightnessMath.forcedSoftwareTargetBrightness(
                combined: 25,
                maxBrightness: 200,
                displayMaxNits: nil,
                referenceMaxNits: nil
            ),
            50,
            accuracy: 0.001
        )
        XCTAssertEqual(
            CombinedBrightnessMath.forcedSoftwareTargetBrightness(
                combined: 100,
                maxBrightness: 200,
                displayMaxNits: nil,
                referenceMaxNits: nil
            ),
            100,
            accuracy: 0.001
        )
    }

    func testNonFiniteCombinedTargetReturnsZero() {
        XCTAssertEqual(
            CombinedBrightnessMath.targetBrightness(
                combined: .nan,
                maxBrightness: 200,
                displayMaxNits: nil,
                referenceMaxNits: nil
            ),
            0,
            accuracy: 0.001
        )
    }

    func testForcedSoftwareTargetTakesSquareRootOfLuminanceFraction() {
        XCTAssertEqual(
            CombinedBrightnessMath.forcedSoftwareTargetBrightness(
                combined: 25,
                maxBrightness: 100,
                displayMaxNits: 400,
                referenceMaxNits: 400
            ),
            50,
            accuracy: 0.001
        )
    }

    func testForcedSoftwareTargetScalesByNitsAndKeepsEndpoints() {
        XCTAssertEqual(
            CombinedBrightnessMath.forcedSoftwareTargetBrightness(
                combined: 50,
                maxBrightness: 100,
                displayMaxNits: 300,
                referenceMaxNits: 400
            ),
            81.65,  // sqrt((200 / 400) / (300 / 400)) * 100 — dimmer panel runs a higher percent
            accuracy: 0.01
        )
        // The display tops out at its own max, like the DDC mapping.
        XCTAssertEqual(
            CombinedBrightnessMath.forcedSoftwareTargetBrightness(
                combined: 100,
                maxBrightness: 100,
                displayMaxNits: 300,
                referenceMaxNits: 400
            ),
            100,
            accuracy: 0.001
        )
        XCTAssertEqual(
            CombinedBrightnessMath.forcedSoftwareTargetBrightness(
                combined: 0,
                maxBrightness: 100,
                displayMaxNits: 300,
                referenceMaxNits: 400
            ),
            0,
            accuracy: 0.001
        )
    }

    func testForcedSoftwareTargetIsMonotonic() {
        var previous = -1.0
        for step in 0...20 {
            let combined = Double(step) * 5
            let target = CombinedBrightnessMath.forcedSoftwareTargetBrightness(
                combined: combined,
                maxBrightness: 100,
                displayMaxNits: 400,
                referenceMaxNits: 400
            )
            XCTAssertGreaterThanOrEqual(target, previous)
            previous = target
        }
    }

    func testForcedSoftwareControlValueInvertsTargetMapping() {
        for combined in [0.0, 3, 15, 30, 50, 77, 100] {
            let percent = CombinedBrightnessMath.forcedSoftwareTargetBrightness(
                combined: combined,
                maxBrightness: 100,
                displayMaxNits: 400,
                referenceMaxNits: 400
            )
            XCTAssertEqual(
                CombinedBrightnessMath.forcedSoftwareControlValue(
                    brightness: percent,
                    displayMaxNits: 400,
                    referenceMaxNits: 400
                ),
                combined,
                accuracy: 0.001
            )
        }
    }

    func testForcedSoftwareControlValueSquaresTheGammaFactor() {
        XCTAssertEqual(
            CombinedBrightnessMath.forcedSoftwareControlValue(
                brightness: 50,
                displayMaxNits: 400,
                referenceMaxNits: 400
            ),
            25,
            accuracy: 0.001
        )
    }

    func testForcedSoftwareMappingKeepsCurveWithoutNitsMetadata() {
        // The square root belongs to the gamma route, not to the metadata:
        // 1:1 scale fallback instead of the DDC-linear mapping.
        XCTAssertEqual(
            CombinedBrightnessMath.forcedSoftwareTargetBrightness(
                combined: 25,
                maxBrightness: 100,
                displayMaxNits: nil,
                referenceMaxNits: nil
            ),
            50,
            accuracy: 0.001
        )
        XCTAssertEqual(
            CombinedBrightnessMath.forcedSoftwareControlValue(
                brightness: 50,
                displayMaxNits: nil,
                referenceMaxNits: nil
            ),
            25,
            accuracy: 0.001
        )
    }

    func testForcedSoftwareRoundTripWithAsymmetricNits() {
        for combined in [0.0, 3, 15, 30, 50, 77, 100] {
            let percent = CombinedBrightnessMath.forcedSoftwareTargetBrightness(
                combined: combined,
                maxBrightness: 100,
                displayMaxNits: 300,
                referenceMaxNits: 400
            )
            XCTAssertEqual(
                CombinedBrightnessMath.forcedSoftwareControlValue(
                    brightness: percent,
                    displayMaxNits: 300,
                    referenceMaxNits: 400
                ),
                min(combined, 75),  // the dimmer panel saturates at its 300-nit ceiling
                accuracy: 0.001
            )
        }
    }

    // MARK: - Multi-Display Group Mapping (#366)

    func testGroupLuminanceMatchingMatchesBuiltinAndExternalsWithinSDR() {
        let builtin = CombinedBrightnessMath.DisplayState(
            isBuiltin: true,
            brightness: 150,
            maxBrightness: 200,
            nominalMaxNits: 500,
            usesGammaCurve: false
        )
        let external = CombinedBrightnessMath.DisplayState(
            isBuiltin: false,
            brightness: 50,
            maxBrightness: 100,
            nominalMaxNits: 300,
            usesGammaCurve: false
        )
        let states = [builtin, external]

        let refNits = CombinedBrightnessMath.referenceMaxNits(for: states, matchByLuminance: true)
        XCTAssertEqual(refNits ?? 0, 300, accuracy: 0.001)
        XCTAssertEqual(
            CombinedBrightnessMath.groupControlValue(for: states, matchByLuminance: true),
            50,
            accuracy: 0.001
        )

        // Stepping up to 100% caps externals at 100% and keeps the built-in at matched SDR linear nits.
        XCTAssertEqual(
            CombinedBrightnessMath.groupTarget(
                combined: 100,
                for: external,
                referenceMaxNits: refNits,
                matchByLuminance: true,
                builtinAdjustment: 1.0,
                supportsBuiltinLinear: true
            ),
            .brightness(100)
        )
        XCTAssertEqual(
            CombinedBrightnessMath.groupTarget(
                combined: 100,
                for: builtin,
                referenceMaxNits: refNits,
                matchByLuminance: true,
                builtinAdjustment: 1.0,
                supportsBuiltinLinear: true
            ),
            .builtinLinear(0.6)
        )
    }

    func testGroupWithoutLuminanceMatchingSetsSamePercentageOnEveryDisplay() {
        let builtin = CombinedBrightnessMath.DisplayState(
            isBuiltin: true,
            brightness: 40,
            maxBrightness: 200,
            nominalMaxNits: 500,
            usesGammaCurve: false
        )
        let ddcExternal = CombinedBrightnessMath.DisplayState(
            isBuiltin: false,
            brightness: 60,
            maxBrightness: 100,
            nominalMaxNits: 300,
            usesGammaCurve: false
        )
        let softwareExternal = CombinedBrightnessMath.DisplayState(
            isBuiltin: false,
            brightness: 80,
            maxBrightness: 100,
            nominalMaxNits: 400,
            usesGammaCurve: true
        )
        let states = [builtin, ddcExternal, softwareExternal]

        let refNits = CombinedBrightnessMath.referenceMaxNits(for: states, matchByLuminance: false)
        XCTAssertNil(refNits)
        // Externals average (60 + 80) / 2 = 70% without applying the gamma square when matching is off.
        XCTAssertEqual(
            CombinedBrightnessMath.groupControlValue(for: states, matchByLuminance: false),
            70,
            accuracy: 0.001
        )

        // Every screen (built-in, DDC external, software external) takes the exact same percentage.
        for state in states {
            XCTAssertEqual(
                CombinedBrightnessMath.groupTarget(
                    combined: 75,
                    for: state,
                    referenceMaxNits: refNits,
                    matchByLuminance: false,
                    builtinAdjustment: 1.0,
                    supportsBuiltinLinear: true
                ),
                .brightness(75)
            )
        }
    }

    func testGroupLuminanceMatchingUsesGammaCurveForSoftwareExternal() {
        let ddc = CombinedBrightnessMath.DisplayState(
            isBuiltin: false,
            brightness: 50,
            maxBrightness: 100,
            nominalMaxNits: 400,
            usesGammaCurve: false
        )
        let software = CombinedBrightnessMath.DisplayState(
            isBuiltin: false,
            brightness: 50,
            maxBrightness: 100,
            nominalMaxNits: 400,
            usesGammaCurve: true
        )
        let states = [ddc, software]
        let refNits = CombinedBrightnessMath.referenceMaxNits(for: states, matchByLuminance: true)
        XCTAssertEqual(refNits ?? 0, 400, accuracy: 0.001)
        // DDC 50% -> 50 combined, software 50% -> 25 combined (0.5^2); average = 37.5.
        XCTAssertEqual(
            CombinedBrightnessMath.groupControlValue(for: states, matchByLuminance: true),
            37.5,
            accuracy: 0.001
        )
        XCTAssertEqual(
            CombinedBrightnessMath.groupTarget(
                combined: 25,
                for: ddc,
                referenceMaxNits: refNits,
                matchByLuminance: true,
                builtinAdjustment: 1.0,
                supportsBuiltinLinear: true
            ),
            .brightness(25)
        )
        XCTAssertEqual(
            CombinedBrightnessMath.groupTarget(
                combined: 25,
                for: software,
                referenceMaxNits: refNits,
                matchByLuminance: true,
                builtinAdjustment: 1.0,
                supportsBuiltinLinear: true
            ),
            .brightness(50)
        )
    }

    func testKeysStepEachDisplayInExtraBrightness() {
        // A boosted screen: up must not pull it back to the combined scale (#382).
        XCTAssertTrue(CombinedBrightnessMath.keysStepEachDisplay(levels: [150, 50], groupValue: 50, up: true))
        XCTAssertTrue(CombinedBrightnessMath.keysStepEachDisplay(levels: [150, 50], groupValue: 50, up: false))
        // Up at the top of the combined scale enters Extra Brightness.
        XCTAssertTrue(CombinedBrightnessMath.keysStepEachDisplay(levels: [100, 100], groupValue: 100, up: true))
        XCTAssertFalse(CombinedBrightnessMath.keysStepEachDisplay(levels: [100, 100], groupValue: 100, up: false))
        XCTAssertFalse(CombinedBrightnessMath.keysStepEachDisplay(levels: [80, 50], groupValue: 50, up: true))
    }
}
