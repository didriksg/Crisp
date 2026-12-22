import SwiftUI
import AppKit

// The panel's content as split-canvas blocks: each renders once at natural size and AppKit animates the clips
// and window. See docs/panel-resize.md.

/// Section open/close state, shared by the SwiftUI headers and the AppKit canvas (clip targets).
@MainActor
final class PanelSectionState: ObservableObject {
    @Published var showTools = false
    @Published var showVirtualDisplays = false
    @Published var showArrangement = false
    @Published var showKeepAwakeTimes = false
    @Published var showSettings = false
    @Published var expandedDisplayIDs: Set<CGDirectDisplayID> = []
    /// The display whose section is on top (the panel's own screen first); no gap above its header.
    @Published var firstDisplayUUID: String?
    // Per-display dropdown sections, each its own canvas block (docs/panel-resize.md).
    @Published var resolutionOpenIDs: Set<CGDirectDisplayID> = []
    @Published var allResolutionsOpenIDs: Set<CGDirectDisplayID> = []
    @Published var refreshOpenIDs: Set<CGDirectDisplayID> = []
    @Published var rotationOpenIDs: Set<CGDirectDisplayID> = []
    @Published var profileOpenIDs: Set<CGDirectDisplayID> = []
    @Published var imageOpenIDs: Set<CGDirectDisplayID> = []
    @Published var inputOpenIDs: Set<CGDirectDisplayID> = []

    func collapseAll() {
        showTools = false
        showVirtualDisplays = false
        showArrangement = false
        showKeepAwakeTimes = false
        showSettings = false
        expandedDisplayIDs.removeAll()
        resolutionOpenIDs.removeAll()
        allResolutionsOpenIDs.removeAll()
        refreshOpenIDs.removeAll()
        rotationOpenIDs.removeAll()
        profileOpenIDs.removeAll()
        imageOpenIDs.removeAll()
        inputOpenIDs.removeAll()
    }

    func retainDisplays(_ valid: Set<CGDirectDisplayID>) {
        expandedDisplayIDs.formIntersection(valid)
        resolutionOpenIDs.formIntersection(valid)
        allResolutionsOpenIDs.formIntersection(valid)
        refreshOpenIDs.formIntersection(valid)
        rotationOpenIDs.formIntersection(valid)
        profileOpenIDs.formIntersection(valid)
        imageOpenIDs.formIntersection(valid)
        inputOpenIDs.formIntersection(valid)
    }

    func openBinding(
        _ keyPath: ReferenceWritableKeyPath<PanelSectionState, Set<CGDirectDisplayID>>,
        _ id: CGDirectDisplayID
    ) -> Binding<Bool> {
        Binding(
            get: { self[keyPath: keyPath].contains(id) },
            set: {
                if $0 { self[keyPath: keyPath].insert(id) } else { self[keyPath: keyPath].remove(id) }
            }
        )
    }
}

/// Fixed panel width, natural-height sizing and the height reporter for the canvas.
struct BlockHost<Content: View>: View {
    let onHeight: (CGFloat) -> Void
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(width: 308)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
            // Top-glue: pin to .top so NSHostingView doesn't center a nested curtain's shorter mid-reveal
            // content (the top row drifts). Do not add .fixedSize: it defeats this fill.
            // Measured: see docs/ui-notes.md (PanelBlocks: BlockHost top-glue)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// An ExpandableRow bound to a PanelSectionState flag; observes it so the chevron re-renders.
struct ExpandableRowStateful: View {
    let icon: String
    var iconColor: Color = .blue
    var iconActive: Bool = true
    let label: String
    @ObservedObject var state: PanelSectionState
    let key: ReferenceWritableKeyPath<PanelSectionState, Bool>

    var body: some View {
        ExpandableRow(
            icon: icon,
            iconColor: iconColor,
            iconActive: iconActive,
            label: label,
            isExpanded: Binding(
                get: { state[keyPath: key] },
                set: { state[keyPath: key] = $0 }
            )
        )
    }
}

/// Display name row + inline brightness slider (the always-visible part of a section).
struct DisplayHeaderBlock: View {
    @ObservedObject var display: DisplayInfo
    @ObservedObject var state: PanelSectionState
    @ObservedObject private var settings = SettingsService.shared

