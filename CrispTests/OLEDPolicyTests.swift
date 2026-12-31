import XCTest

final class OLEDPolicyTests: XCTestCase {
    func testVisualPointerMovementAndReentry() {
        var pointer = OLEDPolicy.Pointer()
        let point = CGPoint(x: 10, y: 20)
        XCTAssertTrue(pointer.isActive(at: point, visual: true))
        XCTAssertFalse(pointer.isActive(at: point, visual: true))
        XCTAssertTrue(pointer.isActive(at: CGPoint(x: 11, y: 20), visual: true))
        XCTAssertTrue(pointer.isActive(at: nil, visual: true))
        XCTAssertFalse(pointer.isActive(at: nil, visual: true))
        XCTAssertTrue(pointer.isActive(at: CGPoint(x: 11, y: 20), visual: true))
    }

    func testActivityKeepsStationaryPointerActive() {
        var pointer = OLEDPolicy.Pointer()
        XCTAssertTrue(pointer.isActive(at: .zero, visual: false))
        XCTAssertTrue(pointer.isActive(at: .zero, visual: false))
        XCTAssertFalse(pointer.isActive(at: nil, visual: false))
    }

    func testWarningWindow() {
        for minutes in [1, 2, 5, 10, 15, 30] {
            let end = Double(minutes * 60)
            XCTAssertEqual(OLEDPolicy.stage(idle: end - 30.1, minutes: minutes), .visible)
            XCTAssertEqual(OLEDPolicy.stage(idle: end - 30, minutes: minutes), .dimmed)
            XCTAssertEqual(OLEDPolicy.stage(idle: end - 0.1, minutes: minutes), .dimmed)
            XCTAssertEqual(OLEDPolicy.stage(idle: end, minutes: minutes), .black)
        }
    }

    func testFrameComparison() {
        let frame = [UInt8](repeating: 70, count: 10_560)
        XCTAssertTrue(OLEDPolicy.changed([], frame))
        XCTAssertFalse(OLEDPolicy.changed(frame, frame))
        var update = frame
        for index in 0..<10 { update[index] = 180 }
        XCTAssertFalse(OLEDPolicy.changed(frame, update))
        for index in 0..<300 { update[index] = 180 }
        XCTAssertTrue(OLEDPolicy.changed(frame, update))
        XCTAssertTrue(OLEDPolicy.changed(frame, frame.map { $0 + 3 }))
    }
}
