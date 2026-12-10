/// A non-repeating shortcut must not enqueue another change while its previous press is
/// still being handled. Reserve it before starting the Task, including same-turn presses.
@MainActor
final class AsyncShortcutAction {
    private var isRunning = false

    @discardableResult
    func run(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !isRunning else { return nil }
        isRunning = true
        return Task { @MainActor in
            defer { isRunning = false }
            await operation()
        }
    }
}
