import XCTest

final class KeyPressAnswerTests: XCTestCase {
    /// The press went to macOS after the wait, so the main thread must not also act on it.
    func testLatePressLeftToMacOSIsNotActedOnLater() {
        let answer = KeyPressAnswer()
        var late = false
        XCTAssertFalse(answer.wait(timeout: 0.01, lateAnswer: false) { late = true })
        XCTAssertTrue(late)
        XCTAssertEqual(answer.begin(), .nothing)
    }

    /// The press was taken after the wait, so the main thread must act on it: no event is left to pass on.
    func testLatePressThatWasTakenIsActedOnLater() {
        let answer = KeyPressAnswer()
        XCTAssertTrue(answer.wait(timeout: 0.01, lateAnswer: true) {})
        XCTAssertEqual(answer.begin(), .act)
    }

    /// Once the main thread has started, the tap thread gets its answer even when that takes longer than the wait.
    func testMainThreadThatStartedInTimeIsWaitedFor() {
        for consumed in [true, false] {
            let answer = KeyPressAnswer()
            XCTAssertEqual(answer.begin(), .answer)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { answer.finish(consumed: consumed) }
            XCTAssertEqual(answer.wait(timeout: 0.01, lateAnswer: !consumed) { XCTFail("not late") }, consumed)
        }
    }
}
