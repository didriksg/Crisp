import SwiftUI

/// Hides the notch by switching the built-in to the 16:10 letterboxed twin of the current mode, like the
/// stock chooser's hidden 16:10 sizes (#63). Shown whenever the panel is notched, independent of NSScreen: a
/// built-in mirroring a virtual display has none.
struct NotchView: View {
    @ObservedObject var controller: DisplayModeController
    private var display: DisplayInfo { controller.display }
    /// Plain form switch for Advanced Settings instead of the panel row.
    var inForm = false
    @State private var isSwitching = false

    private var nativeAspect: Double {
        let (w, h) = display.nativeResolution
        return h > 0 ? Double(w) / Double(h) : 0
    }

    private var hasNotch: Bool {
        display.isBuiltin && DisplayModeGeometry.isNotchedPanelAspect(nativeAspect)
    }

    private var isNotchHidden: Bool {
        guard let mode = display.currentDisplayMode else { return false }
        return !DisplayModeGeometry.matchesNativeAspect(width: mode.width, height: mode.height,
                                                        nativeAspect: nativeAspect)
    }

    var body: some View {
        if hasNotch {
            SettingSwitchRow(inForm: inForm, icon: isNotchHidden ? "eye.slash" : "eye", color: .teal,
                             label: "Hide Notch Area",
                             isOn: Binding(get: { isNotchHidden }, set: { setNotchHidden($0) }),
                             disabled: isSwitching)
        }
    }

    /// Switches to the current mode's twin in the other aspect family: same HiDPI, width (nearest as
    /// fallback), refresh rate and ProMotion/fixed choice.
    private func setNotchHidden(_ hide: Bool) {
        guard !isSwitching, hide != isNotchHidden,
              let current = display.currentDisplayMode else { return }
        let aspect = nativeAspect
        let target = display.availableModes
            .filter {
                $0.isHiDPI == current.isHiDPI &&
                    DisplayModeGeometry.matchesNativeAspect(width: $0.width, height: $0.height,
                                                            nativeAspect: aspect) != hide
            }
            .min { a, b in
                if abs(a.width - current.width) != abs(b.width - current.width) {
                    return abs(a.width - current.width) < abs(b.width - current.width)
                }
                if abs(a.refreshRate - current.refreshRate) != abs(b.refreshRate - current.refreshRate) {
                    return abs(a.refreshRate - current.refreshRate) < abs(b.refreshRate - current.refreshRate)
                }
                return a.isVariableRefresh == current.isVariableRefresh
                    && b.isVariableRefresh != current.isVariableRefresh
            }
        guard let target, target.id != current.id else { return }
        isSwitching = true
        // Through the controller, so it is serialised with the resolution rows and leaves a mirrored size first.
        controller.switchTo(target) { isSwitching = false }
    }
}
