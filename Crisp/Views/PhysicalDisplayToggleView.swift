import SwiftUI
import CoreGraphics

/// Per-display "Disconnect Display" (Apple Silicon only). On the last viewable screen the row stays, dimmed,
/// and says why (it was hidden before, with nothing to say so). The display then appears in
/// ReconnectDisplaysSection.
struct DisconnectDisplayRow: View {
    @ObservedObject var display: DisplayInfo
    @EnvironmentObject var displayManager: DisplayManager
    @ObservedObject private var service = PhysicalDisplayToggleService.shared
    @State private var isHovered = false
    @State private var busy = false
    @State private var errorMessage: String?

    var body: some View {
        let refused = service.wouldLeaveNoActiveDisplay(display.displayID)
        // A virtual display is not the "only active display" the line names, so its row hides as before.
        if service.isSupported, !(refused && VirtualDisplayService.shared.isVirtualDisplay(display.displayID)) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    MenuItemIcon(systemName: "rectangle.slash", color: .orange, active: false)
                    Text("Disconnect Display")
                        .font(.body)
                    Spacer()
                    if busy {
                        ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 3)
                .menuRowHover(isHovered && !refused)
                .onHover { isHovered = $0 }
                .contentShape(Rectangle())
                .onTapGesture(perform: disconnect)
                .rowButton(disconnect)
                .disabled(refused)
                .opacity(refused ? 0.4 : 1)

                // Outlives a replug and reboot (PhysicalDisplayToggleService.reconcile); nothing else shows
                // the state, so say it here.
                Text(refused ? "The only active display can't be disconnected." as LocalizedStringKey
                     : "Stays disconnected until you reconnect it here.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)

                if let msg = errorMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundColor(.red)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                }
            }
        }
    }

    private func disconnect() {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        Task { @MainActor in
            let result = await service.disconnect(display)
            displayManager.refreshDisplays()
            if case .failure(let err) = result {
                errorMessage = err.description
                clearErrorLater { [shown = errorMessage] in if errorMessage == shown { errorMessage = nil } }
            }
            busy = false
        }
    }
}

/// "Disconnected" section: disconnected displays still plugged in, each with a Reconnect action.
struct ReconnectDisplaysSection: View {
    @EnvironmentObject var displayManager: DisplayManager
    @ObservedObject private var service = PhysicalDisplayToggleService.shared
    @ObservedObject private var settings = SettingsService.shared
    @State private var busyUUIDs: Set<String> = []

    var body: some View {
        if settings.showConnectionSwitches {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(service.reconnectable) { DisconnectedSwitchRow(record: $0) }
            }
        } else if !service.reconnectable.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("Disconnected")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 2)

                ForEach(service.reconnectable) { record in
                    DisconnectedDisplayRow(
                        record: record,
                        busy: busyUUIDs.contains(record.uuid),
                        onReconnect: { reconnect(record) }
                    )
                }
            }
        }
    }

    private func reconnect(_ record: PhysicalDisplayToggleService.DisconnectedDisplay) {
        guard !busyUUIDs.contains(record.uuid) else { return }
        busyUUIDs.insert(record.uuid)
        Task { @MainActor in
            _ = await InputSwitchService.shared.reconnect(uuid: record.uuid)
            displayManager.refreshDisplays()
            busyUUIDs.remove(record.uuid)
        }
    }
}

/// A disconnected-display row, tappable to reconnect like the Wi-Fi menu, with a "Reconnect" hint always
/// visible.
private struct DisconnectedDisplayRow: View {
    let record: PhysicalDisplayToggleService.DisconnectedDisplay
    let busy: Bool
    let onReconnect: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            // Dim while inactive; brightens on hover to cue that a click reconnects.
            HStack(spacing: 8) {
                MenuItemIcon(systemName: "rectangle.slash", color: .secondary, active: false)
                VStack(alignment: .leading, spacing: 1) {
                    Text(record.name).font(.body).lineLimit(1)
                    Text(verbatim: "\(record.width)×\(record.height)")
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
            .opacity(isHovered ? 1 : 0.6)

            Spacer()

            if busy {
                ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
            } else {
                // Liquid-Glass accent capsule; the whole row is the tap target.
                Text("Reconnect")
                    .font(.caption).fontWeight(.medium)
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(Color.accentColor.opacity(isHovered ? 0.22 : 0.12))
                    )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .menuRowHover(isHovered)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture {
            guard !busy else { return }
            onReconnect()
        }
        .rowButton {
            guard !busy else { return }
            onReconnect()
        }
        .accessibilityLabel("\(record.name), disconnected")
        .accessibilityHint("Reconnect this display")
    }
}

/// Last failed switch change per display UUID, shown under its row for 3 s. Kept out of the rows' state: the
/// display change a disconnect makes rebuilds the rows and would lose it.
@MainActor
final class ConnectionErrors: ObservableObject {
    static let shared = ConnectionErrors()
    @Published private(set) var messages: [String: String] = [:]

    func show(_ message: String, for uuid: String) {
        messages[uuid] = message
        clearErrorLater { [self] in
            if messages[uuid] == message { messages[uuid] = nil }
        }
    }

    func clear(_ uuid: String) { messages[uuid] = nil }
}

/// With Show Connection Switches on, a disconnected display gets a dimmed row with its switch off instead of
/// the Reconnect row (#103), after the live displays (it has no arrangement position).
struct DisconnectedSwitchRow: View {
    let record: PhysicalDisplayToggleService.DisconnectedDisplay
    @EnvironmentObject var displayManager: DisplayManager
    @ObservedObject private var errors = ConnectionErrors.shared
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(record.name)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text("Disconnected")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .opacity(0.5)
                Spacer()
                Toggle(isOn: Binding(get: { busy }, set: { if $0 { reconnect() } })) {
                    Text(verbatim: record.name)
                }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.regular)
                .disabled(busy)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)

            if let msg = errors.messages[record.uuid] {
                Text(msg)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 4)
            }
        }
        .padding(.top, 8)
    }

    private func reconnect() {
        guard PanelOpenGuard.allowsActivation, !busy else { return }
        busy = true
        errors.clear(record.uuid)
        Task { @MainActor in
            let result = await InputSwitchService.shared.reconnect(uuid: record.uuid)
            displayManager.refreshDisplays()
            if case .failure(let err) = result { errors.show(err.description, for: record.uuid) }
            busy = false
        }
    }
}
