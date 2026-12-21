import Foundation
import IOKit.pwr_mgt

// ponytail: session-only. Persist across launches if asked; a few lines here.
/// Holds an IOKit power assertion that keeps the display (and so the system) awake, or only the system with
/// Keep Displays On off (#344). Session-only; the assertion releases on exit, so quitting can never strand
/// the Mac awake.
@MainActor
final class KeepAwakeService: ObservableObject {
    static let shared = KeepAwakeService()
    private init() {}

    @Published private(set) var isActive = false
    @Published private(set) var duration = KeepAwakeDuration.untilTurnedOff
    @Published private(set) var until: Date?
    private var assertionID: IOPMAssertionID = 0
    private var expiry: Timer?

    /// True when a configuration profile sets `crisp.disableKeepAwake`; managed values outrank the user's
    /// own. The Tools row is hidden, not greyed (#70).
    static var isDisabledByPolicy: Bool {
        UserDefaults.standard.bool(forKey: "crisp.disableKeepAwake")
    }

    func setActive(_ on: Bool) {
        guard on != isActive else { return }
        clearLimit()
        if on {
            guard !Self.isDisabledByPolicy, createAssertion() else { return }
            isActive = true
        } else {
            if assertionID != 0 {
                IOPMAssertionRelease(assertionID)
                assertionID = 0
            }
            isActive = false
        }
    }

    /// Turns Keep Awake on if needed with `duration` as the limit. One timer at the end time, no ticking:
    /// the row shows the end time.
    func start(_ duration: KeepAwakeDuration) {
        setActive(true)
        guard isActive else { return }
        clearLimit()
        self.duration = duration
        guard let seconds = duration.seconds else { return }
        let end = Date().addingTimeInterval(seconds)
        until = end
        // A fire date, not an interval, so a Mac that slept past the end time turns it off at wake.
        let timer = Timer(fire: end, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.setActive(false) }
        }
        RunLoop.main.add(timer, forMode: .common)
        expiry = timer
    }

    /// Swaps the held assertion, the new one first so the Mac is never without one; the time limit stays.
    func displaysOnChanged() {
        guard isActive else { return }
        let old = assertionID
        if createAssertion() { IOPMAssertionRelease(old) }
    }

    private func createAssertion() -> Bool {
        let type = SettingsService.shared.keepAwakeDisplaysOn
            ? kIOPMAssertionTypePreventUserIdleDisplaySleep : kIOPMAssertionTypePreventUserIdleSystemSleep
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            type as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Crisp Keep Awake" as CFString,
            &id)
        guard result == kIOReturnSuccess else { return false }
        assertionID = id
        return true
    }

    private func clearLimit() {
        expiry?.invalidate()
        expiry = nil
        until = nil
        duration = .untilTurnedOff
    }
}
