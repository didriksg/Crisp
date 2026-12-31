import SwiftUI

struct OLEDProtectionRow: View {
    @ObservedObject var service: OLEDProtection

    @State private var showingHelp = false

    private var modeHelp: String {
        let activity = String(localized: "Activity uses pointer and keyboard focus without screen capture. Videos may dim.")
        let visual = String(localized: "Visual ignores a still pointer. It checks the image every 5 seconds. Screen Recording required.")
        return activity + "\n\n" + visual
    }

    var body: some View {
        HStack {
            MenuItemIcon(systemName: "circle.lefthalf.filled", color: .indigo, active: service.enabled)
            Text("OLED Protection")
            Button {
                showingHelp.toggle()
            } label: {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(showingHelp ? "" : modeHelp)
            .accessibilityLabel("Detection")
            .accessibilityHint(Text(modeHelp))
            .popover(isPresented: $showingHelp, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Detection").font(.headline)
                    Text(modeHelp).fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: 260, alignment: .leading)
                .padding(14)
            }
            Spacer()
            Menu {
                if service.enabled && service.suspended {
                    Text("Protection suspended")
                }
                if service.enabled && service.visual && service.failed {
                    Button("Check Screen Recording access") { service.requestAccess() }
                }
                Picker("Detection", selection: Binding(get: { service.visual }, set: service.setVisual)) {
                    Text("Activity").tag(false)
                    Text("Visual (Screen Recording)").tag(true)
                }
                Picker("Blackout after", selection: $service.minutes) {
                    ForEach([1, 2, 5, 10, 15, 30], id: \.self) { value in
                        Text("\(value) min").tag(value)
                    }
                }
                Text("Last 30 seconds at 30%")
                Divider()
                Button {
                    service.togglePause()
                } label: {
                    if service.paused { Text("Resume") } else { Text("Pause for 30 minutes") }
                }
                .disabled(!service.enabled || service.suspended || service.failed)
                Button("Black out now") { service.cover() }
                    .disabled(!service.enabled || service.suspended || service.failed || service.paused)
            } label: {
                Image(systemName: service.failed && service.enabled ? "exclamationmark.triangle" : "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel("OLED Protection")
            .fixedSize()
            Toggle("OLED Protection", isOn: Binding(get: { service.enabled }, set: service.setEnabled))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
    }
}
