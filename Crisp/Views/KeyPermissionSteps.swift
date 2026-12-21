import SwiftUI

/// The macOS 27.3 steps for the brightness and volume keys (#365), in the panel and in Advanced Settings.
struct KeyPermissionSteps: View {
    let inForm: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("To finish in System Settings:")
            Text("1. Click +, then choose Crisp under Recently Requested.")
            Text("2. Click Override System Protections, then OK on each row.")
            Text("Choose Apps does not work for the keys.")
                .foregroundStyle(.secondary)
            Button("Open System Settings") { BrightnessKeyService.openSettings() }
                .padding(.top, 2)
        }
        .font(inForm ? .subheadline : .caption)
        .fixedSize(horizontal: false, vertical: true)
    }
}
