import Foundation

/// Decides which disconnected display records belong in the panel's Reconnect list
/// (#303, #339). Kept pure so desk shapes and fallback behaviour stay unit-testable
/// without live IOKit hardware.
enum ReconnectableDisplays {
    /// One `IOMobileFramebuffer` registry entry's attachment signal. `productName` is
    /// nil for the built-in display and for empty external framebuffer pipes.
    struct FramebufferNode: Equatable {
        let productName: String?
    }

    /// Attached external product names extracted from `IOMobileFramebuffer` entries.
    /// Returns `nil` when no framebuffer nodes exist at all: the signal is unavailable,
    /// not zero externals plugged in (distinct from `[]` when framebuffer nodes exist
    /// with no external `ProductName`s).
    static func attachedProductNames(from nodes: [FramebufferNode]) -> Set<String>? {
        guard !nodes.isEmpty else { return nil }
        return Set(nodes.compactMap { node in
            guard let name = node.productName, !name.isEmpty else { return nil }
            return name
        })
    }

    /// Whether a disconnected display record should be offered for reconnect.
    /// - The built-in display is always reconnectable.
    /// - `attachedProductNames == nil` fails open so an unrecognized registry layout
    ///   never strands a disconnected display without a UI path back (#339).
    /// - Otherwise requires a prefix match against an attached external's product name
    ///   (prefix, since macOS names two identical monitors "Name (1)" and "Name (2)").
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