    var body: some View {
        VStack(spacing: 0) {
            DisplayRowView(
                display: display,
                isExpanded: state.expandedDisplayIDs.contains(display.displayID),
                onToggleExpand: {
                    withAnimation(.panelResize) {
                        if state.expandedDisplayIDs.contains(display.displayID) {
                            state.expandedDisplayIDs.remove(display.displayID)
                        } else {
                            state.expandedDisplayIDs.insert(display.displayID)
                        }
                    }
                }
            )
            BrightnessSliderView(display: display, compact: true)
                .padding(.bottom, 4)

            if settings.showVolumeSliders {
                if display.volumeBackend == .cec {
                    TVVolumeButtons(display: display)
                } else if display.hasVolumeSlider {
                    VolumeSliderView(display: display)
                        .padding(.bottom, 4)
                }
            }
        }
        .padding(.top, state.firstDisplayUUID == display.displayUUID ? 0 : 8)
    }
}

/// A TV on HDMI-CEC takes remote keys only: one step down, mute, one step up. No level: the TV may relay
/// volume to a receiver with its own range, and it reports the level late (#371).
private struct TVVolumeButtons: View {
    @ObservedObject var display: DisplayInfo

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            EffectCircleButton(glyph: .symbol("speaker.fill"), label: "Volume Down", isOn: nil) {
                VolumeService.shared.stepVolume(for: display, up: false)
            }
            .buttonRepeatBehavior(.enabled)
            .frame(maxWidth: .infinity)
            EffectCircleButton(glyph: .symbol("speaker.slash.fill"), label: "Mute", isOn: display.tvMuted, keepsStateLine: true) {
                VolumeService.shared.toggleMute(for: display)
            }
            .frame(maxWidth: .infinity)
            EffectCircleButton(glyph: .symbol("speaker.wave.3.fill"), label: "Volume Up", isOn: nil) {
                VolumeService.shared.stepVolume(for: display, up: true)
            }
            .buttonRepeatBehavior(.enabled)
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }
}

/// Keep Awake: a power assertion against idle sleep, session-only. The switch holds it until turned off; the
/// row opens time limits (#274), which close on a pick.
struct KeepAwakeRow: View {
    @ObservedObject private var keepAwake = KeepAwakeService.shared
    @ObservedObject var state: PanelSectionState
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            MenuItemIcon(systemName: "cup.and.saucer.fill", color: .orange, active: keepAwake.isActive)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Keep Awake")
                    .font(.body)
                if let until = keepAwake.until {
                    Text("Until \(until.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundColor(.secondaryReadable)
                }
            }
            // The title, not the row: the switch stays its own element.
            .rowButton { withAnimation(.panelResize) { state.showKeepAwakeTimes.toggle() } }
            .accessibilityHint("Click to expand or collapse this section")
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .regular))
                .foregroundColor(.secondary)
                .rotationEffect(.degrees(state.showKeepAwakeTimes ? 90 : 0))
                .accessibilityHidden(true)
            Toggle("Keep Awake", isOn: Binding(
                get: { keepAwake.isActive },
                set: { on in
                    withAnimation(.panelResize) {
                        keepAwake.setActive(on)
                        if !on { state.showKeepAwakeTimes = false }
                    }
                }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .menuRowHover(isHovered)
        .contentShape(Rectangle())
        .onTapGesture {
            guard PanelOpenGuard.allowsActivation else { return }
            withAnimation(.panelResize) { state.showKeepAwakeTimes.toggle() }
        }
        .onHover { isHovered = $0 }
    }
}

struct KeepAwakeTimesBlock: View {
    @ObservedObject private var keepAwake = KeepAwakeService.shared
    @ObservedObject var state: PanelSectionState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(KeepAwakeDuration.allCases) { duration in
                CheckmarkRow(label: duration.label,
                             isSelected: keepAwake.isActive && keepAwake.duration == duration) {
                    guard PanelOpenGuard.allowsActivation else { return }
                    withAnimation(.panelResize) {
                        keepAwake.start(duration)
                        state.showKeepAwakeTimes = false
                    }
                }
            }
        }
        .padding(.bottom, 2)
    }
}

/// Saved, off by default, unlike Keep Awake; see EdgeCrossingService. Hidden with one display (no shared
/// edge).
struct EdgeCrossingRow: View {
    @ObservedObject private var settings = SettingsService.shared
    @EnvironmentObject private var displayManager: DisplayManager

    var body: some View {
        if displayManager.displays.count > 1 {
            toggle
        }
    }

    private var toggle: some View {
        Toggle(isOn: $settings.crossDisplayGaps) {
            HStack(spacing: 8) {
                MenuItemIcon(systemName: "cursorarrow.motionlines", color: .purple, active: settings.crossDisplayGaps)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Cross Unaligned Edges")
                        .font(.body)
                    Text("The pointer jumps to the nearest display where edges don't line up")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .accessibilityElement(children: .combine)
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
    }
}

struct UpdateBlockView: View {
    @ObservedObject private var updateService = UpdateService.shared

    var body: some View {
        if updateService.hasUpdate, let ver = updateService.latestVersion {
            UpdateRow(version: ver) { updateService.installUpdate() }
        }
    }
}

struct PanelFooterBlock: View {
    @State private var quitHovered = false

    var body: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.25).padding(.horizontal, 12)
            HStack {
                Text("Quit Crisp")
                    .font(.body)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 3)
            .menuRowHover(quitHovered)
            .contentShape(Rectangle())
            .onTapGesture {
                NSApplication.shared.terminate(nil)
            }
            .onHover { quitHovered = $0 }
            .rowButton { NSApplication.shared.terminate(nil) }
            .padding(.top, 4)
        }
        .padding(.bottom, 8)
    }
}
