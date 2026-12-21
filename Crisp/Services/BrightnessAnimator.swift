import Foundation

// MARK: - BrightnessAnimator

/// Manages smooth brightness transitions for a single display.
/// Cancels any in-progress animation when a new one starts, so rapid presses stay responsive.
/// All methods must be called on the main thread.
final class BrightnessAnimator: @unchecked Sendable {
    private var timer: Timer?
    private var currentStep: Int = 0
    private var totalSteps: Int = 0
    private var startValue: Double = 0
    private var targetValue: Double = 0
    private var reportedTargetValue: Double = 0
    private var generation: UInt64 = 0
    private var stepHandler: ((Double, Bool) -> Void)?

    func cancel() {
        generation &+= 1
        timer?.invalidate()
        timer = nil
    }

    /// Monotonic token incremented on every cancel or new animation, so async
    /// read-backs from a superseded fade can be ignored.
    var currentGeneration: UInt64 { generation }

    /// The value a running fade is heading for (in the caller's reported domain,
    /// defaulting to `to`), nil while idle. A key repeat must step from this, not
    /// the value mid-fade, or a press partway through computes the same stop again.
    /// See BrightnessKeyService.
    var pendingTarget: Double? { timer == nil ? nil : reportedTargetValue }

    /// Refines the reported target of the active animation when an async
    /// read-back reveals a truer endpoint (e.g. macOS's nonlinear curve for a
    /// linear built-in fade). Ignored if the animation has ended or been replaced.
    func updatePendingTarget(_ value: Double, generation expected: UInt64) {
        guard timer != nil, generation == expected else { return }
        reportedTargetValue = value
    }

    /// `handler(value, isLast)` is called once per step on the main thread.
    /// Calling this cancels any previously running animation.
    func animate(
        from: Double,
        to: Double,
        reportedTarget: Double? = nil,
        steps: Int,
        duration: TimeInterval,
        handler: @escaping (Double, Bool) -> Void
    ) {
        cancel()

        // If from ≈ to, no animation needed, just apply final value.
        guard abs(to - from) > 0.001, steps > 1 else {
            handler(to, true)
            return
        }

        let clampedSteps = max(2, steps)
        currentStep = 0
        totalSteps = clampedSteps
        startValue = from
        targetValue = to
        reportedTargetValue = reportedTarget ?? to
        stepHandler = handler
        let interval = duration / Double(clampedSteps)

        // .common mode keeps the timer firing during event tracking (menu panel
        // open, scrolling); in .default mode it stalls and the fade looks ~10fps.
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            self.currentStep += 1
            let progress = Double(self.currentStep) / Double(self.totalSteps)
            // Ease-out curve: smoother deceleration at the end
            let eased = 1.0 - pow(1.0 - progress, 2.0)
            let value = self.startValue + (self.targetValue - self.startValue) * eased
            let isLast = self.currentStep >= self.totalSteps
            if isLast {
                t.invalidate()
                self.timer = nil
            }
            // Always pass the exact target on the last step to avoid floating-point drift.
            self.stepHandler?(isLast ? self.targetValue : value, isLast)
            if isLast { self.stepHandler = nil }
        }
        timer = t
        RunLoop.main.add(t, forMode: .common)
    }
}
