import SwiftUI
import ApplicationServices

// MARK: - Shared Icon Helper

/// Colored circular SF Symbol chip, macOS 26 Control Center style; inactive rows render a bare monochrome
/// glyph.
struct MenuItemIcon: View {
    let systemName: String
    var color: Color = .blue
    var active: Bool = true
    /// Optical size compensation: sparse glyphs read smaller than dense ones.
    var glyphSize: CGFloat = 13

    /// Colored chips keep the filled glyph; the inactive chip takes the outline twin when one exists.
    private var glyph: String {
        guard !active else { return systemName }
        let outline = systemName.replacingOccurrences(of: ".fill", with: "")
        return NSImage(systemSymbolName: outline, accessibilityDescription: nil) != nil ? outline : systemName
    }

    var body: some View {
        // One view, not two branches, so active<->inactive cross-fades instead of hard-swapping.
        Image(systemName: glyph)
            .font(.system(size: glyphSize, weight: .regular))
            // Full label strength, not .secondary: color, not glyph dimness, marks inactive.
            .foregroundColor(active ? .white : .primary)
            .frame(width: 26, height: 26)
            .background(Circle().fill(active ? color : Color.primary.opacity(0.10)))
            // Decoration beside a text that says the same.
            .accessibilityHidden(true)
            // Same curve as the panel's section reveal.
            .animation(.panelResize, value: active)
    }
}

/// Native menus ignore activation briefly after opening, so a fast second status-item click can't hit the row
/// under the cursor. Same rule here.
@MainActor
enum PanelOpenGuard {
    static var openedAt = Date.distantPast
    static var allowsActivation: Bool { Date().timeIntervalSince(openedAt) > 0.25 }
    /// While true, the panel ignores resign-key and outside-click dismissal. Set around system-modal prompts
    /// we raise (e.g. the HiDPI-override admin dialog).
    static var suppressAutoDismiss = false {
        didSet { if suppressAutoDismiss { suppressGeneration &+= 1 } }
    }
    /// Bumped per suppression window so a delayed reset from an older one can't clear a newer one.
    static var suppressGeneration = 0
    /// Ignore bare resign-key dismissals until this instant: WindowServer steals key focus briefly after some
    /// settle operations.
    static var resignKeyGraceUntil = Date.distantPast
    /// True while a SwiftUI `Menu` (e.g. a row's ⋯) tracks: it renders outside the panel frame, so a
    /// click on it would read as an outside click.
    static var isMenuTracking = false
    /// True while an in-panel confirmation alert shows, so a resign-key can't tear the panel down
    /// mid-decision.
    static var isConfirmationActive = false
}

@MainActor
enum PanelMetrics {
    /// Set per screen on open; the viewport scrolls only when content exceeds the screen.
    static var maxContentHeight: CGFloat = 600
}

extension Notification.Name {
    /// Posted once the panel has hidden, so the menu content resets transient UI and reopens fresh.
    static let crispPanelDidClose = Notification.Name("crisp.panelDidClose")

    /// Posted on each open so views mirroring live external state re-read it (the view mounts once, so
    /// .onAppear won't re-fire).
    static let crispPanelDidOpen = Notification.Name("crisp.panelDidOpen")

    /// Stops a shortcut recording in progress; a recorder's onDisappear alone is too late (after the close
    /// animation).
    static let crispStopShortcutRecording = Notification.Name("crisp.stopShortcutRecording")
}

extension Animation {
    /// Shared by the SwiftUI curtains inside blocks and the panel FrameSpring (PanelCanvas); change both
    /// here.
    static let panelResizeDuration: Double = 0.16
    /// The one curve every panel size change shares: the Control Center spring for list expansion.
    static let panelResize = Animation.smooth(duration: panelResizeDuration)
}

