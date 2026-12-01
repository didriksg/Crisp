import AppKit

/// Puts a window in the current Space of the screen AppKit has it on. WindowServer
/// draws a window only on the display that owns its Space, and after a display mode
/// change it can stop moving the menu bar panel's Space along when the panel moves
/// to another screen: the panel then sits there, takes clicks, and draws nothing.
/// See docs/ui-notes.md (AppDelegate: panel Space).
@MainActor
enum WindowSpace {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias CopyManagedDisplay = @convention(c) (Int32, UInt32) -> Unmanaged<CFString>?
    private typealias CurrentSpace = @convention(c) (Int32, CFString) -> UInt64
    private typealias MoveToSpace = @convention(c) (Int32, CFArray, UInt64) -> Void

    private struct Calls {
        let connection: MainConnection
        let managedDisplay: CopyManagedDisplay
        let currentSpace: CurrentSpace
        let move: MoveToSpace
    }

    private static let calls: Calls? = {
        guard let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let connection = dlsym(skyLight, "SLSMainConnectionID"),
              let managedDisplay = dlsym(skyLight, "SLSCopyManagedDisplayForWindow"),
              let currentSpace = dlsym(skyLight, "SLSManagedDisplayGetCurrentSpace"),
              let move = dlsym(skyLight, "SLSMoveWindowsToManagedSpace") else { return nil }
        return Calls(connection: unsafeBitCast(connection, to: MainConnection.self),
                     managedDisplay: unsafeBitCast(managedDisplay, to: CopyManagedDisplay.self),
                     currentSpace: unsafeBitCast(currentSpace, to: CurrentSpace.self),
                     move: unsafeBitCast(move, to: MoveToSpace.self))
    }()

    /// Moves the window into its screen's current Space when WindowServer has it on
    /// another display. Returns that other display's UUID when it moved the window.
    static func moveIntoScreenSpace(_ window: NSWindow) -> String? {
        guard let calls, let screen = window.screen,
              let cfUUID = CGDisplayCreateUUIDFromDisplayID(screen.displayID)?.takeRetainedValue(),
              let target = CFUUIDCreateString(nil, cfUUID) as String? else { return nil }
        let connection = calls.connection()
        let windowID = UInt32(window.windowNumber)
        guard let current = calls.managedDisplay(connection, windowID)?.takeRetainedValue() as String?,
              current != target else { return nil }
        let space = calls.currentSpace(connection, target as CFString)
        guard space != 0 else { return nil }
        calls.move(connection, [windowID] as CFArray, space)
        return current
    }
}
