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

    func testConnectedBuiltinIsSelectedInsteadOfAnExternal() {
        XCTAssertEqual(BuiltinDisplayToggle.action(for: state(connected: [external, builtin])), .disconnect("builtin"))
    }

    func testDisconnectedBuiltinIsReconnectedWithoutALiveDisplayEntry() {
        XCTAssertEqual(BuiltinDisplayToggle.action(for: state(connected: [external], disconnected: [external, builtin])),
                       .reconnect("builtin"))
    }

    func testSavedDisconnectWinsWhileTheBuiltinIsReappearing() {
        XCTAssertEqual(BuiltinDisplayToggle.action(for: state(connected: [builtin, external], disconnected: [builtin])),
                       .reconnect("builtin"))
    }

    func testExternalOnlySetupHasNoTarget() {
        XCTAssertEqual(BuiltinDisplayToggle.action(for: state(connected: [external], disconnected: [external])), .notFound)
    }

    func testUnknownLegacyDisplayIsNotMistakenForTheBuiltin() {
        let unknown = BuiltinDisplayToggle.Display(uuid: "unknown", isBuiltin: nil)
        XCTAssertEqual(BuiltinDisplayToggle.action(for: state(disconnected: [unknown])), .notFound)
    }

    func testNoDisplaysHasNoTarget() {
        XCTAssertEqual(BuiltinDisplayToggle.action(for: state()), .notFound)
    }

    func testUnsupportedPlatformCannotDisconnectOrReconnect() {
        XCTAssertEqual(BuiltinDisplayToggle.action(for: state(connected: [builtin], disconnected: [builtin], supported: false)),
                       .unsupported)
    }

    func testShortcutIsUnavailableOnUnsupportedHardwareEvenWithABuiltin() {
        XCTAssertFalse(BuiltinDisplayToggle.isAvailable(
            in: state(connected: [builtin], disconnected: [builtin], supported: false), hasBattery: true
        ))
    }

    func testShortcutRemainsAvailableOnALaptopWithNoEnumeratedBuiltin() {
        XCTAssertTrue(BuiltinDisplayToggle.isAvailable(in: state(connected: [external]), hasBattery: true))
    }

    func testShortcutIsUnavailableOnAnExternalOnlyDesktop() {
        XCTAssertFalse(BuiltinDisplayToggle.isAvailable(
            in: state(connected: [external], disconnected: [external]), hasBattery: false
        ))
    }

    func testShortcutIsAvailableForADesktopBuiltinWhetherConnectedOrDisconnected() {
        XCTAssertTrue(BuiltinDisplayToggle.isAvailable(in: state(connected: [builtin]), hasBattery: false))
        XCTAssertTrue(BuiltinDisplayToggle.isAvailable(in: state(disconnected: [builtin]), hasBattery: false))
    }

    // Tests error propagation only; the physical service owns the last-display guard.
    func testOperationFailureIsPropagatedWithoutRetry() async {
        enum Refusal: Error { case refused }
        var attempted: [BuiltinDisplayToggle.Action] = []
        let result: Result<Void, Refusal> = await BuiltinDisplayToggle.run(
            in: DisplayConnectionQueue(), state: { self.state(connected: [self.builtin]) },
            perform: { action in
                attempted.append(action)
                return .failure(.refused)
            }
        )

        XCTAssertEqual(attempted, [.disconnect("builtin")])
        guard case .failure(.refused) = result else { return XCTFail("Connection refusal was lost") }
    }

    func testToggleReadsStateAfterEarlierConnectionChangeFinishes() async {
        let queue = DisplayConnectionQueue()
        let started = XCTestExpectation(description: "Earlier connection change started")
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let toggleStarted = XCTestExpectation(description: "Toggle submitted to the connection queue")
        let finished = XCTestExpectation(description: "Queued toggle finished")
        var connected = true
        var selected: BuiltinDisplayToggle.Action?
        let earlier = Task {
            await queue.run {
                started.fulfill()
                for await _ in release.stream { break }
                connected = false
            }
        }
        defer { earlier.cancel() }
        guard await XCTWaiter.fulfillment(of: [started], timeout: 2) == .completed else {
            return XCTFail("Earlier connection change did not start")
        }
        let toggle = Task {
            toggleStarted.fulfill()
            selected = await BuiltinDisplayToggle.run(in: queue, state: {
                self.state(connected: connected ? [self.builtin] : [], disconnected: connected ? [] : [self.builtin])
            }, perform: { $0 })
            finished.fulfill()
        }
        defer { toggle.cancel() }
        guard await XCTWaiter.fulfillment(of: [toggleStarted], timeout: 2) == .completed else {
            return XCTFail("Toggle was not submitted")
        }
        release.continuation.finish()

        guard await XCTWaiter.fulfillment(of: [finished], timeout: 2) == .completed else {
            return XCTFail("Queued toggle did not finish")
        }
        XCTAssertEqual(selected, .reconnect("builtin"))
    }

    func testNextToggleUsesTheNewConnectionState() async {
        let queue = DisplayConnectionQueue()
        var connected = true
        var actions: [BuiltinDisplayToggle.Action] = []
        for _ in 0..<2 {
            await BuiltinDisplayToggle.run(in: queue, state: {
                self.state(connected: connected ? [self.builtin] : [], disconnected: connected ? [] : [self.builtin])
            }, perform: { action in
                actions.append(action)
                connected.toggle()
            })
        }

        XCTAssertEqual(actions, [.disconnect("builtin"), .reconnect("builtin")])
    }
}