/// Native list expansion (Wi-Fi "Other Networks"): content is always laid out at full size; expanding
/// uncovers it downward. No fade, no squash.
struct CurtainReveal: ViewModifier {
    let isExpanded: Bool
    @State private var naturalHeight: CGFloat = 0
    func body(content: Content) -> some View {
        content
            // Natural height even while the frame clamps to 0, so rows never compress during the reveal.
            .fixedSize(horizontal: false, vertical: true)
            // A nested curtain changes this height in one step; re-animate with the shared spring or rows
            // below jump.
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                withAnimation(.panelResize) { naturalHeight = newHeight }
            }
            // Numeric endpoints (not nil) so the toggle is always animatable.
            .frame(height: isExpanded ? naturalHeight : 0, alignment: .top)
            .clipped()
            // .clipped() only clips drawing; this also blocks clicks and VoiceOver.
            .allowsHitTesting(isExpanded)
            .accessibilityHidden(!isExpanded)
    }
}

extension View {
    func curtainReveal(_ isExpanded: Bool) -> some View {
        modifier(CurtainReveal(isExpanded: isExpanded))
    }
}

/// Control Center row hover: a rounded highlight inset from the panel edges.
struct MenuRowHover: ViewModifier {
    let isHovered: Bool
    func body(content: Content) -> some View {
        content.background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(isHovered ? 0.08 : 0))
                .padding(.horizontal, 5)
        )
    }
}

extension View {
    func menuRowHover(_ isHovered: Bool) -> some View {
        modifier(MenuRowHover(isHovered: isHovered))
    }

    /// A tap gesture gives VoiceOver, Voice Control and Switch Control nothing to press. This makes the row one
    /// button element whose press runs the same action as the click.
    func rowButton(_ action: @escaping () -> Void) -> some View {
        accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).accessibilityAction(.default, action)
    }
}

extension View {
    /// Pin scroll content to the top during expansion, or the offset re-anchors and content shifts up.
    /// Role-scoped anchors are macOS 15+; the all-roles anchor on 14 is close enough.
    @ViewBuilder func topAnchoredScroll() -> some View {
        if #available(macOS 15.0, *) {
            self.defaultScrollAnchor(.top, for: .sizeChanges)
                .defaultScrollAnchor(.top, for: .initialOffset)
        } else {
            self.defaultScrollAnchor(.top)
        }
    }
}

// MARK: - SectionDivider

/// The one section separator used across the panel.
struct SectionDivider: View {
    var body: some View {
        Divider()
            .opacity(0.5)
            .padding(.horizontal, 12)
            .padding(.vertical, 3)
    }
}

// MARK: - SectionHeader

/// Secondary text that clears WCAG AA on the light popover; system .secondary falls short. Dark mode keeps
/// the system color.
/// Measured: see docs/ui-notes.md (Color.secondaryReadable)
extension Color {
    static let secondaryReadable = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .secondaryLabelColor
            : NSColor(white: 0.40, alpha: 1.0)
    })
}

extension Color {
    /// Group headers are dimmer than row values, as in the Battery menu (measured in dark mode: header about
    /// 40% white, secondary label 55%). Light mode keeps secondaryReadable.
    static let groupHeader = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.40)
            : NSColor(white: 0.40, alpha: 1.0)
    })
}

/// Group label in the native menu idiom ("Known Networks", "Energy Mode"): a small semibold caption above a
/// group of rows.
struct SectionHeader: View {
    let title: String
    var body: some View {
        Text(LocalizedStringKey(title))
            .font(.callout)
            .fontWeight(.semibold)
            .foregroundStyle(Color.groupHeader)
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 3)
    }
}

// MARK: - ExpandableRow

struct ExpandableRow: View {
    let icon: String
    var iconColor: Color = .blue
    var iconActive: Bool = true
    let label: String
    var subtitle: String? = nil
    @Binding var isExpanded: Bool
    @State private var isHovered = false

    /// Resolve the key through NSLocalizedString: Text(String) does not auto-localize.
    private var localizedLabel: String {
        NSLocalizedString(label, comment: "")
    }

