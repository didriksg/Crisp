import AppKit

/// Remembers where the last mouse press happened, through a listen-only event tap.
/// A press on Crisp's item in another screen's menu bar can reach Crisp as no event
/// at all, and AeroSpace moves the pointer to the middle of that screen before Crisp
/// handles the press, so the pointer's place then is wrong (measured 2026-12-01).
/// Runs only while the panel is open. See docs/ui-notes.md (AppDelegate: panel Space).
@MainActor
enum PressTap {
    /// The last press in Cocoa screen coordinates, and the uptime it was seen at.
    private(set) static var last: (location: NSPoint, at: TimeInterval)?
    private static var tap: CFMachPort?
    private static var source: CFRunLoopSource?

    /// Where the press being handled happened: the tapped press for half a second,
    /// then (or when macOS refused the tap) the pointer.
    static var location: NSPoint {
        if let press = last, ProcessInfo.processInfo.systemUptime - press.at < 0.5 { return press.location }
        return NSEvent.mouseLocation
    }

    static func start() {
        guard tap == nil else { return }
        let mask = CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.rightMouseDown.rawValue)
        guard let newTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, _ in
                // The source is on the main run loop.
                MainActor.assumeIsolated { PressTap.note(type, event) }
                return Unmanaged.passUnretained(event)
            },
            userInfo: nil
        ) else { return }
        let newSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), newSource, .commonModes)
        tap = newTap
        source = newSource
    }

    static func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        self.tap = nil
        source = nil
    }

    private static func note(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        // CG global coordinates have their origin at the primary screen's top left.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        last = (NSPoint(x: event.location.x, y: primaryHeight - event.location.y),
                ProcessInfo.processInfo.systemUptime)
    }
}
