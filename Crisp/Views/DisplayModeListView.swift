import SwiftUI
import AppKit
import Combine

// Resolution and refresh-rate checkmark lists, each a top-level expandable row.
// Split into canvas blocks (docs/panel-resize.md); DisplayModeController holds the state they share.

/// Per-display mode-switching state shared by the blocks of one display section.
@MainActor
final class DisplayModeController: ObservableObject {
    let display: DisplayInfo
    private let displayManager: DisplayManager
    @Published var pendingResolutionID: String?
    @Published var pendingRefreshID: Int32?
    @Published var errorMessage: String?
    /// Set when a smooth-scaling soft-reconnect couldn't happen; does not auto-clear.
    @Published var reconnectHint: String?
    @Published var sliderIndex: Double = 0
    @Published var smoothBusy: Bool = false
    @Published var smoothOn: Bool = false
    @Published var smoothWouldPrompt: Bool = true
    /// Per display, not per controller: the panel and Advanced Settings each have a controller for it.
    private static var switching: Set<CGDirectDisplayID> = []
    /// The newest list pick made while a switch runs: it is applied when that switch ends, so the last click
    /// wins. One per display; `cancel` takes the spinner off a pick that a newer one replaced.
    private static var queued: [CGDirectDisplayID: (run: () -> Void, cancel: () -> Void)] = [:]
    private var cachedGroups: [ResolutionGroup]?
    private var cachedSliderModes: [DisplayMode]?
    /// Panel's adaptive-sync floor (48 on a 48-180Hz panel), for the Variable row label.
    private lazy var vrrMinimumRate: Int? = VariableRefreshRange.minimumRate(
        vendorNumber: display.vendorNumber, modelNumber: display.modelNumber)
    private var displayRelay: AnyCancellable?

    init(display: DisplayInfo, displayManager: DisplayManager) {
        self.display = display
        self.displayManager = displayManager
        // Relay only mode/availableModes changes, or brightness click-glide re-renders every block.
        // dropFirst(2) skips the initial replay both publishers emit on subscribe.
        // Measured: see docs/ui-notes.md (DisplayModeController: mode relay)
        displayRelay = display.$currentDisplayMode.map { _ in }
            .merge(with: display.$availableModes.map { _ in })
            .dropFirst(2)
            .sink { [weak self] _ in
                self?.cachedGroups = nil
                self?.cachedSliderModes = nil
                self?.objectWillChange.send()
            }
    }

    var currentMode: DisplayMode? { display.currentDisplayMode }

    /// Cached; the relay above invalidates it.
    var resolutionGroups: [ResolutionGroup] {
        if let cachedGroups { return cachedGroups }
        let computed = computeResolutionGroups()
        cachedGroups = computed
        return computed
    }