    var body: some View {
        HStack {
            MenuItemIcon(systemName: icon, color: iconColor, active: iconActive)
            Text(localizedLabel).font(.body)
            Spacer()
            if let sub = subtitle, !sub.isEmpty {
                Text(sub)
                    .font(.caption)
                    .foregroundColor(.secondaryReadable)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .regular))
                .foregroundColor(.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        // Hover highlight only; the native "Other Networks" header stays flat when expanded (just the chevron
        // rotates).
        .menuRowHover(isHovered)
        .contentShape(Rectangle())
        .onTapGesture {
            guard PanelOpenGuard.allowsActivation else { return }
            toggle()
        }
        .onHover { isHovered = $0 }
        .rowButton(toggle)
        .accessibilityLabel(isExpanded ? "\(localizedLabel), expanded" : "\(localizedLabel), collapsed")
        .accessibilityValue(subtitle ?? "")
        .accessibilityHint("Click to expand or collapse this section")
    }

    /// Content and window move as one: SwiftUI interpolates the layout, the panel window tracks it via
    /// onGeometryChange.
    private func toggle() {
        withAnimation(.panelResize) { isExpanded.toggle() }
    }
}

// MARK: - UpdateRow

/// Update notice styled as a normal menu row, not a tinted banner.
struct UpdateRow: View {
    let version: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack {
            MenuItemIcon(systemName: "arrow.down.to.line", color: .green)
            Text("Update Available").font(.body)
            Spacer()
            Text("v\(version)")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .menuRowHover(isHovered)
        .contentShape(Rectangle())
        .onTapGesture {
            guard PanelOpenGuard.allowsActivation else { return }
            action()
        }
        .onHover { hovering in
            isHovered = hovering
            if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        .rowButton(action)
        .accessibilityLabel("Update available, version \(version)")
        .accessibilityHint("Click to open the release page")
    }
}

// MARK: - SettingSwitchRow

/// A switch row: the panel's icon row, or a plain toggle in Advanced Settings (no icon chips,
/// docs/DESIGN.md).
struct SettingSwitchRow: View {
    let inForm: Bool
    let icon: String
    let color: Color
    let label: LocalizedStringKey
    @Binding var isOn: Bool
    var disabled = false

    var body: some View {
        if inForm {
            Toggle(label, isOn: $isOn).disabled(disabled)
        } else {
            HStack {
                MenuItemIcon(systemName: icon, color: color, active: isOn)
                Text(label)
                    .font(.body)
                Spacer()
                Toggle("", isOn: $isOn)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(disabled)
            }
            // One named switch for VoiceOver, not a text and a switch with no name.
            .accessibilityElement(children: .combine)
            .padding(.horizontal, 12)
            .padding(.vertical, 3)
        }
    }
}

// MARK: - SupportRow

/// Optional "buy me a coffee" link, styled as a normal menu row. Never a popup or launch-time nag.
struct SupportRow: View {
    // Owned by the parent so its panel-close handler can collapse it.
    @Binding var expanded: Bool

    // Shared with Advanced Settings > About.
    static let kofi = "https://ko-fi.com/didriksg"
    static let afdian = "https://ifdian.net/a/didriksg"
    static let github = "https://github.com/sponsors/didriksg"

    /// Payment region can't be detected in a sideloaded app, so the submenu lists every link and this only
    /// orders them: mainland China prefers Afdian (WeChat/Alipay) over Ko-fi/GitHub.
    static var prefersChinese: Bool {
        Locale.current.region?.identifier == "CN"
            || Bundle.main.preferredLocalizations.first?.hasPrefix("zh-Hans") == true
    }

    /// Drop "(Afdian)" when the UI language is Chinese (not region).
    static var afdianTitle: String {
        Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true
            ? "爱发电" : "爱发电 (Afdian)"
    }

