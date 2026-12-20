import CoreGraphics
import Foundation
import IOKit
import os

/// GPU dithering per display on Apple Silicon (#381): the `enableDither` property on the
/// display's `IOMobileFramebufferAP` entry, which a non-root app may set. macOS turns it
/// back on at restart, reconnect and sometimes wake, so Crisp writes the user's choice
/// again then. Setting one entry leaves the others alone (measured 2026-12-20 on macOS 27.3).
/// Intel Macs have no such entry, so the row never shows there.
@MainActor
final class DitherService {
    static let shared = DitherService()
    private static let log = Logger(subsystem: "com.crisp.app", category: "display")

    /// UUIDs of the displays the user turned dithering off for. Absent means macOS decides.
    private static let offKey = "crisp.ditherOffUUIDs"
    private static let property = "enableDither" as CFString

    private var offUUIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.offKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: Self.offKey) }
    }

    /// The display's current state, or nil when it has no dithering entry (Intel, DisplayLink).
    func isOn(for display: DisplayInfo) -> Bool? {
        guard let entry = entry(for: display.displayID) else { return nil }
        defer { IOObjectRelease(entry) }
        return IORegistryEntryCreateCFProperty(entry, Self.property, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
    }

    func set(_ on: Bool, for display: DisplayInfo) {
        if on { offUUIDs.remove(display.displayUUID) } else { offUUIDs.insert(display.displayUUID) }
        write(on, displayID: display.displayID)
    }

    /// Writes "off" again for every display the user turned it off for. Called at launch,
    /// after a display is added (a second later, when its entry has its attributes) and at wake.
    func reapply(after delay: TimeInterval = 0) {
        let off = offUUIDs
        guard !off.isEmpty else { return }
        Task { @MainActor in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            for display in DisplayManagerAccessor.shared.displays where off.contains(display.displayUUID) {
                self.write(false, displayID: display.displayID)
            }
        }
    }

    private func write(_ on: Bool, displayID: CGDirectDisplayID) {
        guard let entry = entry(for: displayID) else { return }
        defer { IOObjectRelease(entry) }
        let current = IORegistryEntryCreateCFProperty(entry, Self.property, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
        guard current != on else { return }
        let result = IORegistryEntrySetCFProperty(entry, Self.property, on ? kCFBooleanTrue : kCFBooleanFalse)
        Self.log.notice("display \(displayID, privacy: .public): GPU dithering \(on ? "on" : "off", privacy: .public), result \(result, privacy: .public)")
    }

    /// The display's framebuffer entry, retained (the caller releases it). Externals pair
    /// the way DDC channels do (DDCServiceMatcher); the built-in is the entry not marked external.
    private func entry(for displayID: CGDirectDisplayID) -> io_service_t? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferAP"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var builtin: io_service_t?
        var externals: [(entry: io_service_t, identity: DDCServiceMatcher.Identity)] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            let attributes = IORegistryEntryCreateCFProperty(entry, "DisplayAttributes" as CFString,
                                                             kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any]
            let external = IORegistryEntryCreateCFProperty(entry, "external" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Bool == true
            // Only entries with a display on them: an unused output could take a display by order.
            if external, let product = attributes?["ProductAttributes"] as? [String: Any],
               let identity = DDCService.displayIdentity(from: product) {
                externals.append((entry, identity))
            } else if !external, attributes != nil, builtin == nil {
                builtin = entry
            } else {
                IOObjectRelease(entry)
            }
        }
        var found: io_service_t?
        if CGDisplayIsBuiltin(displayID) != 0 {
            found = builtin
        } else {
            if let builtin { IOObjectRelease(builtin) }
            let displays = DisplayManagerAccessor.shared.displays.filter { !$0.isBuiltin }.map {
                (id: $0.displayID, identity: DDCServiceMatcher.Identity(
                    vendor: CGDisplayVendorNumber($0.displayID), product: CGDisplayModelNumber($0.displayID),
                    serial: CGDisplaySerialNumber($0.displayID)))
            }
            let match = DDCServiceMatcher.match(services: externals.map(\.identity), displays: displays)
            if let index = match.byDisplayID[displayID], !match.ambiguous { found = externals[index].entry }
        }
        for item in externals where item.entry != found { IOObjectRelease(item.entry) }
        return found
    }
}
