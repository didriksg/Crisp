import Foundation

/// Which disconnected display records belong in the panel's Reconnect list (#303, #339). Pure,
/// so desk shapes and fallbacks are unit-testable without IOKit hardware.
enum ReconnectableDisplays {
    /// One `IOMobileFramebuffer` entry's attachment signal. `productName` is nil for the built-in
    /// and for empty external framebuffer pipes.
    struct FramebufferNode: Equatable {
        let productName: String?
    }

    /// Attached external product names from `IOMobileFramebuffer` entries. nil when no framebuffer
    /// nodes exist at all (signal unavailable, not zero externals); `[]` when nodes exist but no
    /// external `ProductName`. USB product names count too: a Studio Display turned off by Crisp
    /// loses its framebuffer attributes but stays a USB device until the cable is pulled (#445).
    static func attachedProductNames(
        from nodes: [FramebufferNode], usbProductNames: [String] = []
    ) -> Set<String>? {
        guard !nodes.isEmpty else { return nil }
        return Set((nodes.compactMap(\.productName) + usbProductNames).filter { !$0.isEmpty })
    }

    /// Whether a disconnected record is offered for reconnect. The built-in always is.
    /// `attachedProductNames == nil` fails open, so an unknown registry layout never strands a
    /// display without a way back (#339). Otherwise a prefix match against an attached external's
    /// product name (macOS names identical monitors "Name (1)" and "Name (2)").
    static func isReconnectable(
        name: String,
        isBuiltin: Bool?,
        attachedProductNames: Set<String>?
    ) -> Bool {
        if isBuiltin == true { return true }
        guard let attached = attachedProductNames else { return true }
        return attached.contains { !$0.isEmpty && name.hasPrefix($0) }
    }
}
