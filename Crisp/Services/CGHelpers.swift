import Foundation
import CoreGraphics
import ColorSync // CGDisplayCreateUUIDFromDisplayID

enum CGHelpers {

    /// Online displays, in CoreGraphics order; empty when the call fails.
    static func onlineDisplays() -> [CGDirectDisplayID] {
        displayList(CGGetOnlineDisplayList)
    }

    /// Active displays, in CoreGraphics order; empty when the call fails.
    static func activeDisplays() -> [CGDirectDisplayID] {
        displayList(CGGetActiveDisplayList)
    }

    private static func displayList(
        _ get: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
    ) -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard get(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard get(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// nil while the display is offline or disabled: CoreGraphics has no UUID for it then.
    static func uuidString(for displayID: CGDirectDisplayID) -> String? {
        guard let cfUUID = CGDisplayCreateUUIDFromDisplayID(displayID) else { return nil }
        return CFUUIDCreateString(nil, cfUUID.takeRetainedValue()) as String?
    }

    /// Runs a blocking call with a timeout, returning `fallback`; for CoreGraphics/WindowServer IPC that
    /// can hang.
    static func runWithTimeout<T: Sendable>(
        seconds: Double,
        fallback: T,
        operation: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { cont in
            let once = ResumeOnce()

            DispatchQueue.global(qos: .userInitiated).async {
                let result = operation()
                if once.claim() { cont.resume(returning: result) }
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                if once.claim() { cont.resume(returning: fallback) }
            }
        }
    }
}

/// Hands the continuation to whichever of the two closures gets there first. A captured
/// `var` reads as a race to the compiler even when a lock guards it, so it lives in here.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return false }
        resumed = true
        return true
    }
}
