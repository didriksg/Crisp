import SwiftUI
import AppKit

/// Per-display explicit HDR toggle: switches an HDR-capable external monitor
/// between SDR and HDR mode. Rendered only for eligible externals (see
/// BrightnessBoostService.isEligibleForHDRToggle); the built-in panel never
/// shows this row, matching System Settings.
struct HDRToggleView: View {
    @ObservedObject var display: DisplayInfo
    /// Plain form switch for Advanced Settings instead of the panel row.
    var inForm = false
    @State private var isOn: Bool = false
    /// A user HDR request not yet settled by setHDRPreference. Resyncs are
    /// skipped while it's in flight, so an unrelated reconfiguration can't
    /// overwrite the pending request with stale state.
    @State private var requestInFlight = false

    var body: some View {
        if BrightnessBoostService.shared.isEligibleForHDRToggle(display) {
            // The request rides on the binding's setter, which only a click calls.
            // An onChange handler also ran for the resyncs below: a guard flag set
            // around them was already cleared when it ran, so opening the page
            // could switch HDR (#384).
            SettingSwitchRow(inForm: inForm, icon: "tv.fill", color: .purple, label: "HDR",
                             isOn: Binding(get: { isOn }, set: request))
            .onAppear { resyncFromLiveState() }
            // HDR can change outside Crisp (System Settings, auto-boost
            // teardown) while the panel is open; every flip fires a
            // reconfiguration, so re-read live state then.
            .onReceive(
                NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
                    .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            ) { _ in
                resyncFromLiveState()
            }
        }
    }

    private func request(_ newValue: Bool) {
        isOn = newValue
        guard newValue != BrightnessBoostService.shared.isHDREnabled(for: display) else { return }
        requestInFlight = true
        Task { @MainActor in
            _ = await BrightnessBoostService.shared.setHDRPreference(newValue, for: display)
            // Read back the live state rather than trust newValue:
            // this both confirms success and is the quiet revert
            // on failure, per the spec: no dialogs.
            isOn = BrightnessBoostService.shared.isHDREnabled(for: display)
            requestInFlight = false
        }
    }

    private func resyncFromLiveState() {
        guard !requestInFlight else { return }
        isOn = BrightnessBoostService.shared.isHDREnabled(for: display)
    }
}
