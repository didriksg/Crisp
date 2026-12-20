import AppKit

/// Borderless key-capable panel for the menu bar UI (see CrispApp.swift for why
/// AppDelegate owns it instead of MenuBarExtra). All resize animation lives in
/// PanelCanvas (docs/panel-resize.md); the panel itself is just the shell.
final class MenuPanel: NSPanel {
    var onCancel: (() -> Void)?
    /// Cmd-, opens Advanced Settings (same path as the Settings row).
    var onOpenSettings: (() -> Void)?
    override var canBecomeKey: Bool { true }
    /// Crisp's own window that had the keyboard before the panel took it (Advanced
    /// Settings, an update window), or nil when it came from another app.
    private weak var previousKeyWindow: NSWindow?

    func takeKey() {
        previousKeyWindow = NSApp.isActive ? NSApp.keyWindow : nil
        makeKey()
    }

    /// A closed panel is only faded out, never ordered out (docs/DESIGN.md), so it stays
    /// key: after a close with the icon or Escape every key press went to the hidden
    /// panel until a click elsewhere. Gives the keyboard back to where it came from.
    func handBackKey() {
        guard isKeyWindow else { return }
        if let window = previousKeyWindow, window.isVisible, window !== self {
            window.makeKey()
        } else {
            NSApp.deactivate()
        }
    }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "," {
            onOpenSettings?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
