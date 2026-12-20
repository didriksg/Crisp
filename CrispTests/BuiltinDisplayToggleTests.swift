import XCTest

@MainActor
final class BuiltinDisplayToggleTests: XCTestCase {
    private let builtin = BuiltinDisplayToggle.Display(uuid: "builtin", isBuiltin: true)
    private let external = BuiltinDisplayToggle.Display(uuid: "external", isBuiltin: false)

    private func state(connected: [BuiltinDisplayToggle.Display] = [],
                       disconnected: [BuiltinDisplayToggle.Display] = [],
                       supported: Bool = true) -> BuiltinDisplayToggle.State {
        .init(isSupported: supported, connected: connected, disconnected: disconnected)
    }

    func testAction() {
        let unknown = BuiltinDisplayToggle.Display(uuid: "unknown", isBuiltin: nil)
        let cases: [(BuiltinDisplayToggle.State, BuiltinDisplayToggle.Action, String)] = [
            (state(connected: [external, builtin]), .disconnect("builtin"), "connected built-in, not the external"),
            (state(connected: [external], disconnected: [external, builtin]), .reconnect("builtin"), "saved record, no live entry"),
            (state(connected: [builtin, external], disconnected: [builtin]), .reconnect("builtin"), "saved record wins while it reappears"),
            (state(connected: [external], disconnected: [external, unknown]), .notFound, "no built-in, legacy record not taken for one"),
            (state(connected: [builtin], disconnected: [builtin], supported: false), .unsupported, "unsupported Mac")
        ]
        for (state, expected, why) in cases {
            XCTAssertEqual(BuiltinDisplayToggle.action(for: state), expected, why)
        }
    }

    func testAvailability() {
        XCTAssertTrue(BuiltinDisplayToggle.isAvailable(in: state(connected: [external]), hasBattery: true),
                      "laptop with the lid closed")
        XCTAssertTrue(BuiltinDisplayToggle.isAvailable(in: state(disconnected: [builtin]), hasBattery: false),
                      "desktop with a disconnected built-in")
        XCTAssertFalse(BuiltinDisplayToggle.isAvailable(in: state(connected: [external]), hasBattery: false),
                       "desktop with externals only")
        XCTAssertFalse(BuiltinDisplayToggle.isAvailable(in: state(connected: [builtin], supported: false), hasBattery: true),
                       "unsupported Mac")
    }
}
