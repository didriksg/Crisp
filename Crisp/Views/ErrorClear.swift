import Foundation

/// Runs `clear` once the 3 s an inline error stays on screen are up.
@MainActor
func clearErrorLater(_ clear: @escaping @MainActor () -> Void) {
    Task { @MainActor in
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        clear()
    }
}
