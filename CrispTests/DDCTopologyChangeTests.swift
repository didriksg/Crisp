import XCTest
import CoreGraphics

/// `DDCTopologyChange` compiles directly into this test target, so no
/// `@testable import Crisp` is needed.
final class DDCTopologyChangeTests: XCTestCase {
    private let aoc = "1050/12345/0/IOService:/AppleARMPE/dcp0"
    private let dell = "4268/16843/9911/IOService:/AppleARMPE/dcp1"

    func testUnchangedChannelsAreLeftAlone() {
        let map: [CGDirectDisplayID: String] = [1: aoc, 2: dell]
        XCTAssertTrue(DDCTopologyChange.changedChannels(previous: map, current: map).isEmpty)
    }

    /// Display 2 replugs while display 1 has a write in flight: only 2 may invalidate.
    func testOnlyTheRepluggedDisplayIsInvalidated() {
        let previous: [CGDirectDisplayID: String] = [1: aoc, 2: dell]
        let current: [CGDirectDisplayID: String] = [1: aoc, 3: dell]
        XCTAssertEqual(
            DDCTopologyChange.changedChannels(previous: previous, current: current),
            [2, 3]
        )
    }

    /// Two identical monitors differ only by location, so a swap must catch both.
    func testIdenticalMonitorsSwappingIDsAreBothInvalidated() {
        let first = "1050/12345/0/IOService:/AppleARMPE/dcp0"
        let second = "1050/12345/0/IOService:/AppleARMPE/dcp1"
        let previous: [CGDirectDisplayID: String] = [1: first, 2: second]
        let current: [CGDirectDisplayID: String] = [1: second, 2: first]
        XCTAssertEqual(
            DDCTopologyChange.changedChannels(previous: previous, current: current),
            [1, 2]
        )
    }

    /// A rearrangement in System Settings is a .movedFlag with no identity change.
    func testRearrangingDisplaysInvalidatesNothing() {
        let previous: [CGDirectDisplayID: String] = [1: aoc, 2: dell]
        XCTAssertTrue(
            DDCTopologyChange.changedChannels(previous: previous, current: previous).isEmpty
        )
    }

    func testFirstRefreshInvalidatesEveryKnownDisplay() {
        let current: [CGDirectDisplayID: String] = [1: aoc, 2: dell]
        XCTAssertEqual(
            DDCTopologyChange.changedChannels(previous: [:], current: current),
            [1, 2]
        )
    }

    private func identity(_ vendor: UInt32, _ model: UInt32, _ serial: UInt32, _ uuid: String?)
        -> DDCTopologyChange.Identity {
        .init(vendor: vendor, model: model, serial: serial, uuid: uuid)
    }

    func testAnotherRealMonitorOnAKeptIDIsASwap() {
        let one = identity(1050, 12345, 0, "A")
        let other = identity(4268, 16843, 9911, "B")
        XCTAssertTrue(DDCTopologyChange.isSwap(stored: one, live: other))
        XCTAssertFalse(DDCTopologyChange.isSwap(stored: one, live: one))
        // Same model, another serial: two of the same monitor that carry serials.
        XCTAssertTrue(DDCTopologyChange.isSwap(stored: other, live: identity(4268, 16843, 9912, "B")))
    }

    /// Two of the same monitor with serial 0 differ only by UUID. A UUID macOS can't give decides nothing.
    func testTheUUIDTellsTwoOfTheSameMonitorApart() {
        let first = identity(1050, 12345, 0, "A")
        XCTAssertTrue(DDCTopologyChange.isSwap(stored: first, live: identity(1050, 12345, 0, "B")))
        XCTAssertFalse(DDCTopologyChange.isSwap(stored: first, live: identity(1050, 12345, 0, nil)))
        XCTAssertFalse(DDCTopologyChange.isSwap(stored: identity(1050, 12345, 0, nil), live: first))
    }

    /// A monitor that reports the wake placeholder or the 0/0 stub for a moment keeps its entry (#91).
    func testAPlaceholderIdentityIsNotASwap() {
        let real = identity(1050, 12345, 0, "A")
        let placeholder = identity(0x756E_6B6E, 0x7669_7274, 0, "P")
        XCTAssertFalse(DDCTopologyChange.isSwap(stored: real, live: placeholder))
        XCTAssertFalse(DDCTopologyChange.isSwap(stored: real, live: identity(0, 0, 0, nil)))
        XCTAssertFalse(DDCTopologyChange.isSwap(stored: placeholder, live: real))
    }
}