    private func computeResolutionGroups() -> [ResolutionGroup] {
        let (nativeW, nativeH) = display.nativeResolution

        let base = display.availableModes.filter {
            DisplayModeGeometry.isResolutionMenuEligible(width: $0.width, height: $0.height)
                && DisplayModeGeometry.hasSameOrientation(
                    width: $0.width, height: $0.height, as: nativeW, nativeH
                )
        }

        var grouped: [String: [DisplayMode]] = [:]
        for mode in base {
            let key = "\(mode.width)x\(mode.height)_\(mode.isHiDPI)"
            grouped[key, default: []].append(mode)
        }

        // "(low resolution)" only when a same-size HiDPI mode exists; "(Default)" only on externals (the
        // built-in's native 1x mode is not macOS's default).
        let hiDPISizes = Set(base.filter { $0.isHiDPI }.map { "\($0.width)x\($0.height)" })
        // A HiDPI size with no non-HiDPI twin is an injected smooth-scaling step.
        let lodpiSizes = Set(base.filter { !$0.isHiDPI }.map { "\($0.width)x\($0.height)" })

        let mapped = grouped.map { (_, modes) -> ResolutionGroup in
            let sorted = modes.sorted {
                if $0.refreshRate != $1.refreshRate { return $0.refreshRate > $1.refreshRate }
                return $0.isVariableRefresh && !$1.isVariableRefresh
            }
            // One Variable row per size: only the top VRR twin is a real choice.
            let maxVariableRate = sorted.lazy.filter { $0.isVariableRefresh }.map { $0.refreshRate }.max()
            let visible = sorted.filter {
                !$0.isVariableRefresh || $0.refreshRate == maxVariableRate
                    || $0.id == currentMode?.id
            }
            let w = visible[0].width, h = visible[0].height, hidpi = visible[0].isHiDPI
            let isDefault = !display.isBuiltin && !hidpi && w == nativeW && h == nativeH
            let isLowResolution = !hidpi && !isDefault && hiDPISizes.contains("\(w)x\(h)")
            return ResolutionGroup(
                width: w,
                height: h,
                isHiDPI: hidpi,
                isDefault: isDefault,
                isLowResolution: isLowResolution,
                modes: visible
            )
        }

        // ponytail: count > 8 is the "smooth scaling is on" signal (it injects ~80 twinless).
        let denseLadderActive = mapped.filter {
            $0.isHiDPI && !lodpiSizes.contains("\($0.width)x\($0.height)")
        }.count > 8
        // Native-aspect 1x sizes past the widest HiDPI size are the only route to in-between sizes past the
        // ladder cap.
        let maxEligibleHiDPIWidth = base.lazy.filter { $0.isHiDPI }.map(\.width).max() ?? 0

        return mapped.filter { group in
            // Built-in: only the native aspect (CG also returns letterboxed 16:10 modes System Settings
            // hides); keep the active mode.
            // ponytail: 2% tolerance cleanly splits 1.60 (16:10) from ~1.54 (notched).
            if display.isBuiltin {
                let nativeAR = display.nativeAspect
                let ar = Double(group.width) / Double(group.height)
                return abs(ar - nativeAR) / nativeAR < 0.02
                    || group.modes.contains { $0.id == currentMode?.id }
            }
            // External with the dense ladder: only sizes with a low-res twin; injected steps stay on the
            // slider only.
            if denseLadderActive, group.isHiDPI, !group.isDefault,
               !lodpiSizes.contains("\(group.width)x\(group.height)"),
               !group.modes.contains(where: { $0.id == currentMode?.id }) {
                return false
            }
            // External: drop standalone 1x oddballs and off-aspect compat sizes; keep native, HiDPI ladder,
            // twins, current.
            if group.isHiDPI || group.isDefault || group.isLowResolution { return true }
            // 1x scaled sizes past the HiDPI ladder cap (#65): WindowServer refuses scaled backings above a
            // per-display limit.
            // Measured: see docs/ui-notes.md (DisplayModeListView: beyond-cap resolutions)
            if group.width > maxEligibleHiDPIWidth,
               DisplayModeGeometry.matchesNativeAspect(
                   width: group.width, height: group.height,
                   nativeAspect: display.nativeAspect) {
                return true
            }
            return group.modes.contains { $0.id == currentMode?.id }
        }
        .sorted { lhs, rhs in
            if lhs.width != rhs.width { return lhs.width > rhs.width }
            if lhs.height != rhs.height { return lhs.height > rhs.height }
            if lhs.isHiDPI != rhs.isHiDPI { return lhs.isHiDPI }
            return false
        }
    }

    var currentGroup: ResolutionGroup? {
        resolutionGroups.first { $0.modes.contains { $0.id == currentMode?.id } }
    }

    /// Matches System Settings: "ProMotion" on the built-in, "Variable (up to NHz)" for an external VRR twin.
    func refreshLabel(_ mode: DisplayMode) -> String {
        if display.isBuiltin && Int(mode.refreshRate.rounded()) >= 120 { return "ProMotion" }
        if mode.isVariableRefresh {
            // Full range when the registry exposes the adaptive-sync floor.
            if let minRate = vrrMinimumRate {
                return String(format: NSLocalizedString("Variable (%@-%@)", comment: "External VRR refresh-rate row, full range"),
                              String(minRate), mode.refreshRateString)
            }
            return String(format: NSLocalizedString("Variable (up to %@)", comment: "External VRR refresh-rate row"),
                          mode.refreshRateString)
        }
        return mode.refreshRateString
    }

    // MARK: - Actions

    /// True while a mode switch runs on this display; a row with the checkmark can then be picked again.
    var isSwitching: Bool { Self.switching.contains(display.displayID) }

