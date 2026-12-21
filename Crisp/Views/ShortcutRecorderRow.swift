import SwiftUI
import os.log

/// Same category as HotkeyService so one log stream shows the whole chain.
private let recorderLog = Logger(subsystem: "com.crisp.app", category: "hotkey")

/// Record-in-place shortcut row for Settings and the preset form (#61). Tapping toggles recording; a local
/// keyDown monitor captures the next valid combo, Esc cancels. All hotkeys are suspended while recording.
/// Settings commits at once; the preset form holds the value until Save.
struct ShortcutRecorderRow: View {
    let label: String
    @Binding var shortcut: KeyboardShortcut?
    var leadingInset: CGFloat = 0
    var horizontalPadding: CGFloat = 12
    /// False in the Advanced Settings window, where a panel close must not cancel a recording.
    var stopsOnPanelClose = true
    @State private var isRecording = false
    @State private var monitor: Any? = nil
    @State private var isHovered = false
    /// Identity for the takeover notification, so this row ignores its own post (see startRecording).
    @State private var rowID = UUID()

    var body: some View {
        HStack(spacing: 6) {
            Text(LocalizedStringKey(label))
                .font(.body)
                // The name, not the row: Remove Shortcut stays its own element.
                .rowButton(toggleRecording)
            Spacer()
            if isRecording {
                Text("Type shortcut… (Esc to cancel)")
                    .font(.caption)
                    .foregroundColor(.accentColor)
            } else if let shortcut {
                Text(verbatim: shortcut.display)
                    .font(.callout)
                    .foregroundColor(.secondaryReadable)
                Button {
                    self.shortcut = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove Shortcut")
            } else {
                Text("Record Shortcut")
                    .font(.caption)
                    .foregroundColor(.secondaryReadable)
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.leading, leadingInset)
        .padding(.vertical, 3)
        .menuRowHover(isHovered)
        .contentShape(Rectangle())
        .onTapGesture {
            guard PanelOpenGuard.allowsActivation else { return }
            toggleRecording()
        }
        .onHover { isHovered = $0 }
        .onReceive(NotificationCenter.default.publisher(for: .crispPanelDidClose)) { _ in
            // The panel resigns key on close; an in-flight recording can't finish.
            if stopsOnPanelClose { stopRecording() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .crispStopShortcutRecording)) { note in
            // The preset form is committing or closing (nil object), or another row is taking over. Skip our
            // own takeover post: SwiftUI can deliver it back after the monitor is installed.
            if note.object as? UUID != rowID { stopRecording() }
        }
        // An inactive app gets no key events, so the recording could not end and every hotkey stayed suspended.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            stopRecording()
        }
        // The preset form unmounts on Save/Cancel; don't leak the monitor.
        .onDisappear { stopRecording() }
    }

    private func toggleRecording() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        guard monitor == nil else { return }
        // One recording at a time: stop any other first, tagged with our id, or SwiftUI delivering it back
        // would cancel this recording.
        NotificationCenter.default.post(name: .crispStopShortcutRecording, object: rowID)
        isRecording = true
        HotkeyService.shared.beginSuspension()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            recorderLog.info("recorder keyDown: code \(event.keyCode)")
            if event.keyCode == 53 {  // kVK_Escape cancels
                stopRecording()
                return nil
            }
            let label = KeyboardShortcut.keyLabel(
                keyCode: event.keyCode, characters: event.charactersIgnoringModifiers)
            if let recorded = KeyboardShortcut(
                keyCode: event.keyCode, nsModifierFlags: event.modifierFlags.rawValue,
                keyLabel: label) {
                shortcut = recorded
                stopRecording()
            }
            return nil
        }
        recorderLog.info("recording started: \(label, privacy: .public)")
    }

    private func stopRecording() {
        guard monitor != nil else { return }
        recorderLog.info("recording stopped: \(label, privacy: .public)")
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isRecording = false
        HotkeyService.shared.endSuspension()
    }
}
