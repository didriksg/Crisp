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

    func testConnectionRefusalIsReturnedWithoutTryingAnotherDisplay() async {
        enum Refusal: Error { case lastActiveDisplay }
        var attempted: [BuiltinDisplayToggle.Action] = []
        let result: Result<Void, Refusal> = await BuiltinDisplayToggle.run(
            in: DisplayConnectionQueue(), state: { self.state(connected: [self.builtin]) },
            perform: { action in
                attempted.append(action)
                return .failure(.lastActiveDisplay)
            }
        )

        XCTAssertEqual(attempted, [.disconnect("builtin")])
        guard case .failure(.lastActiveDisplay) = result else { return XCTFail("Connection refusal was lost") }
    }

    func testToggleReadsStateAfterEarlierConnectionChangeFinishes() async {
        let queue = DisplayConnectionQueue()
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let toggleStarted = AsyncStream<Void>.makeStream()
        var connected = true
        let earlier = Task {
            await queue.run {
                started.continuation.yield(())
                for await _ in release.stream { break }
                connected = false
            }
        }
        for await _ in started.stream { break }
        let toggle = Task {
            toggleStarted.continuation.yield(())
            return await BuiltinDisplayToggle.run(in: queue, state: {
                self.state(connected: connected ? [self.builtin] : [], disconnected: connected ? [] : [self.builtin])
            }, perform: { $0 })
        }
        for await _ in toggleStarted.stream { break }
        release.continuation.yield(())

        await earlier.value
        let action = await toggle.value
        XCTAssertEqual(action, .reconnect("builtin"))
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
