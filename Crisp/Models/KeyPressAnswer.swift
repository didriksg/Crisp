import Foundation

/// The main thread's answer to one key press, for the key tap's own thread. The tap thread waits a short
/// time for it. If the main thread has not started by then, the tap thread answers by itself, and the main
/// thread acts later only when that answer was to take the press. See
/// docs/best-practice/event-tap-threading.md.
final class KeyPressAnswer: @unchecked Sendable {
    private enum State { case pending, takenLate, deciding, abandoned, decided(Bool) }

    /// What the main thread does with the press when it gets to it.
    enum Start {
        /// The tap thread waits: decide, and call `finish`.
        case answer
        /// The tap thread took the press without an answer: act on it, there is no event to pass on.
        case act
        /// The press went to macOS: do nothing.
        case nothing
    }

    private let condition = NSCondition()
    private var state = State.pending

    /// Main thread, before it acts on the press.
    func begin() -> Start {
        condition.withLock {
            switch state {
            case .pending:
                state = .deciding
                return .answer
            case .takenLate:
                return .act
            default:
                return .nothing
            }
        }
    }

    /// Main thread, after `begin()` returned `.answer`. `consumed` is whether Crisp takes the press.
    func finish(consumed: Bool) {
        condition.withLock {
            state = .decided(consumed)
            condition.broadcast()
        }
    }

    /// Tap thread. Whether Crisp takes the press. When the main thread has not started within `timeout`,
    /// the answer is `lateAnswer`: false leaves the press to macOS and the main thread then does nothing,
    /// true takes it and the main thread acts when it gets there. `onLate` runs before the main thread can
    /// start. Once the main thread has started, this waits for its answer with no limit: the press is then
    /// Crisp's to answer, and passing it on too would step two things.
    func wait(timeout: TimeInterval, lateAnswer: Bool, onLate: () -> Void) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        return condition.withLock {
            while true {
                switch state {
                case .decided(let consumed):
                    return consumed
                case .abandoned:
                    return false
                case .takenLate:
                    return true
                case .deciding:
                    condition.wait()
                case .pending:
                    if !condition.wait(until: deadline), case .pending = state {
                        state = lateAnswer ? .takenLate : .abandoned
                        onLate()
                        return lateAnswer
                    }
                }
            }
        }
    }
}