    func selectResolution(_ group: ResolutionGroup) {
        let clear = { if self.pendingResolutionID == group.id { self.pendingResolutionID = nil } }
        if isSwitching {
            // The list is read again when the pick runs: the running switch can change it.
            queue(run: {
                if let fresh = self.resolutionGroups.first(where: { $0.id == group.id }) {
                    self.selectResolution(fresh)
                } else {
                    clear()
                }
            }, cancel: clear)
            pendingResolutionID = group.id
            return
        }
        guard group.id != currentGroup?.id else { clear(); return }
        // Keep the current refresh rate when offered; CG reports 59.94 where CGS modes carry whole Hz.
        let target = currentMode.flatMap { cur in
            group.modes.first { ResolutionService.refreshMatches($0.refreshRate, cur.refreshRate) }
        } ?? group.bestMode
        pendingResolutionID = group.id
        switchTo(target, done: clear)
    }

    func selectRefresh(_ mode: DisplayMode) {
        let clear = { if self.pendingRefreshID == mode.id { self.pendingRefreshID = nil } }
        if isSwitching {
            // The same rate at the size the running switch ends on, which can be another size.
            queue(run: {
                clear()
                let fresh = self.currentGroup?.modes.first {
                    $0.isVariableRefresh == mode.isVariableRefresh
                        && ResolutionService.refreshMatches($0.refreshRate, mode.refreshRate)
                }
                if let fresh { self.selectRefresh(fresh) }
            }, cancel: clear)
            pendingRefreshID = mode.id
            return
        }
        guard mode.id != currentMode?.id else { clear(); return }
        pendingRefreshID = mode.id
        switchTo(mode, done: clear)
    }

    private func queue(run: @escaping () -> Void, cancel: @escaping () -> Void) {
        Self.queued.updateValue((run, cancel), forKey: display.displayID)?.cancel()
    }

    func switchTo(_ mode: DisplayMode, done: @escaping () -> Void) {
        // Serialize resolution row, refresh row and slider: concurrent display-config transactions race in
        // WindowServer.
        let displayID = display.displayID
        guard Self.switching.insert(displayID).inserted else { done(); return }
        Task { @MainActor in
            var success: Bool
            if mode.id < 0 {
                // Synthetic beyond-cap stop (#65, negative id): MirroredModeService renders it on a hidden
                // virtual display.
                success = await MirroredModeService.shared.apply(
                    display: display, width: mode.width, height: mode.height)
            } else {
                // Leaving a mirrored stop: unmirror first or the mode change hits the virtual source; fail if
                // the unmirror fails.
                var unmirrored = true
                if MirroredModeService.shared.isActive(for: displayID) {
                    unmirrored = await MirroredModeService.shared.restore(display: display)
                }
                if unmirrored {
                    MirroredModeService.shared.forgetSaved(for: display)
                    success = await ResolutionService.shared.setDisplayMode(mode, for: displayID)
                    if !success {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        success = await ResolutionService.shared.setDisplayMode(mode, for: displayID)
                    }
                } else {
                    success = false
                }
            }
            if success {
                // Optimistic: only moves the checkmark; the reconfiguration callback re-reads the real mode.
                display.currentDisplayMode = mode
                errorMessage = nil
            } else {
                withAnimation {
                    errorMessage = String(localized: "Unable to switch to \(mode.resolutionString), please try again")
                }
                clearErrorLater { [shown = self.errorMessage] in
                    if self.errorMessage == shown { withAnimation { self.errorMessage = nil } }
                }
            }
            done()
            Self.switching.remove(displayID)
            Self.queued.removeValue(forKey: displayID)?.run()
        }
    }

    // MARK: - Smooth scaling

    var sliderModes: [DisplayMode] {
        if let cachedSliderModes { return cachedSliderModes }
        let computed = display.isBuiltin ? builtinLooksLikeModes : smoothModes
        cachedSliderModes = computed
        return computed
    }

    /// Native-aspect HiDPI stops, one per size, ascending (same 2% aspect test as resolutionGroups).
    private var builtinLooksLikeModes: [DisplayMode] {
        let nativeAR = display.nativeAspect
        var seen = Set<String>()
        return display.availableModes
            .filter { $0.isHiDPI && abs(Double($0.width) / Double($0.height) - nativeAR) / nativeAR < 0.02 }
            .sorted { $0.refreshRate > $1.refreshRate }
            .filter { seen.insert("\($0.width)x\($0.height)").inserted }
            .sorted { $0.width < $1.width }
    }

