import XCTest

/// Headless tests for native resolution detection, CGS-only native mode surfacing, and
/// resolution group filtering when macOS mis-flags compatibility timings (e.g. H24G30Q
/// flagging 1680x1050 native) or when a 1440p monitor advertises a 4K compat EDID timing.
final class DisplayModeResolutionDetectionTests: XCTestCase {

    // MARK: - resolveNativeResolution

    /// A 1440p monitor with a 4K compat EDID timing (3840x2160) must resolve to the
    /// physical panel size (2560x1440), not the larger compat timing.
    func test1440pMonitorWith4KCompatTimingResolvesToPhysicalPanel() {
        let modes = [
            DisplayModeGeometry(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160),
            DisplayModeGeometry(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440),
            DisplayModeGeometry(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080),
            DisplayModeGeometry(width: 1280, height: 720, pixelWidth: 2560, pixelHeight: 1440)
        ]

        let resolved = DisplayModeGeometry.resolveNativeResolution(
            modes: modes,
            physicalSize: (width: 2560, height: 1440),
            fallback: (width: 1680, height: 1050)
        )
        XCTAssertEqual(resolved.width, 2560)
        XCTAssertEqual(resolved.height, 1440)
    }

    /// When macOS puts kDisplayModeNativeFlag on 1680x1050 and hides 2560x1440 from CG,
    /// the physical panel size still anchors nativeResolution to 2560x1440 even if a
    /// 16:10 HiDPI mode (1440x900 @2x = 2880x1800) is present.
    func testMisflaggedNativeDoesNotHidePhysicalResolution() {
        let modes = [
            DisplayModeGeometry(width: 1680, height: 1050, pixelWidth: 1680, pixelHeight: 1050),
            DisplayModeGeometry(width: 1440, height: 900, pixelWidth: 2880, pixelHeight: 1800),
            DisplayModeGeometry(width: 1280, height: 720, pixelWidth: 2560, pixelHeight: 1440)
        ]

        let resolved = DisplayModeGeometry.resolveNativeResolution(
            modes: modes,
            physicalSize: (width: 2560, height: 1440),
            fallback: (width: 1680, height: 1050)
        )
        XCTAssertEqual(resolved.width, 2560)
        XCTAssertEqual(resolved.height, 1440)
    }

    /// Without hardware physicalSize (e.g. virtual displays), falls back to largest non-HiDPI mode.
    func testNilPhysicalSizeFallsBackToLargestNonHiDPIMode() {
        let modes = [
            DisplayModeGeometry(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160),
            DisplayModeGeometry(width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440),
            DisplayModeGeometry(width: 1680, height: 1050, pixelWidth: 1680, pixelHeight: 1050)
        ]

        let resolved = DisplayModeGeometry.resolveNativeResolution(
            modes: modes,
            physicalSize: nil,
            fallback: (width: 1680, height: 1050)
        )
        XCTAssertEqual(resolved.width, 2560)
        XCTAssertEqual(resolved.height, 1440)
    }

    // MARK: - CGS hidden mode filtering

    /// A CGS-only 1x mode (density = 1.0) passes through when it matches the physical panel
    /// dimensions, even when CG's mode list skewed nativeAspect toward 16:10 (1680x1050).
    /// Non-native 1x CGS modes (1920x1080) and off-aspect HiDPI modes stay filtered out.
    func testCGSHiddenModeAllowsPhysical1xNativeAndRejectsNonNative1x() {
        let skewedNativeAspect = 1680.0 / 1050.0
        let physical = (width: 2560, height: 1440)

        XCTAssertTrue(DisplayModeGeometry.shouldIncludeCGSHiddenMode(
            width: 2560, height: 1440, density: 1.0,
            nativeAspect: skewedNativeAspect, physicalSize: physical
        ))
        XCTAssertFalse(DisplayModeGeometry.shouldIncludeCGSHiddenMode(
            width: 1920, height: 1080, density: 1.0,
            nativeAspect: skewedNativeAspect, physicalSize: physical
        ))
        // With corrected 16:9 nativeAspect, stray 16:10 HiDPI modes are also dropped.
        XCTAssertFalse(DisplayModeGeometry.shouldIncludeCGSHiddenMode(
            width: 1680, height: 1050, density: 2.0,
            nativeAspect: 2560.0 / 1440.0, physicalSize: physical
        ))
        // Normal native-aspect HiDPI mode passes through.
        XCTAssertTrue(DisplayModeGeometry.shouldIncludeCGSHiddenMode(
            width: 1920, height: 1080, density: 2.0,
            nativeAspect: 2560.0 / 1440.0, physicalSize: physical
        ))
    }

