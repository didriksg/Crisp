import CoreGraphics
import Dispatch

/// Which software fallbacks a wake or connection caused. A monitor still training its link fails writes for
/// a moment and then answers again, so only those fallbacks are worth another write. A channel that died
/// mid-session, or timed out once, stays on software: each write to it can hang for seconds, and an I2C
/// transfer in flight around a wake is what froze Macs in #33.
struct DDCSettleLatch {
    /// The failures seen all landed within 2.2 s of a wake, or about 3 s of a connection; one write to a dead
    /// channel takes about 6 s.
    static let window: Double = 5

    private var settleStart: [CGDirectDisplayID: DispatchTime] = [:]
    private var retryable: Set<CGDirectDisplayID> = []

    /// A fallback from before this wake is not this wake's doing.
    mutating func woke(_ displayID: CGDirectDisplayID, at now: DispatchTime = .now()) {
        settleStart[displayID] = now
        retryable.remove(displayID)
    }

    /// Keeps a fallback the running wake caused: the wake's own refresh can report a changed channel.
    mutating func connected(_ displayID: CGDirectDisplayID, at now: DispatchTime = .now()) {
        settleStart[displayID] = now
    }

    mutating func removed(_ displayID: CGDirectDisplayID) {
        retryable.remove(displayID)
    }

    /// `latched`: this failure is the one that moved the display to software. `timedOut`: the channel did not
    /// ack at all, which ends the retries.
    mutating func writeFailed(
        _ displayID: CGDirectDisplayID, latched: Bool, timedOut: Bool, at now: DispatchTime = .now()
    ) {
        if timedOut {
            retryable.remove(displayID)
        } else if latched {
            if let start = settleStart[displayID], now < start + Self.window {
                retryable.insert(displayID)
            } else {
                retryable.remove(displayID)
            }
        }
    }

    func mayRetry(_ displayID: CGDirectDisplayID) -> Bool {
        retryable.contains(displayID)
    }
}