    var body: some View {
        VStack(spacing: 0) {
            ExpandableRow(
                icon: "heart.fill",
                iconColor: .pink,
                label: "Support Crisp",
                isExpanded: $expanded
            )

            // Always laid out so the curtain glides open with the panel spring.
            VStack(spacing: 0) {
                if Self.prefersChinese {
                    SupportLinkRow(title: Self.afdianTitle, url: Self.afdian)
                    SupportLinkRow(title: "Ko-fi", url: Self.kofi)
                    SupportLinkRow(title: "GitHub Sponsors", url: Self.github)
                } else {
                    SupportLinkRow(title: "Ko-fi", url: Self.kofi)
                    SupportLinkRow(title: "GitHub Sponsors", url: Self.github)
                    SupportLinkRow(title: Self.afdianTitle, url: Self.afdian)
                }
            }
            .padding(.leading, 8)
            .curtainReveal(expanded)
        }
    }
}

/// Opens the Advanced Settings window (docs/DESIGN.md). An action, not a disclosure, so no chevron.
private struct AdvancedSettingsRow: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            MenuItemIcon(systemName: "slider.horizontal.3", active: false)
                .accessibilityHidden(true)
            Text("Advanced Settings…")
                .font(.body)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .menuRowHover(isHovered)
        .contentShape(Rectangle())
        .onTapGesture {
            guard PanelOpenGuard.allowsActivation else { return }
            action()
        }
        .onHover { isHovered = $0 }
        .rowButton(action)
    }
}

/// External-link row in the Support submenu. Brand names are verbatim: never localized or number-grouped.
private struct SupportLinkRow: View {
    let title: String
    let url: String
    @State private var isHovered = false