    /// HiDPI logical sizes plus native non-HiDPI as the top "More Space" stop, ascending.
    private var smoothModes: [DisplayMode] {
        let (nativeW, nativeH) = display.nativeResolution
        // Floor at 50% of native (the 2x Retina point), like the injected ladder and BetterDisplay.
        let minWidth = nativeW / 2
        // Prefer the crisp non-HiDPI native over its softer HiDPI twin.
        let hasNativeDefault = display.availableModes.contains { !$0.isHiDPI && $0.width == nativeW && $0.height == nativeH }
        var seen = Set<String>()
        var ladder = display.availableModes
            .filter {
                guard DisplayModeGeometry.hasSameOrientation(
                    width: $0.width, height: $0.height, as: nativeW, nativeH
                ) else { return false }
                let nativeAR = Double(nativeW) / Double(nativeH)
                guard abs(Double($0.width) / Double($0.height) - nativeAR) / nativeAR < 0.02
                else { return false }
                if hasNativeDefault, $0.isHiDPI, $0.width == nativeW, $0.height == nativeH { return false }
                return ($0.isHiDPI && $0.width >= minWidth) || ($0.width == nativeW && $0.height == nativeH)
            }
            .sorted {
                if $0.isHiDPI != $1.isHiDPI { return $0.isHiDPI }
                return $0.refreshRate > $1.refreshRate
            }
            .filter { seen.insert("\($0.width)x\($0.height)").inserted }
        // Beyond-cap synthetic stops (#65): negative ids for sizes with no real HiDPI mode; switchTo routes
        // them to MirroredModeService.
        // Measured: see docs/ui-notes.md (DisplayModeListView: beyond-cap synthetic stops)
        if smoothModesPresent {
            ladder += MirroredModeService.beyondCapStops(for: display)
                .map { MirroredModeService.stopMode(width: $0.width, height: $0.height) }
        }
        return ladder.sorted { $0.width == $1.width ? $0.height < $1.height : $0.width < $1.width }
    }

    /// Subtitle while off: what smooth scaling does, plus the admin/flash heads-up.
    var smoothSubtitle: String? {
        // Ground truth, not the optimistic switch, so the row height doesn't jump mid-prompt.
        guard !smoothModesPresent else { return nil }
        guard HiDPIService.smoothScalingSupported else {
            return String(localized: "Not available on this Mac. Its chip can't draw scaled sizes larger than the display")
        }
        return smoothWouldPrompt
            // swiftlint:disable:next line_length - localized literal, splitting would change its catalog key
            ? String(localized: "Adds finer in-between steps for how large everything looks. Enabling asks for an administrator password and briefly flashes the screen")
            : String(localized: "Adds finer in-between steps for how large everything looks")
    }

    /// Whether the dense ladder is enumerated: the real "on" signal, independent of any stored flag.
    /// Measured: see docs/ui-notes.md (DisplayModeListView: smoothModesPresent threshold)
    var smoothModesPresent: Bool {
        let (w, h) = display.panelNativeResolution
        let injected = HiDPIService.shared.smoothScaledLogicalSizes(nativeWidth: w, nativeHeight: h)
            .filter { $0.width < w }  // native is a real mode, always present; ignore it
        guard !injected.isEmpty else { return false }
        let hidpi = Set(display.availableModes.lazy.filter { $0.isHiDPI }.map { "\($0.width)x\($0.height)" })
        let lodpi = Set(display.availableModes.lazy.filter { !$0.isHiDPI }.map { "\($0.width)x\($0.height)" })
        // Injected sizes are panel-space; a rotated display enumerates them swapped.
        let rotated = display.isRotated
        let hits = injected.filter {
            let key = rotated ? "\($0.height)x\($0.width)" : "\($0.width)x\($0.height)"
            return hidpi.contains(key) && !lodpi.contains(key)
        }.count
        return hits >= 8
    }

    /// Whether enabling would show the admin prompt; computed off the render path to avoid a disk read per
    /// redraw.
    func refreshSmoothWouldPrompt() {
        let (w, h) = display.panelNativeResolution
        smoothWouldPrompt = HiDPIService.shared.smoothScalingWouldPrompt(
            vendor: display.vendorNumber, product: display.modelNumber, nativeWidth: w, nativeHeight: h)
    }

