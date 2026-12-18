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
}