    var body: some View {
        HStack {
            Text(verbatim: title)
                .font(.body)
            Spacer()
            Image(systemName: "arrow.up.forward")
                .font(.caption)
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .menuRowHover(isHovered)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onHover { hovering in
            isHovered = hovering
            if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        .rowButton(open)
        .accessibilityLabel(Text(verbatim: title))
    }

    private func open() {
        guard let link = URL(string: url) else { return }
        NSWorkspace.shared.open(link)
    }
}

// MARK: - SettingsView

struct SettingsView: View {
    @ObservedObject private var settings = SettingsService.shared
    // Stays mounted across panel opens, so reset expansion state explicitly on close.
    @State private var showSupport = false
    // Key access isn't observable; re-read on every open or the section shows stale state after a grant in
    // System Settings.
    @State private var keyAccess = BrightnessKeyService.shared.access
    @EnvironmentObject var displayManager: DisplayManager
    let openAdvancedSettings: () -> Void

    private var physicalDisplays: [DisplayInfo] {
        displayManager.displays.filter {
            !VirtualDisplayService.shared.isVirtualDisplay($0.displayID)
        }
    }

    /// Opt-in switch for brightness-key redirection, shown only while the keys can't work: the in-context
    /// trigger for the trust prompt. On macOS 27.3 the grant takes steps in System Settings, shown under the
    /// switch; a "Choose Apps" grant gets a warning (#365).
    private struct BrightnessKeysPermissionNotice: View {
        let access: KeyAccess
        // ponytail: local intent so the switch animates on tap; harmless if denied.
        @State private var requesting = BrightnessKeyService.shared.asked

        private var splitPermissions: Bool {
            if #available(macOS 27.3, *) { return true }
            return false
        }

        private var isOn: Bool { requesting || access == .pending }

        var body: some View {
            if access == .limited {
                limitedNotice
            } else {
                askRow
            }
        }

        private var limitedNotice: some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    MenuItemIcon(systemName: "exclamationmark", color: .orange)
                        .accessibilityHidden(true)
                    Text("Brightness and volume keys")
                        .font(.body)
                    Spacer()
                }
                // swiftlint:disable:next line_length - localized literal, splitting would change its catalog key
                Text("Crisp was added with Choose Apps, which cannot reach the keys. In System & App Protection Override, remove Crisp with −, then add it again with Override System Protections.")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open System Settings") { BrightnessKeyService.openSettings() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }

        private var steps: some View {
            KeyPermissionSteps(inForm: false)
                .controlSize(.small)
                .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }

        private var askRow: some View {
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: Binding(
                    get: { isOn },
                    set: { on in
                        requesting = on
                        if on {
                            BrightnessKeyService.requestAccess()
                        } else {
                            BrightnessKeyService.shared.asked = false
                            BrightnessKeyService.shared.stop()
                        }
                    }
                )) {
                    HStack(spacing: 8) {
                        MenuItemIcon(systemName: "keyboard", color: .accentColor, active: isOn)
                            .accessibilityHidden(true)
                        Text("Brightness and volume keys")
                            .font(.body)
                        Spacer()
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityElement(children: .combine)

                if splitPermissions && isOn {
                    steps
                } else {
                    Group {
                        if splitPermissions {
                            Text("Lets them control external displays. Needs System & App Protection Override once, no restart.")
                        } else {
                            Text("Lets them control external displays. Needs Accessibility access once, no restart.")
                        }
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                // Back from System Settings without a grant: un-stick the toggle, except on 27.3, where the
                // steps are what the user returns for.
                if !splitPermissions && !AXIsProcessTrusted() { requesting = false }
            }
            .onReceive(NotificationCenter.default.publisher(for: .crispPanelDidOpen)) { _ in
                // The switch may have been changed in the Keyboard tab.
                if splitPermissions { requesting = BrightnessKeyService.shared.asked }
            }
        }
    }

    var body: some View {
        // spacing 0: each row pads itself.
        VStack(alignment: .leading, spacing: 0) {
            // Behavior preference, not a display feature: outside the Tools group, shown with no external
            // connected.
            AutoBrightnessView()

            // Hidden unless more than one brightness slider exists.
            if physicalDisplays.count > 1 {
                Toggle(isOn: Binding(
                    get: { settings.showCombinedBrightness },
                    set: { newValue in withAnimation(.panelResize) { settings.showCombinedBrightness = newValue } }
                )) {
                    HStack(spacing: 8) {
                        MenuItemIcon(systemName: "sun.min.fill", color: .yellow, active: settings.showCombinedBrightness)
                            .accessibilityHidden(true)
                        Text("Show Combined Brightness")
                            .font(.body)
                        Spacer()
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityElement(children: .combine)
                .padding(.horizontal, 12)
                .padding(.vertical, 3)
            }

            // Only where the combined volume slider can appear (volume sliders shown, two or more externals
            // with DDC volume).
            if settings.showVolumeSliders,
               physicalDisplays.filter({ !$0.isBuiltin && $0.volumeSupported }).count > 1 {
                Toggle(isOn: Binding(
                    get: { settings.showCombinedVolume },
                    set: { newValue in withAnimation(.panelResize) { settings.showCombinedVolume = newValue } }
                )) {
                    HStack(spacing: 8) {
                        MenuItemIcon(systemName: "hifispeaker.2.fill", color: .blue, active: settings.showCombinedVolume)
                            .accessibilityHidden(true)
                        Text("Show Combined Volume")
                            .font(.body)
                        Spacer()
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityElement(children: .combine)
                .padding(.horizontal, 12)
                .padding(.vertical, 3)
            }

            // Asks while the keys can't work: without access they reach only the built-in. Which displays
            // they adjust is set in Advanced Settings > Keyboard.
            if keyAccess != .full {
                BrightnessKeysPermissionNotice(access: keyAccess)
            }

            AdvancedSettingsRow(action: openAdvancedSettings)

            SectionDivider()

            Text("Crisp v\(UpdateService.shared.currentVersion)")
                .font(.caption)
                .foregroundColor(.secondaryReadable)
                .padding(.horizontal, 12)

            // Tucked next to the version stamp; no popup, no launch nag.
            SupportRow(expanded: $showSupport)
        }
        .padding(.vertical, 6)
        .onReceive(NotificationCenter.default.publisher(for: .crispPanelDidOpen)) { _ in
            keyAccess = BrightnessKeyService.shared.access  // see keyAccess's declaration above
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Also refresh on reactivate, so the notice goes away after a grant.
            keyAccess = BrightnessKeyService.shared.access
        }
        .onReceive(NotificationCenter.default.publisher(for: .crispPanelDidClose)) { _ in
            showSupport = false
        }
    }
}

// MARK: - DisplayRowView

struct DisplayRowView: View {
    @ObservedObject var display: DisplayInfo
    @EnvironmentObject var displayManager: DisplayManager
    @ObservedObject private var settings = SettingsService.shared
    @ObservedObject private var toggleService = PhysicalDisplayToggleService.shared
    @ObservedObject private var errors = ConnectionErrors.shared
    @State private var isHovered: Bool = false
    @State private var busy = false

    let isExpanded: Bool
    let onToggleExpand: () -> Void

    /// Same rule as the Disconnect row: never offered for the last viewable screen.
    private var showsSwitch: Bool {
        settings.showConnectionSwitches && toggleService.isSupported
            && !toggleService.wouldLeaveNoActiveDisplay(display.displayID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row
            if let msg = errors.messages[display.displayUUID] {
                Text(msg)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 4)
            }
        }
    }

    /// The size, plus "HiDPI" when on and the size also has a 1x mode (#369; same twin rule as the HiDPI
    /// shortcut). Off gets no word: the 1x mode is often native.
    private static func subtitle(_ mode: DisplayMode, in modes: [DisplayMode]) -> String {
        guard mode.isHiDPI, HotkeyService.hiDPITwin(of: mode, in: modes) != nil else { return mode.resolutionString }
        return String(localized: "\(mode.resolutionString) HiDPI")
    }

    private var row: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(display.name)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let mode = display.currentDisplayMode {
                    Text(Self.subtitle(mode, in: display.availableModes))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if showsSwitch {
                connectionSwitch.hidden()
            } else {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundColor(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        // .contentShape after the padding, so the clickable area matches the highlight.
        .contentShape(Rectangle())
        .onTapGesture {
            guard PanelOpenGuard.allowsActivation else { return }
            onToggleExpand()
        }
        .menuRowHover(isHovered)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings") {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                Label("Open in System Settings", systemImage: "display")
            }

            Divider()

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(display.name, forType: .string)
            } label: {
                Label("Copy Display Name", systemImage: "doc.on.doc")
            }
        }
        .rowButton(onToggleExpand)
        .accessibilityLabel(Text(verbatim: String(localized: "Display: \(display.name)") + "\(display.isMain ? NSLocalizedString(", main display", comment: "") : "")\(isExpanded ? NSLocalizedString(", expanded", comment: "") : NSLocalizedString(", collapsed", comment: ""))"))
        .accessibilityValue(display.currentDisplayMode.map { Self.subtitle($0, in: display.availableModes) } ?? "")
        .accessibilityHint("Click to expand the control panel")
        // Laid over the row so the row's tap and VoiceOver label don't reach the switch.
        .overlay(alignment: .trailing) {
            if showsSwitch { connectionSwitch.padding(.trailing, 14) }
        }
    }

    private var connectionSwitch: some View {
        Toggle(isOn: Binding(get: { !busy }, set: { if !$0 { disconnect() } })) {
            Text(verbatim: display.name)
        }
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.regular)
        .disabled(busy)
    }

    private func disconnect() {
        guard PanelOpenGuard.allowsActivation, !busy else { return }
        busy = true
        errors.clear(display.displayUUID)
        Task { @MainActor in
            let result = await toggleService.disconnect(display)
            displayManager.refreshDisplays()
            if case .failure(let err) = result { errors.show(err.description, for: display.displayUUID) }
            busy = false
        }
    }
}
