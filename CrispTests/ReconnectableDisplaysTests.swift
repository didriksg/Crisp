import XCTest

final class ReconnectableDisplaysTests: XCTestCase {
    private let emptyPipe = ReconnectableDisplays.FramebufferNode(productName: nil)

    private func external(_ name: String) -> ReconnectableDisplays.FramebufferNode {
        ReconnectableDisplays.FramebufferNode(productName: name)
    }

    // MARK: - attachedProductNames

    /// Zero framebuffer nodes means the IOKit lookup found nothing (signal unavailable),
    /// not that every external monitor is unplugged.
    func testNoFramebufferNodesReturnsNil() {
        XCTAssertNil(ReconnectableDisplays.attachedProductNames(from: []))
    }

    /// Built-in panel + empty external pipes have nil ProductName: returns empty set,
    /// NOT nil, so unplugged externals stay hidden (#303).
    func testOnlyNamelessFramebufferNodesReturnsEmptySet() {
        let names = ReconnectableDisplays.attachedProductNames(from: [emptyPipe, emptyPipe, emptyPipe])
        XCTAssertEqual(names, [])
    }

    /// Empty ProductName strings are ignored so they cannot prefix-match every display.
    func testEmptyProductNameIsIgnored() {
        let names = ReconnectableDisplays.attachedProductNames(from: [emptyPipe, external(""), external("LG HDR 4K")])
        XCTAssertEqual(names, ["LG HDR 4K"])
    }

    /// #445: a Studio Display turned off by Crisp loses its framebuffer attributes while still
    /// plugged in, but stays a USB device with its product name until the cable is pulled.
    func testDisplayOffOnThunderboltIsFoundByItsUSBName() {
        let plugged = ReconnectableDisplays.attachedProductNames(
            from: [emptyPipe, emptyPipe], usbProductNames: ["", "USB Receiver", "Studio Display"]
        )
        XCTAssertTrue(ReconnectableDisplays.isReconnectable(
            name: "Studio Display", isBuiltin: false, attachedProductNames: plugged))
        XCTAssertFalse(ReconnectableDisplays.isReconnectable(
            name: "LG ULTRAGEAR", isBuiltin: false, attachedProductNames: plugged))

        let pulled = ReconnectableDisplays.attachedProductNames(
            from: [emptyPipe, emptyPipe], usbProductNames: ["USB Receiver"]
        )
        XCTAssertFalse(ReconnectableDisplays.isReconnectable(
            name: "Studio Display", isBuiltin: false, attachedProductNames: pulled))
    }

    /// USB names alone don't make the framebuffer signal available (#339).
    func testUSBNamesWithNoFramebufferNodesStillFailOpen() {
        XCTAssertNil(ReconnectableDisplays.attachedProductNames(from: [], usbProductNames: ["USB Receiver"]))
    }

    // MARK: - isReconnectable

    /// #339: when no framebuffer services exist at all (attached == nil), fail open so
    /// disconnected externals remain reachable in the menu bar.
    func testUnavailableSignalFailsOpen() {
        XCTAssertTrue(
            ReconnectableDisplays.isReconnectable(
                name: "LG ULTRAGEAR",
                isBuiltin: false,
                attachedProductNames: nil
            )
        )
    }

    /// M1 Pro shape with two attached externals (one disconnected, still cabled) + built-in.
    func testAttachedExternalsAreReconnectable() {
        let attached = ReconnectableDisplays.attachedProductNames(
            from: [external("LG HDR 4K"), external("LG ULTRAGEAR"), emptyPipe]
        )
        XCTAssertTrue(
            ReconnectableDisplays.isReconnectable(
                name: "LG ULTRAGEAR",
                isBuiltin: false,
                attachedProductNames: attached
            )
        )
        XCTAssertTrue(
            ReconnectableDisplays.isReconnectable(
                name: "LG HDR 4K",
                isBuiltin: false,
                attachedProductNames: attached
            )
        )
    }

    /// M1 Pro shape after unplugging one external: its AppleCLCD2 pipe drops DisplayAttributes.
    func testUnpluggedExternalIsHiddenWhileOtherExternalRemains() {
        let attached = ReconnectableDisplays.attachedProductNames(
            from: [external("LG HDR 4K"), emptyPipe, emptyPipe]
        )
        XCTAssertFalse(
            ReconnectableDisplays.isReconnectable(
                name: "LG ULTRAGEAR",
                isBuiltin: false,
                attachedProductNames: attached
            )
        )
        XCTAssertTrue(
            ReconnectableDisplays.isReconnectable(
                name: "LG HDR 4K",
                isBuiltin: false,
                attachedProductNames: attached
            )
        )
    }

    /// Single-external laptop after unplugging the only external monitor: all framebuffer
    /// nodes report nil ProductName, so the unplugged external is hidden (#303) while the
    /// built-in remains reconnectable.
    func testSingleExternalUnpluggedIsHiddenAndBuiltinStaysReconnectable() {
        let attached = ReconnectableDisplays.attachedProductNames(from: [emptyPipe, emptyPipe])
        XCTAssertFalse(
            ReconnectableDisplays.isReconnectable(
                name: "LG ULTRAGEAR",
                isBuiltin: false,
                attachedProductNames: attached
            )
        )
        XCTAssertTrue(
            ReconnectableDisplays.isReconnectable(
                name: "Built-in Display",
                isBuiltin: true,
                attachedProductNames: attached
            )
        )
    }

    /// Two identical monitors named "Name (1)" and "Name (2)" match by prefix.
    func testIdenticalMonitorNumberedSuffixMatchesPrefix() {
        let attached: Set<String> = ["LG HDR 4K"]
        XCTAssertTrue(
            ReconnectableDisplays.isReconnectable(
                name: "LG HDR 4K (1)",
                isBuiltin: false,
                attachedProductNames: attached
            )
        )
        XCTAssertTrue(
            ReconnectableDisplays.isReconnectable(
                name: "LG HDR 4K (2)",
                isBuiltin: false,
                attachedProductNames: attached
            )
        )
    }

    /// Empty string passed directly in attachedProductNames never matches arbitrary names.
    func testEmptyStringInAttachedSetDoesNotMatch() {
        XCTAssertFalse(
            ReconnectableDisplays.isReconnectable(
                name: "LG ULTRAGEAR",
                isBuiltin: false,
                attachedProductNames: [""]
            )
        )
    }

    /// Legacy records written before `isBuiltin` existed decode with `isBuiltin == nil`
    /// and follow normal external matching.
    func testLegacyNilIsBuiltinMatchesAsExternal() {
        XCTAssertTrue(
            ReconnectableDisplays.isReconnectable(
                name: "LG ULTRAGEAR",
                isBuiltin: nil,
                attachedProductNames: ["LG ULTRAGEAR"]
            )
        )
        XCTAssertFalse(
            ReconnectableDisplays.isReconnectable(
                name: "LG ULTRAGEAR",
                isBuiltin: nil,
                attachedProductNames: []
            )
        )
    }
}
