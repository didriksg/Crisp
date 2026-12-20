import SwiftUI
import AppKit

/// Per-display "Extra Brightness" toggle: unlocks the brightness slider beyond
/// 100% by engaging the EDR upscaling overlay. Rendered only for displays that
/// can actually boost (built-in XDR panels, HDR-capable externals). For an
/// external in SDR mode, enabling also switches the monitor into HDR mode.
struct ExtraBrightnessView: View {
    @ObservedObject var display: DisplayInfo
    /// Plain form switch for Advanced Settings instead of the panel row.
    var inForm = false
    @State private var isOn: Bool = false

    var body: some View {
        if BrightnessBoostService.shared.isEligible(display) {
            // The request rides on the binding's setter, which only a click calls,
            // not on onChange, which also ran for the resyncs below and switched
            // Extra Brightness on again at every page open (#384).
            SettingSwitchRow(inForm: inForm, icon: "sun.max.fill", color: .yellow,
                             label: "Extra Brightness", isOn: Binding(get: { isOn }, set: request))
            .onAppear { isOn = BrightnessBoostService.shared.isEnabled(for: display) }
            // The service can silently disable boost (BrightnessBoostService.headroomLossPolls).
            // Re-read on every panel open so the toggle doesn't go stale.
            .onReceive(NotificationCenter.default.publisher(for: .crispPanelDidOpen)) { _ in
                isOn = BrightnessBoostService.shared.isEnabled(for: display)
            }
            // Catches the same auto-disable while the panel stays open, once
            // maxBrightness collapses back to 100.
            .onChange(of: display.maxBrightness) { _, newValue in
                guard isOn, newValue <= 100.5, !BrightnessBoostService.shared.isEnabled(for: display) else { return }
                isOn = false
            }
        }
    }

    private func request(_ newValue: Bool) {
        isOn = newValue
        Task { @MainActor in
            // Quiet revert, per the spec: no dialogs.
            if !(await BrightnessBoostService.shared.setEnabled(newValue, for: display)) { isOn = false }
        }
    }
}
