import XCTest

/// Headless tests for the brightness key permission state. `KeyAccess` compiles
/// directly into this test target. The rows are the states measured on macOS 27.3
/// (26C62) on 2026-12-15, see docs/brightness-notes.md (macOS 27.3 permissions).
final class KeyAccessTests: XCTestCase {

    private struct Row {
        var split = true
        let ax: Bool
        var post = false
        var heard = false
        var sinceLaunch = true
        let expected: KeyAccess
        let label: String
    }

    func testResolvesEachMeasuredState() {
        let rows = [
            Row(ax: false, sinceLaunch: false, expected: .none, label: "27.3, nothing granted"),
            Row(ax: true, expected: .limited, label: "27.3, Choose Apps at launch: AX true, tap deaf (#365)"),
            Row(ax: true, post: true, expected: .full, label: "27.3, full override at launch"),
            Row(ax: true, sinceLaunch: false, expected: .pending,
                label: "27.3, granted (or fixed after Choose Apps) during the session, no event yet"),
            Row(ax: true, heard: true, sinceLaunch: false, expected: .full,
                label: "27.3, granted during the session, the tap heard an event"),
            Row(ax: true, heard: true, expected: .full, label: "27.3, preflight stale but the tap hears events"),
            Row(split: false, ax: true, expected: .full, label: "before 27.3, Accessibility is the whole grant"),
            Row(split: false, ax: false, sinceLaunch: false, expected: .none, label: "before 27.3, nothing granted")
        ]
        for row in rows {
            XCTAssertEqual(
                KeyAccess.resolve(
                    splitPermissions: row.split, axTrusted: row.ax, postAccess: row.post,
                    heardEvent: row.heard, trustedSinceLaunch: row.sinceLaunch),
                row.expected, row.label)
        }
    }
}
