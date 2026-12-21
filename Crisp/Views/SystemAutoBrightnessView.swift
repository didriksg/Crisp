import SwiftUI
import CoreGraphics

// macOS "Automatically adjust brightness" through the DisplayServices private framework (same dlopen as
// BrightnessService); see supported().
private let _DSAmbientEnabled: (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<UInt8>) -> Int32)? = {
    guard let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
          let sym = dlsym(h, "DisplayServicesAmbientLightCompensationEnabled") else { return nil }
    return unsafeBitCast(sym, to: (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<UInt8>) -> Int32).self)
}()
private let _DSAmbientSet: (@convention(c) (CGDirectDisplayID, UInt8) -> Int32)? = {
    guard let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
          let sym = dlsym(h, "DisplayServicesEnableAmbientLightCompensation") else { return nil }
    return unsafeBitCast(sym, to: (@convention(c) (CGDirectDisplayID, UInt8) -> Int32).self)
}()

enum SystemAutoBrightness {
    /// Supported only where the OS ambient-light setting applies (built-in, ALS panels like Studio Display):
    /// the getter returns 0 there and an error on sensor-less externals, so success IS the check.
    static func supported(_ id: CGDirectDisplayID) -> Bool {
        guard let get = _DSAmbientEnabled else { return false }
        var on: UInt8 = 0
        return get(id, &on) == 0
    }
    static func isEnabled(_ id: CGDirectDisplayID) -> Bool {
        guard let get = _DSAmbientEnabled else { return false }
        var on: UInt8 = 0
        return get(id, &on) == 0 && on != 0
    }
    static func setEnabled(_ id: CGDirectDisplayID, _ on: Bool) {
        _ = _DSAmbientSet?(id, on ? 1 : 0)
    }
}

/// Toggle for macOS "Automatically adjust brightness" in Advanced Settings, under its display as in System
/// Settings. Absent on sensor-less externals.
struct SystemAutoBrightnessView: View {
    @ObservedObject var display: DisplayInfo
    @State private var isOn = false

    // Read the live value on appear and when Crisp comes to the front: the user can flip it in System
    // Settings.
    private func sync() { isOn = SystemAutoBrightness.isEnabled(display.displayID) }

    var body: some View {
        if SystemAutoBrightness.supported(display.displayID) {
            // Custom binding so a programmatic sync() only moves the switch; the setter writes to the OS on
            // user interaction only.
            Toggle("Automatically adjust brightness", isOn: Binding(
                get: { isOn },
                set: { newValue in
                    isOn = newValue
                    SystemAutoBrightness.setEnabled(display.displayID, newValue)
                }))
            .onAppear { sync() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in sync() }
        }
    }
}