    // MARK: - Resolution group 1x filtering

    /// Beyond-cap 1x filter keeps physical native dimensions even when nativeAspect is skewed
    /// or maxEligibleHiDPIWidth exceeds or equals 2560.
    func testBeyondCapFilterKeepsPhysicalNativeEvenWhenAspectSkewed() {
        let skewedAspect = 1680.0 / 1050.0
        let physical = (width: 2560, height: 1440)

        XCTAssertTrue(DisplayModeGeometry.shouldKeepBeyondCapOneXGroup(
            width: 2560, height: 1440,
            maxEligibleHiDPIWidth: 2560,
            nativeAspect: skewedAspect,
            physicalSize: physical
        ))
        // Oddball 1x compat modes below the cap or off-aspect remain dropped.
        XCTAssertFalse(DisplayModeGeometry.shouldKeepBeyondCapOneXGroup(
            width: 1680, height: 1050,
            maxEligibleHiDPIWidth: 1920,
            nativeAspect: 2560.0 / 1440.0,
            physicalSize: physical
        ))
    }

    /// A 1440p monitor with a 4K compat timing keeps both 2560x1440 (via physical match / default)
    /// and 3840x2160 (above HiDPI cap, matching 16:9 aspect).
    func test1440pMonitorWith4KCompatKeepsBoth1440pAnd4K() {
        let aspect = 2560.0 / 1440.0
        let physical = (width: 2560, height: 1440)

        XCTAssertTrue(DisplayModeGeometry.shouldKeepBeyondCapOneXGroup(
            width: 2560, height: 1440,
            maxEligibleHiDPIWidth: 1920,
            nativeAspect: aspect,
            physicalSize: physical
        ))
        XCTAssertTrue(DisplayModeGeometry.shouldKeepBeyondCapOneXGroup(
            width: 3840, height: 2160,
            maxEligibleHiDPIWidth: 1920,
            nativeAspect: aspect,
            physicalSize: physical
        ))
    }

    // MARK: - EDID DTD1 parser

    func testPreferredPixelSizeFromEDIDParses2560x1440() {
        var edid = Data(repeating: 0, count: 128)
        // Base DTD1 at byte 54: non-zero pixel clock + 2560x1440 active pixels
        // 2560 = 0x0A00 -> byte 56 = 0x00, byte 58 upper nibble = 0xA0
        // 1440 = 0x05A0 -> byte 59 = 0xA0, byte 61 upper nibble = 0x50
        edid[54] = 0x98
        edid[55] = 0xE2
        edid[56] = 0x00
        edid[58] = 0xA0
        edid[59] = 0xA0
        edid[61] = 0x50

        let size = DisplayModeGeometry.preferredPixelSize(fromEDID: edid)
        XCTAssertEqual(size?.width, 2560)
        XCTAssertEqual(size?.height, 1440)
    }

    func testPreferredPixelSizeFromEDIDRejectsMonitorDescriptorAndShortData() {
        var edid = Data(repeating: 0, count: 128)
        // Pixel clock 0 = monitor descriptor, not a timing descriptor
        edid[56] = 0x00
        edid[58] = 0xA0
        XCTAssertNil(DisplayModeGeometry.preferredPixelSize(fromEDID: edid))
        XCTAssertNil(DisplayModeGeometry.preferredPixelSize(fromEDID: Data(repeating: 0, count: 40)))
    }
}
