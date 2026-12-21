import Foundation

/// Some monitors answer no DDC reads while the link comes back. Brightness, volume and input
/// share a failure counter, so even two early probes can quarantine the whole channel.
struct DDCWakeDelay {
    @MainActor static var shared = DDCWakeDelay(seconds: UserDefaults.standard.double(forKey: "crisp.ddcWakeDelaySeconds"))

    enum InputRead { case current, capabilities }
    enum Control: CaseIterable { case brightness, volume }
    enum Result: Sendable { case skipped, answered, failed }
    typealias Report = @Sendable (Result) -> Void

    /// One recovery per physical display. A disabled control consumes no attempts.
    struct Recovery {
        static let offsets = [0, 3, 9]
        private(set) var pending: Set<Control> = [.brightness, .volume]
        private var attempted = false
        private var answered = false
        var canReadInput: Bool { answered || !attempted }

        mutating func record(_ result: Result, for control: Control) {
            if result != .failed { pending.remove(control) }
            if result != .skipped { attempted = true }
            if result == .answered { answered = true }
        }
    }

    let seconds: TimeInterval
    private(set) var generation: UInt64 = 0
    private(set) var isDeferring = false
    private var recovering: Set<String> = []
    private var inputs: [String: Set<InputRead>] = [:]

    init(seconds: TimeInterval) {
        self.seconds = seconds.isFinite && seconds > 0 ? min(seconds, 60) : 0
    }

    /// A display can reappear before the first wake notification.
    mutating func willSleep() {
        guard seconds > 0 else { return }
        generation &+= 1
        isDeferring = true
        recovering.removeAll()
        inputs.removeAll()
    }

    /// A full wake can post both notifications. Only the last timer may release the reads.
    mutating func didWake() -> UInt64? {
        guard seconds > 0 else { return nil }
        generation &+= 1
        isDeferring = true
        recovering.removeAll()
        return generation
    }

    func holdsReads(for uuid: String) -> Bool {
        isDeferring || recovering.contains(uuid)
    }

    /// Keep input reads on demand. Retain the UUID only, since the ID can change hands at wake.
    mutating func deferInput(_ read: InputRead, for uuid: String) -> Bool {
        guard holdsReads(for: uuid) else { return false }
        inputs[uuid, default: []].insert(read)
        return true
    }

    mutating func beginRecovery(_ wake: UInt64, displays: Set<String>) -> Bool {
        guard isDeferring, wake == generation else { return false }
        isDeferring = false
        recovering = displays
        inputs = inputs.filter { displays.contains($0.key) }
        return true
    }

    mutating func finish(_ wake: UInt64, for uuid: String) -> Set<InputRead>? {
        guard wake == generation, recovering.remove(uuid) != nil else { return nil }
        return inputs.removeValue(forKey: uuid) ?? []
    }
}