    /// The "Default" stop: the 2x Retina point on the built-in, native on an external; nil if not on the
    /// ladder.
    func defaultSliderIndex(_ modes: [DisplayMode]) -> Int? {
        let nativeW = display.nativeResolution.width
        let targetW = display.isBuiltin ? nativeW / 2 : nativeW
        return modes.firstIndex { $0.width == targetW }
    }

    func currentSmoothIndex(_ modes: [DisplayMode]) -> Double {
        guard let cur = currentMode,
              let idx = modes.firstIndex(where: { $0.width == cur.width && $0.height == cur.height })
        else { return Double(max(modes.count - 1, 0)) }
        return Double(idx)
    }

    func looksLikeLabel(_ modes: [DisplayMode]) -> String {
        let i = Int(sliderIndex.rounded())
        guard modes.indices.contains(i) else { return "" }
        let m = modes[i]
        // Magnification vs native; the 2x Retina point (half native) is 200%.
        let (nativeW, _) = display.nativeResolution
        guard nativeW > 0, m.width > 0 else { return "\(m.width) × \(m.height)" }
        let pct = Int((Double(nativeW) / Double(m.width) * 100).rounded())
        return "\(m.width) × \(m.height) · \(pct)%"
    }

    func applySmooth(_ modes: [DisplayMode]) {
        let i = Int(sliderIndex.rounded())
        guard modes.indices.contains(i) else { return }
        let target = modes[i]
        // Already rendering this synthetic size? The id guard below misses it: while mirrored, currentMode
        // carries the virtual display's positive id.
        if target.id < 0, let cur = currentMode,
           cur.width == target.width, cur.height == target.height { return }
        // Keep refresh rate and scaling kind when offered (tolerant Hz match, see selectResolution).
        let mode = currentMode.flatMap { cur in
            display.availableModes.first {
                $0.isHiDPI == target.isHiDPI && $0.width == target.width && $0.height == target.height &&
                ResolutionService.refreshMatches($0.refreshRate, cur.refreshRate)
            }
        } ?? target
        guard mode.id != currentMode?.id else { return }
        switchTo(mode) { }
    }

    /// Flips the dense HiDPI ladder: writes or removes the override, then soft-reconnects. Optimistic; if the
    /// reconnect fails the write still landed (reconnectHint, #58).
    func userToggleSmooth(_ on: Bool) {
        guard !smoothBusy, PanelOpenGuard.allowsActivation else { return }
        smoothOn = on   // optimistic; the re-enumeration below confirms it
        smoothBusy = true
        reconnectHint = nil   // fresh attempt: any hint from a previous one is now moot
        // Panel-space dims: the override plist is rotation-blind (see panelNativeResolution).
        let (nativeW, nativeH) = display.panelNativeResolution
        // Capture before the soft-reconnect destroys this view; the Task asks the rebuilt menu to re-expand
        // it.
        let targetUUID = display.displayUUID
        Task { @MainActor in
            let err: String?
            if on {
                err = await HiDPIService.shared.enableSmoothScaling(
                    vendor: display.vendorNumber, product: display.modelNumber,
                    nativeWidth: nativeW, nativeHeight: nativeH)
            } else {
                err = await HiDPIService.shared.disableHiDPI(
                    vendor: display.vendorNumber, product: display.modelNumber)
            }
            if let err {
                withAnimation { errorMessage = err }
                smoothOn = smoothModesPresent   // failed: snap back to reality
                clearErrorLater { [shown = self.errorMessage] in
                    if self.errorMessage == shown { withAnimation { self.errorMessage = nil } }
                }
            } else {
                // Before the soft-reconnect, whose arrival would put a saved mirror size back.
                if !on { MirroredModeService.shared.forgetSaved(for: display) }
                // The blank display resigns the panel's key and would auto-close it; suppress that so
                // Resolution stays open.
                PanelOpenGuard.suppressAutoDismiss = true
                defer { PanelOpenGuard.suppressAutoDismiss = false }
                let reconnected = await PhysicalDisplayToggleService.shared.softReconnect(display)
                HiDPIService.shared.refreshModes(for: display)
                try? await Task.sleep(nanoseconds: 800_000_000)  // let refreshModes land
                smoothOn = smoothModesPresent
                refreshSmoothWouldPrompt()
                if !reconnected && smoothOn != on {
                    // Blink refused or never landed: the write is on disk but needs a real reconnect. Check
                    // ground truth, not `reconnected`: a retry-exhausted sweep can still complete the blink.
                    withAnimation {
                        reconnectHint = String(
                            localized: "Saved. Unplug and replug the monitor cable, or restart your Mac, to apply.")
                    }
                }
                // The blank/auth prompt can steal key focus, greying the switch; re-key the panel.
                if let panel = NSApp.windows.first(where: { $0 is MenuPanel }), panel.isVisible {
                    panel.makeKey()
                }
                // The reconnect rebuilt this row; ask the menu to re-expand it and reopen Resolution.
                displayManager.pendingResolutionExpandUUID = targetUUID
                // Key theft can outlast the suppression window; ignore bare resigns for a grace period.
                // Outside clicks still dismiss.
                PanelOpenGuard.resignKeyGraceUntil = Date().addingTimeInterval(5)
            }
            smoothBusy = false
        }
    }
}

