import XCTest

/// Measured 2026-12-01 in Cocoa coordinates: a 1512x982 built-in with a 2560x1440 display
/// to its right, 104 pt higher. Crisp's item was 307 pt from the right edge on both.
final class StatusItemMirrorTests: XCTestCase {
    private let builtIn = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let external = CGRect(x: 1512, y: 104, width: 2560, height: 1440)

    func testItemKeepsItsDistanceFromTheTopRightCorner() {
        let item = CGRect(x: 1193, y: 958, width: 24, height: 24)
        let mirrored = StatusItemMirror.frame(of: item, on: builtIn, mirroredTo: external)
        XCTAssertEqual(mirrored, CGRect(x: 3753, y: 1520, width: 24, height: 24))
        XCTAssertTrue(mirrored.contains(CGPoint(x: 3765, y: 1530)))
    }
}
