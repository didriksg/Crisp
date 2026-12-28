import SwiftUI

// Brightness Control row in Advanced Settings > Displays: Hardware (DDC backlight) or Software (gamma table).
// Some monitors ack writes and ignore them, or stop answering, and no probe can tell, so the user chooses,
// saved per display (docs/brightness-notes.md). Shows Software also when Crisp fell back itself; Keep saves
// that, Hardware retries. See BrightnessControlRoute.

struct BrightnessControlPicker: View {
    @ObservedObject var display: DisplayInfo
    @State private var routeChanges = 0

    var body: some View {
        _ = routeChanges
        let row = BrightnessService.shared.brightnessControlRow(for: display)
        return Group {
            if row.visible {
                CenteredRow(title: "Brightness Control", detail: Text(caption(row))) {
                    if row.fallback {
                        Button("Keep") { BrightnessService.shared.setBrightnessControl(.software, for: display) }
                    }
                    Picker("Brightness Control", selection: Binding(
                        get: { row.shown },
                        set: { BrightnessService.shared.setBrightnessControl($0, for: display) }
                    )) {
                        Text("Hardware").tag(BrightnessControlRoute.hardware)
                            .selectionDisabled(!row.hardwareSelectable)
                        Text("Software").tag(BrightnessControlRoute.software)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                // Only on the backlight: the software route dims the whole range anyway.
                if row.shown == .hardware {
                    CenteredRow(title: "Extra Dimming at Low Brightness",
                                detail: Text("Also darkens the picture near 0, past the monitor's own minimum.")) {
                        Toggle("Extra Dimming at Low Brightness", isOn: Binding(
                            get: { BrightnessService.shared.dimsLowBrightness(uuid: display.displayUUID) },
                            set: { BrightnessService.shared.setDimsLowBrightness($0, for: display) }
                        ))
                        .labelsHidden()
                        // Like CenteredToggle: without it a VoiceOver press does nothing.
                        .accessibilityAction {
                            let service = BrightnessService.shared
                            service.setDimsLowBrightness(!service.dimsLowBrightness(uuid: display.displayUUID), for: display)
                        }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: BrightnessService.routeChanged)) { _ in
            routeChanges += 1
        }
    }

    private func caption(_ row: BrightnessControlRoute.Row) -> LocalizedStringKey {
        if !row.hardwareSelectable { return "HDR is on, so the monitor sets its own backlight." }
        if row.fallback { return "The monitor stopped answering. Click to keep brightness in software." }
        return row.shown == .hardware
            ? "Changes the monitor's backlight."
            : "Darkens the picture. For a monitor that ignores brightness commands."
    }
}