// MARK: - Blocks

struct ResolutionHeadBlock: View {
    @ObservedObject var controller: DisplayModeController
    private var display: DisplayInfo { controller.display }
    @ObservedObject var state: PanelSectionState

    var body: some View {
        ExpandableRow(
            icon: "rectangle.on.rectangle",
            iconActive: false,
            label: "Resolution",
            subtitle: controller.currentGroup?.menuLabel,
            isExpanded: state.openBinding(\.resolutionOpenIDs, display.displayID)
        )
    }
}

/// "Looks like" slider over sliderModes; the full list sits behind "Show all resolutions". Plain list when
/// stops are too few.
struct ResolutionSliderBlock: View {
    @ObservedObject var controller: DisplayModeController
    private var display: DisplayInfo { controller.display }
    @ObservedObject var state: PanelSectionState

    var body: some View {
        let modes = controller.sliderModes
        if modes.count >= 2 {
            VStack(alignment: .leading, spacing: 0) {
                modeSlider(modes)
                smoothScaling
                DisclosureSubRow(
                    label: "Show all resolutions",
                    isExpanded: state.openBinding(\.allResolutionsOpenIDs, display.displayID)
                )
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ResolutionListView(controller: controller)
                smoothScaling
            }
        }
    }

    /// External displays only: built-ins already scale via System Settings.
    @ViewBuilder
    private var smoothScaling: some View {
        if !display.isBuiltin {
            smoothScalingSection
        }
    }

