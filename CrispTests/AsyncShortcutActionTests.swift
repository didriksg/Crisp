import XCTest

@MainActor
final class AsyncShortcutActionTests: XCTestCase {
    func testSameTurnPressesDoNotEnqueueRepeatedChanges() async {
        let action = AsyncShortcutAction()
        var calls = 0
        let first = action.run { calls += 1 }
        let second = action.run { calls += 1 }

        XCTAssertNotNil(first)
        XCTAssertNil(second)
        await first?.value
        await second?.value
        XCTAssertEqual(calls, 1)
    }

    func testPressDuringAnOperationIsIgnored() async {
        let action = AsyncShortcutAction()
        var calls = 0
        let first = action.run {
            calls += 1
            await Task.yield()
            let repeated = action.run { calls += 1 }
            XCTAssertNil(repeated)
            await repeated?.value
        }

        await first?.value
        XCTAssertEqual(calls, 1)
    }

    func testNewPressIsAcceptedAfterTheOperationFinishes() async {
        let action = AsyncShortcutAction()
        var calls = 0
        let first = action.run { calls += 1 }
        await first?.value

        let next = action.run { calls += 1 }

        XCTAssertNotNil(next)
        await next?.value
        XCTAssertEqual(calls, 2)
    }
}