    /// Tracks ground truth (dense modes enumerated), not a stored flag.
    private var smoothScalingSection: some View {
        Toggle(isOn: Binding(get: { controller.smoothOn }, set: { controller.userToggleSmooth($0) })) {
            HStack(spacing: 8) {
                // Icon tracks ground truth so it doesn't recolor while the admin prompt blocks.
                MenuItemIcon(systemName: "slider.horizontal.below.rectangle", color: .blue, active: controller.smoothModesPresent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Smooth scaling")
                        .font(.body)
                    if let hint = controller.smoothSubtitle {
                        Text(hint)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                // Slot always present: a spinner that took width would rewrap the description while the
                // prompt blocks the main thread.
                ZStack {
                    if controller.smoothBusy {
                        ProgressView()
                            .scaleEffect(0.6)
                    }
                }
                .frame(width: 16, height: 16)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .accessibilityElement(children: .combine)
        .disabled(!HiDPIService.smoothScalingSupported)
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .onAppear {
            controller.smoothOn = controller.smoothModesPresent
            controller.refreshSmoothWouldPrompt()
        }
        .onChange(of: controller.smoothModesPresent) { _, present in
            // Adopt external truth (reconnect, another app) unless our own toggle is settling.
            if !controller.smoothBusy { controller.smoothOn = present }
        }
    }

    @ViewBuilder
    private func modeSlider(_ modes: [DisplayMode]) -> some View {
        if modes.count >= 2 {
            let defaultIdx = controller.defaultSliderIndex(modes)
            VStack(alignment: .leading, spacing: 2) {
                // Not stepped (a step swaps in a bar-style thumb): magnetic stops, nearest on release.
                MagneticSlider(value: $controller.sliderIndex, maxValue: Double(modes.count - 1),
                               label: String(localized: "Resolution"),
                               valueText: controller.looksLikeLabel(modes)) {
                    controller.applySmooth(modes)
                }

                stepMarks(count: modes.count, defaultIdx: defaultIdx)

                HStack(spacing: 0) {
                    Text("Larger Text")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(controller.looksLikeLabel(modes))
                        .font(.caption2)
                    Spacer()
                    Text("More Space")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .onAppear { controller.sliderIndex = controller.currentSmoothIndex(modes) }
            .onChange(of: display.currentDisplayMode?.id) { _, _ in
                if !controller.smoothBusy { controller.sliderIndex = controller.currentSmoothIndex(modes) }
            }
        }
    }

    /// Tick per stop, default marked with a dot (as BetterDisplay does). Ticks drop when the ladder is dense
    /// (picket fence).
    private func stepMarks(count: Int, defaultIdx: Int?) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if count <= 12 {
                    ForEach(0..<count, id: \.self) { i in
                        Rectangle()
                            .fill(Color.secondary.opacity(0.45))
                            .frame(width: 1, height: 4)
                            .position(x: markX(i, count: count, width: geo.size.width), y: 3)
                    }
                }
                if let di = defaultIdx, count > 1 {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 5, height: 5)
                        .position(x: markX(di, count: count, width: geo.size.width), y: 3)
                }
            }
        }
        .frame(height: 8)
    }

    private func markX(_ index: Int, count: Int, width: Double) -> Double {
        let thumbInset = 8.0
        let frac = count > 1 ? Double(index) / Double(count - 1) : 0
        return thumbInset + frac * max(width - thumbInset * 2, 1)
    }
}

/// The full exact-mode list behind "Show all resolutions". Rendered only in the
/// slider case; the fallback (too few stops) shows the list inline in
/// ResolutionSliderBlock instead.
struct ResolutionFullListBlock: View {
    @ObservedObject var controller: DisplayModeController

    var body: some View {
        if controller.sliderModes.count >= 2 {
            ResolutionListView(controller: controller)
        }
    }
}

private struct ResolutionListView: View {
    @ObservedObject var controller: DisplayModeController

    var body: some View {
        let groups = controller.resolutionGroups
        if groups.isEmpty {
            Text("No display modes available")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        } else {
            // HiDPI is a section header, not a per-row tag; native "(Default)" sits alone on top.
            let defaults = groups.filter { $0.isDefault }
            let hiDPI = groups.filter { $0.isHiDPI }
            let lowRes = groups.filter { !$0.isHiDPI && !$0.isDefault }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(defaults) { resolutionRow($0, label: $0.menuLabel) }
                if !hiDPI.isEmpty {
                    resolutionSectionHeader("HiDPI")
                    ForEach(hiDPI) { resolutionRow($0, label: $0.resolutionString) }
                }
                if !lowRes.isEmpty {
                    // "Non-HiDPI" also covers the built-in's big non-Retina 1x modes.
                    resolutionSectionHeader("Non-HiDPI")
                    ForEach(lowRes) { resolutionRow($0, label: $0.resolutionString) }
                }
            }
        }
    }

    private func resolutionRow(_ group: ResolutionGroup, label: String) -> some View {
        CheckmarkRow(
            label: label,
            isSelected: group.id == controller.currentGroup?.id,
            isPending: group.id == controller.pendingResolutionID,
            pickableWhenSelected: controller.isSwitching
        ) {
            controller.selectResolution(group)
        }
    }

    // LocalizedStringKey, not String: Text(String) is the non-localizing overload.
    private func resolutionSectionHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption)
            .fontWeight(.semibold)
            .foregroundColor(.secondary)
            .padding(.leading, 24)
            .padding(.trailing, 12)
            .padding(.top, 8)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

struct RefreshHeadBlock: View {
    @ObservedObject var controller: DisplayModeController
    private var display: DisplayInfo { controller.display }
    @ObservedObject var state: PanelSectionState

    var body: some View {
        if let group = controller.currentGroup, group.hasMultipleRates {
            ExpandableRow(
                icon: "waveform",
                iconActive: false,
                label: "Refresh Rate",
                subtitle: controller.currentMode.map(controller.refreshLabel),
                isExpanded: state.openBinding(\.refreshOpenIDs, display.displayID)
            )
        }
    }
}

struct RefreshListBlock: View {
    @ObservedObject var controller: DisplayModeController

    var body: some View {
        if let group = controller.currentGroup, group.hasMultipleRates {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(group.modes) { mode in
                    CheckmarkRow(
                        label: controller.refreshLabel(mode),
                        isSelected: mode.id == controller.currentMode?.id,
                        isPending: mode.id == controller.pendingRefreshID,
                        pickableWhenSelected: controller.isSwitching
                    ) {
                        controller.selectRefresh(mode)
                    }
                }
            }
        }
    }
}

/// Trailing rows: Hide Notch, switch-failure message, reconnect hint, divider.
struct ModeTailBlock: View {
    @ObservedObject var controller: DisplayModeController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NotchView(controller: controller)

            if let msg = controller.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundColor(.red)
                    Text(msg)
                        .font(.caption2)
                        .foregroundColor(.red)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .transition(.opacity)
            }

            // Informational: neutral styling, and unlike errorMessage it does not auto-clear.
            if let hint = controller.reconnectHint {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text(hint)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .transition(.opacity)
            }

            SectionDivider()
        }
    }

}

// MARK: - Checkmark row

/// One selectable list line; the checkmark slot becomes a spinner while a switch is pending.
struct CheckmarkRow: View {
    let label: String
    let isSelected: Bool
    var isPending: Bool = false
    /// While a switch away from the selected row runs, a click on it is a pick: go back to it.
    var pickableWhenSelected = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            ZStack {
                if isPending {
                    ProgressView()
                        .scaleEffect(0.5)
                        .frame(width: 16, height: 16)
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.accentColor)
                        .opacity(isSelected ? 1 : 0)
                }
            }
            .frame(width: 16)
            Text(label)
                .font(.body)
                .fontWeight(isSelected ? .semibold : .regular)
            Spacer()
        }
        .padding(.leading, 24)
        .padding(.trailing, 12)
        .padding(.vertical, 3)
        .menuRowHover(isHovered)
        .contentShape(Rectangle())
        .onTapGesture {
            guard PanelOpenGuard.allowsActivation, !isSelected || pickableWhenSelected, !isPending else { return }
            action()
        }
        .onHover { isHovered = $0 }
        .rowButton {
            guard !isSelected || pickableWhenSelected, !isPending else { return }
            action()
        }
        .accessibilityLabel(
            isSelected
                ? "\(NSLocalizedString(label, comment: ""))\(NSLocalizedString(", selected", comment: ""))"
                : NSLocalizedString(label, comment: "")
        )
    }
}

/// Subordinate disclosure line that reveals the full list under the slider.
private struct DisclosureSubRow: View {
    let label: LocalizedStringKey
    @Binding var isExpanded: Bool
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.callout)
                .foregroundColor(.secondary)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .regular))
                .foregroundColor(.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .accessibilityHidden(true)
        }
        .padding(.leading, 24)
        .padding(.trailing, 12)
        .padding(.vertical, 3)
        .menuRowHover(isHovered)
        .contentShape(Rectangle())
        .onTapGesture {
            guard PanelOpenGuard.allowsActivation else { return }
            withAnimation(.panelResize) { isExpanded.toggle() }
        }
        .onHover { isHovered = $0 }
        .rowButton { withAnimation(.panelResize) { isExpanded.toggle() } }
    }
}

// MARK: - Data model

struct ResolutionGroup: Identifiable {
    let width: Int
    let height: Int
    let isHiDPI: Bool
    let isDefault: Bool
    let isLowResolution: Bool
    let modes: [DisplayMode] // sorted by refresh rate descending

    var id: String { "\(width)x\(height)_\(isHiDPI)" }
    var resolutionString: String { "\(width) × \(height)" }
    /// System Settings wording: "(low resolution)" for the 1x twin, "(Default)" for native.
    var menuLabel: String {
        if isDefault { return String(localized: "\(resolutionString) (Default)") }
        if isLowResolution { return String(localized: "\(resolutionString) (low resolution)") }
        return resolutionString
    }
    var hasMultipleRates: Bool { modes.count > 1 }
    var bestMode: DisplayMode { modes[0] }
}
