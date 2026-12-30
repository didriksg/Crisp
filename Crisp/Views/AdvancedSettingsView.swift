import SwiftUI

// The three tabs of the Advanced Settings window. A setting goes here when Crisp works fully without it
// (docs/DESIGN.md); a row that doesn't apply on this Mac is hidden.

// MARK: - General

struct AdvancedGeneralTab: View {
    @ObservedObject private var settings = SettingsService.shared
    @ObservedObject private var autoBrightness = AutoBrightnessService.shared
    @ObservedObject private var menuBarIcon = MenuBarIconVisibility.shared
    @EnvironmentObject var displayManager: DisplayManager
    @State private var cliInstalled = CrispctlInstaller.isInstalled

    private var physicalDisplays: [DisplayInfo] {
        displayManager.displays.filter { !VirtualDisplayService.shared.isVirtualDisplay($0.displayID) }
    }

    private var showsCombinedVolume: Bool {
        settings.showVolumeSliders
            && physicalDisplays.filter { !$0.isBuiltin && $0.hasVolumeSlider }.count > 1
    }

    private var hasBuiltinAndExternal: Bool {
        physicalDisplays.contains(where: { $0.isBuiltin }) && physicalDisplays.contains(where: { !$0.isBuiltin })
    }

    /// Auto Brightness follows the built-in's own brightness. Still shown while on so it can be turned off;
    /// read from the display list since the service's read exists only while tracking.
    private var showsAutoBrightness: Bool {
        physicalDisplays.contains(where: { $0.isBuiltin }) || autoBrightness.isEnabled
    }

    /// 100% is Crisp's match from the rated nits; the effective ratio would read as a second, unrelated
    /// number.
    private var ratioPercent: Int {
        Int((settings.combinedBuiltinBrightnessFactor * 100).rounded())
    }

    var body: some View {
        let showsSwitches = PhysicalDisplayToggleService.shared.isSupported
        // No built-in to turn off with no battery (a disconnected built-in leaves the display list, so the
        // battery is the laptop test), nor on Intel.
        let showsAutoDisconnect = showsSwitches && PhysicalDisplayToggleService.hasBattery
        Form {
            Section {
                Toggle("Launch at Login", isOn: Binding(
                    get: { settings.launchAtLogin },
                    set: { newValue in
                        if newValue { LaunchService.shared.enable() } else { LaunchService.shared.disable() }
                        settings.launchAtLogin = LaunchService.shared.isEnabled
                    }
                ))
                if menuBarIcon.isVisible {
                    Toggle("Show in Menu Bar", isOn: $menuBarIcon.isVisible)
                } else {
                    CenteredToggle(title: "Show in Menu Bar",
                                   detail: Text("Crisp works from the menu bar, one click from your displays."),
                                   isOn: $menuBarIcon.isVisible)
                }
            }
            Section("Brightness") {
                if showsAutoBrightness {
                    CenteredToggle(title: "Auto Brightness",
                                   detail: Text("External displays follow the built-in display's brightness"),
                                   isOn: $autoBrightness.isEnabled)
                    if autoBrightness.isEnabled {
                        CenteredToggle(title: "Keep display offsets",
                                       detail: Text("External displays follow the built-in but keep the difference you set"),
                                       isOn: $autoBrightness.relativeMode)
                    }
                }
                Toggle("Show Combined Brightness", isOn: $settings.showCombinedBrightness)
                let usesLuminanceMatching = settings.showCombinedBrightness
                    || autoBrightness.isEnabled
                    || settings.brightnessKeyTarget != .underCursor
                if usesLuminanceMatching && physicalDisplays.count > 1 {
                    CenteredToggle(title: "Match brightness by luminance",
                                   detail: Text("Matched by each display's rated nits"),
                                   isOn: $settings.matchBrightnessByLuminance)
                }
                if settings.matchBrightnessByLuminance && usesLuminanceMatching && hasBuiltinAndExternal {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Absolute brightness ratio")
                            Spacer()
                            Text("\(ratioPercent)%").monospacedDigit().foregroundStyle(.secondary)
                        }
                        Slider(
                            value: $settings.combinedBuiltinBrightnessFactor,
                            in: CombinedBrightnessMath.builtinAdjustmentRange
                        )
                        .accessibilityLabel("Absolute brightness ratio")
                        .accessibilityValue("\(ratioPercent)%")
                        Text("From each panel's rated nits. HDR monitors report their HDR peak, "
                             + "so lower this if the built-in runs too bright")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                CenteredToggle(title: "Smooth brightness changes",
                               detail: Text("External displays fade to a new brightness. Off, the change is instant."),
                               isOn: $settings.smoothBrightnessChanges)
            }
            Section("Volume") {
                Toggle("Show Volume Sliders", isOn: $settings.showVolumeSliders)
                if showsCombinedVolume {
                    Toggle("Show Combined Volume", isOn: $settings.showCombinedVolume)
                }
            }
            if showsAutoDisconnect {
                Section("Displays") {
                    CenteredToggle(title: "Auto-Disconnect Built-in",
                                   detail: Text("Turns the built-in display off while an external display is connected"),
                                   isOn: $settings.disconnectBuiltinWhenDocked)
                    .onChange(of: settings.disconnectBuiltinWhenDocked) { _, isOn in
                        if isOn {
                            PhysicalDisplayToggleService.shared.reapplyParkedIfDocked()
                        } else {
                            PhysicalDisplayToggleService.shared.clearParked()
                        }
                    }
                }
            }
            if showsSwitches {
                Section("Menu Bar") {
                    CenteredToggle(title: "Show Connection Switches",
                                   detail: Text("A switch on each display row that disconnects it"),
                                   isOn: $settings.showConnectionSwitches)
                }
            }
            if !KeepAwakeService.isDisabledByPolicy {
                Section("Keep Awake") {
                    CenteredToggle(title: "Show in Menu Bar",
                                   detail: Text("Click the cup to turn Keep Awake on or off, right-click it for a time limit"),
                                   isOn: $settings.showKeepAwakeInMenuBar)
                    CenteredToggle(title: "Keep Displays On",
                                   detail: Text("Off, the Mac stays awake and the displays still sleep on their normal timer"),
                                   isOn: $settings.keepAwakeDisplaysOn)
                }
            }
            if CrispctlInstaller.isAvailable {
                Section("Automation") {
                    CenteredToggle(title: "Command Line Tool", detail: Text("Links crispctl into /usr/local/bin"), isOn: Binding(
                        get: { cliInstalled },
                        set: { newValue in
                            Task {
                                if newValue { await CrispctlInstaller.install() } else { await CrispctlInstaller.uninstall() }
                                cliInstalled = CrispctlInstaller.isInstalled
                            }
                        }
                    ))
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)  // the window's scroll view scrolls; this one took the wheel
        .onAppear {
            cliInstalled = CrispctlInstaller.isInstalled
            settings.launchAtLogin = LaunchService.shared.isEnabled  // may change in System Settings
        }
        .frame(maxWidth: .infinity)  // the window sets the width, scroll bar included
    }
}

// MARK: - Keyboard

/// Curated global-shortcut actions (#61, #160, #23). Per-preset shortcuts live on the presets.
struct AdvancedKeyboardTab: View {
    @ObservedObject private var inputService = InputSwitchService.shared
    @ObservedObject private var settings = SettingsService.shared
    @ObservedObject private var displayToggle = PhysicalDisplayToggleService.shared
    @EnvironmentObject var displayManager: DisplayManager
    // Until the keys can work the section asks for access (the panel asks too); then it picks which displays
    // the keys adjust. Access isn't observable, so it is re-read when Crisp becomes active.
    @State private var keyAccess = BrightnessKeyService.shared.access
    /// Turned on in this window: on macOS 27.3 the steps show under it.
    @State private var requesting = BrightnessKeyService.shared.asked

    private var splitPermissions: Bool {
        if #available(macOS 27.3, *) { return true }
        return false
    }

    private var volumeDisplays: [DisplayInfo] {
        displayManager.displays.filter { !$0.isBuiltin && $0.volumeSupported }
    }

    var body: some View {
        Form {
            Section {
                if keyAccess == .full {
                    Picker("Brightness Keys", selection: $settings.brightnessKeyTarget) {
                        ForEach(BrightnessKeyTarget.allCases, id: \.self) { Text(targetName($0)).tag($0) }
                    }
                    if settings.brightnessKeyTarget == .selected {
                        ForEach(displayManager.displays) { display in
                            Toggle(display.name, isOn: Binding(
                                get: { settings.brightnessKeySelectedDisplayUUIDs.contains(display.displayUUID) },
                                set: { isOn in
                                    if isOn {
                                        settings.brightnessKeySelectedDisplayUUIDs.insert(display.displayUUID)
                                    } else {
                                        settings.brightnessKeySelectedDisplayUUIDs.remove(display.displayUUID)
                                    }
                                }
                            ))
                        }
                    }
                    Picker("Volume Keys", selection: $settings.volumeKeyTarget) {
                        Text("Follow the audio output").tag(VolumeKeyTarget.audioOutput)
                        Text("Selected displays only").tag(VolumeKeyTarget.selected)
                    }
                    if settings.volumeKeyTarget == .selected {
                        ForEach(volumeDisplays) { display in
                            Toggle(display.name, isOn: Binding(
                                get: { settings.volumeKeySelectedDisplayUUIDs.contains(display.displayUUID) },
                                set: { isOn in
                                    if isOn {
                                        settings.volumeKeySelectedDisplayUUIDs.insert(display.displayUUID)
                                    } else {
                                        settings.volumeKeySelectedDisplayUUIDs.remove(display.displayUUID)
                                    }
                                }
                            ))
                        }
                    }
                } else if keyAccess == .limited {
                    // macOS 27.3 "Choose Apps": the tap is made but hears nothing (#365).
                    CenteredRow(
                        title: "Brightness and volume keys",
                        // swiftlint:disable:next line_length - localized literal, splitting would change its catalog key
                        detail: Text("Crisp was added with Choose Apps, which cannot reach the keys. In System & App Protection Override, remove Crisp with −, then add it again with Override System Protections.")
                            .foregroundColor(.orange)
                    ) {
                        Button("Open System Settings") { BrightnessKeyService.openSettings() }
                    }
                } else {
                    CenteredToggle(
                        title: "Brightness and volume keys",
                        detail: splitPermissions
                            ? Text("Lets them control external displays. Needs System & App Protection Override once, no restart.")
                            : Text("Lets them control external displays. Needs Accessibility access once, no restart."),
                        isOn: Binding(
                            get: { splitPermissions && (requesting || keyAccess == .pending) },
                            set: { on in
                                requesting = on
                                if on {
                                    BrightnessKeyService.requestAccess()
                                } else {
                                    BrightnessKeyService.shared.asked = false
                                }
                            }
                        )
                    )
                    if splitPermissions && (requesting || keyAccess == .pending) {
                        KeyPermissionSteps(inForm: true)
                    }
                }
            }
            Section {
                recorder("Toggle HiDPI", .hidpi)
                if displayToggle.canToggleBuiltin {
                    recorder("Toggle Built-in Display", .builtinDisplay)
                }
            } header: {
                Text("Display Shortcuts")
            } footer: {
                displayToggle.canToggleBuiltin
                    ? caption(Text("Toggle HiDPI switches the display under the pointer between HiDPI and the same size without it.")
                        + Text(verbatim: " ")
                        + Text("Toggle Built-in Display turns the built-in display off or back on while another display is active."))
                    : caption(Text("Toggle HiDPI switches the display under the pointer between HiDPI and the same size without it."))
            }
            ForEach(displayManager.displays.filter { inputService.isAvailable(for: $0) }) { display in
                InputShortcutSection(display: display)
            }
            ForEach(settings.inputBindings.filter { binding in
                !displayManager.displays.contains {
                    $0.displayUUID == binding.id.uuid && inputService.isAvailable(for: $0)
                }
            }) { binding in
                Section {
                    InputRecorder(action: binding.id, name: binding.name)
                } header: {
                    Text(verbatim: binding.name)
                }
            }
            Section {
                recorder("Brightness Up", .brightnessUp)
                recorder("Brightness Down", .brightnessDown)
            } header: {
                Text("Brightness Shortcuts")
            } footer: {
                caption(Text("They step brightness like the brightness keys, on the same displays."))
            }
            Section {
                recorder("Volume Up", .volumeUp)
                recorder("Volume Down", .volumeDown)
                recorder("Mute", .mute)
            } header: {
                Text("Volume Shortcuts")
            } footer: {
                // swiftlint:disable:next line_length - localized literal, splitting would change its catalog key
                caption(Text("They work like the volume keys, for the selected sound output, and need the same access as the brightness keys."))
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)  // the window's scroll view scrolls; this one took the wheel
        .onAppear {
            keyAccess = BrightnessKeyService.shared.access
            requesting = BrightnessKeyService.shared.asked
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            keyAccess = BrightnessKeyService.shared.access
            requesting = BrightnessKeyService.shared.asked
        }
        .frame(maxWidth: .infinity)  // the window sets the width, scroll bar included
    }

    private func targetName(_ target: BrightnessKeyTarget) -> String {
        switch target {
        case .underCursor: return String(localized: "Follow the pointer")
        case .allDisplays: return String(localized: "All connected displays")
        case .selected:    return String(localized: "Selected displays only")
        }
    }

    /// Commits at once: store, take the combo off whatever held it, re-register.
    private func recorder(_ label: String, _ action: ShortcutSettings.Action) -> some View {
        ShortcutRecorderRow(
            label: label,
            shortcut: Binding(
                get: { settings.shortcut(for: action) },
                set: { newValue in settings.assignStaticShortcut(newValue, to: action) }
            ),
            horizontalPadding: 0,
            stopsOnPanelClose: false
        )
    }

    private func caption(_ text: Text) -> some View {
        text
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct KeepConnectedRow: View {
    let uuid: String
    @ObservedObject private var service = InputSwitchService.shared
    @State private var explaining = false

    var body: some View {
        HStack {
            Toggle(isOn: Binding(
                get: { service.keepsConnected(uuid) },
                set: { service.setKeepConnected($0, for: uuid) }
            )) {
                Text("Keep Connected When Switching Inputs")
            }
            Button {
                explaining.toggle()
            } label: {
                Image(systemName: "exclamationmark.circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("About keeping the display connected")
            .popover(isPresented: $explaining) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Keep Connected When Switching Inputs").font(.headline)
                    Text("By default, Crisp disconnects this display so macOS moves windows to your other screens.")
                    // swiftlint:disable:next line_length
                    Text("Keeping it connected can speed up switching back, but windows and the pointer can stay on a screen you can’t see.")
                    Text("Some monitors require their physical input button to switch back.")
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 280, alignment: .leading)
                .padding()
            }
        }
    }
}

private struct InputShortcutSection: View {
    @ObservedObject var display: DisplayInfo
    @ObservedObject private var service = InputSwitchService.shared
    @ObservedObject private var settings = SettingsService.shared

    private var actions: [InputShortcut] {
        let uuid = display.displayUUID
        let mac = service.macInput[uuid]
        var ports = service.options(for: display)
        if let mac, !ports.contains(mac) { ports.append(mac) }
        var rows = ports.map { InputShortcut(uuid: uuid, input: $0, returnInput: nil) }
        if let mac {
            rows += ports.filter { $0 != mac }.map { InputShortcut(uuid: uuid, input: $0, returnInput: mac) }
        }
        // Keep saved shortcuts editable even if the monitor reports different capabilities.
        for binding in settings.inputBindings where binding.id.uuid == uuid && !rows.contains(binding.id) {
            rows.append(binding.id)
        }
        return rows
    }

    var body: some View {
        Section {
            KeepConnectedRow(uuid: display.displayUUID)
            ForEach(actions, id: \.self) { action in
                InputRecorder(action: action, name: display.name)
            }
        } header: {
            Text("Input Shortcuts") + Text(verbatim: " · " + display.name)
        } footer: {
            if service.macInput[display.displayUUID] == nil {
                Text("Choose this Mac’s input in the display menu to enable two-way shortcuts.")
            } else {
                Text("Press a ↔ shortcut again to switch back. The keyboard must stay connected to this Mac.")
            }
        }
        .task(id: display.displayUUID) { await service.readListIfNeeded(display) }
    }
}

private struct InputRecorder: View {
    let action: InputShortcut
    let name: String
    @ObservedObject private var settings = SettingsService.shared

    var body: some View {
        let prefix = action.returnInput.map { inputLabel($0) + " ↔ " } ?? ""
        ShortcutRecorderRow(
            label: prefix + inputLabel(action.input),
            shortcut: Binding(
                get: { settings.inputBindings.first { $0.id == action }?.shortcut },
                set: { settings.assignInputShortcut($0, to: action, name: name) }
            ),
            horizontalPadding: 0,
            stopsOnPanelClose: false
        )
    }
}

// MARK: - Displays

/// The connected displays as pictures, left to right as arranged, and the selected one's settings below. The
/// row scrolls sideways when they don't fit. Virtual displays have their own tab.
struct AdvancedDisplaysTab: View {
    @EnvironmentObject var displayManager: DisplayManager
    @State private var selection: CGDirectDisplayID?
    @State private var arranging = false

    var body: some View {
        let displays = advancedSettingsDisplays(displayManager.displays).sorted {
            ($0.bounds.minX, $0.bounds.minY) < ($1.bounds.minX, $1.bounds.minY)
        }
        let selected = displays.first(where: { $0.displayID == selection }) ?? displays.first
        VStack(spacing: 0) {
            let pictures = HStack(alignment: .bottom, spacing: 20) {
                ForEach(displays) { display in
                    DisplayPicture(display: display, isSelected: display.displayID == selected?.displayID)
                        .onTapGesture { selection = display.displayID }
                        .accessibilityAction { selection = display.displayID }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            let showsArrange = displayManager.displays.count > 1
            ZStack(alignment: .bottomLeading) {
                // Centred while the row fits, scrolled when it doesn't; equal insets keep the pictures clear
                // of the button.
                // ponytail: fixed inset for the button's width; measure it if a translation outgrows it.
                ViewThatFits(in: .horizontal) {
                    pictures.frame(maxWidth: .infinity)
                    ScrollView(.horizontal) { pictures }
                }
                .padding(.horizontal, showsArrange ? 100 : 0)
                if showsArrange {
                    Button("Arrange…") { arranging = true }
                        .padding(.leading, 20)
                        .padding(.bottom, 18)
                }
            }
            .zIndex(1)  // the notch draws over the divider
            Divider()
            if let selected {
                AdvancedDisplayPage(display: selected, displayManager: displayManager)
                    // Fresh controllers per display. The object, not the ID: a swapped ID gets a new entry.
                    .id(ObjectIdentifier(selected))
            }
        }
        .frame(maxWidth: .infinity)  // the window sets the width, scroll bar included
        .sheet(isPresented: $arranging) {
            VStack(alignment: .trailing, spacing: 12) {
                ArrangementView()
                    .environmentObject(displayManager)
                    .frame(width: 460)
                Button("Done") { arranging = false }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
    }
}

/// One display in the row: its wallpaper in the display's shape, sized by physical diagonal.
private struct DisplayPicture: View {
    @ObservedObject var display: DisplayInfo
    let isSelected: Bool
    @State private var wallpaper: NSImage?

    private var size: CGSize {
        let aspect = display.bounds.height > 0 ? display.bounds.width / display.bounds.height : 16.0 / 9
        let millimetres = CGDisplayScreenSize(display.displayID)
        let diagonal = hypot(millimetres.width, millimetres.height)
        // ponytail: 0.2 pt per mm puts a 27-inch 16:9 at about 120 pt wide, as System Settings draws it; a
        // laptop reads as at least 20 inch; no EDID size reads as 27 inch.
        let points = min(max(diagonal > 0 ? diagonal : 686, 500), 1300) * 0.2
        let height = points / (1 + aspect * aspect).squareRoot()
        return CGSize(width: height * aspect, height: height)
    }

    var body: some View {
        VStack(spacing: 6) {
            VStack(spacing: 0) {
                Group {
                    if let wallpaper {
                        Image(nsImage: wallpaper).resizable().scaledToFill()
                    } else {
                        Color(nsColor: .controlBackgroundColor)
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 2))
                .padding(display.isBuiltin ? 3 : 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(.black))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.gray.opacity(0.5), lineWidth: 1))
                if display.isBuiltin {
                    UnevenRoundedRectangle(bottomLeadingRadius: 3, bottomTrailingRadius: 3)
                        .fill(Color(white: 0.6))
                        .frame(width: size.width + 22, height: 4)
                }
            }
            Text(display.name)
                .font(.callout.weight(.semibold))
                .fixedSize()
        }
        // The selected display points at its settings with a notch below the row (row bottom padding is 16).
        .overlay(alignment: .bottom) {
            if isSelected {
                SelectionNotch().fill(Color(nsColor: .windowBackgroundColor))
                    .overlay(SelectionNotch().stroke(Color(nsColor: .separatorColor), lineWidth: 1))
                    .frame(width: 18, height: 9)
                    .offset(y: 16.5)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(display.name)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .task(id: display.displayID) { wallpaper = await DesktopWallpaper.image(for: display.displayID) }
    }
}

private struct SelectionNotch: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return path
    }
}

/// Displays the Displays tab lists (all but Crisp's virtual ones); also decides whether the tab shows.
@MainActor
func advancedSettingsDisplays(_ displays: [DisplayInfo]) -> [DisplayInfo] {
    displays.filter { !VirtualDisplayService.shared.isVirtualDisplay($0.displayID) }
}

/// The settings of one display, grouped by topic as System Settings > Displays groups
/// them. The card in the panel repeats the ones changed often; a row only in this window
/// sits in its topic's section like any other (Volume Control). Panel only: applying a
/// preset, the volume slider, and settings that belong with a panel control (Smooth
/// Scaling with the resolution slider, Image Adjustment).
private struct AdvancedDisplayPage: View {
    @ObservedObject var display: DisplayInfo
    @EnvironmentObject var displayManager: DisplayManager
    @StateObject private var modes: DisplayModeController
    @StateObject private var color: DisplayProfileController
    @StateObject private var rotation: RotationController
    @State private var profiles: [ICCProfile] = []
    @State private var profilePath: URL?
    @State private var errorText: String?
    @State private var busy = false
    /// Bumped on every display reconfiguration (an HDR flip fires one): macOS offers "Automatically adjust
    /// brightness" on an HDR external only while HDR is on.
    @State private var screenChanges = 0

    init(display: DisplayInfo, displayManager: DisplayManager) {
        self.display = display
        _modes = StateObject(wrappedValue: DisplayModeController(display: display, displayManager: displayManager))
        _color = StateObject(wrappedValue: DisplayProfileController(display: display))
        _rotation = StateObject(wrappedValue: RotationController(display: display, displayManager: displayManager))
    }

    var body: some View {
        Form {
            Section {
                resolutionPicker
                if let group = modes.currentGroup, group.hasMultipleRates {
                    Picker("Refresh Rate", selection: Binding(
                        get: { modes.currentMode?.id ?? 0 },
                        set: { id in if let mode = group.modes.first(where: { $0.id == id }) { modes.selectRefresh(mode) } }
                    )) {
                        ForEach(group.modes) { Text(verbatim: modes.refreshLabel($0)).tag($0.id) }
                    }
                }
                if rotation.isAvailable {
                    Picker("Rotation", selection: Binding(get: { rotation.current }, set: { rotation.select($0) })) {
                        ForEach(DisplayRotation.allCases) { Text(verbatim: $0.label).tag($0) }
                    }
                    .disabled(rotation.pending != nil)
                }
                NotchView(controller: modes, inForm: true)
                if let message = modes.errorMessage ?? rotation.errorMessage ?? errorText {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Color") {
                if !color.presetName.isEmpty {
                    Picker("Preset", selection: Binding(
                        get: { color.activePresetIndex ?? -1 },
                        set: { index in
                            if DisplayPresetService.shared.setActivePreset(index: index, for: display.displayID) {
                                color.reload()
                            }
                        }
                    )) {
                        ForEach(color.presets, id: \.index) { Text(verbatim: $0.name).tag($0.index) }
                    }
                } else {
                    Picker("Color Profile", selection: Binding(
                        get: { profilePath },
                        set: { path in
                            guard let profile = profiles.first(where: { $0.path == path }) else { return }
                            if ColorProfileService.shared.setProfile(profile, for: display.displayID) {
                                profilePath = path
                            } else {
                                showError(String(localized: "Failed to apply. Please try again."))
                            }
                        }
                    )) {
                        ForEach(profiles, id: \.path) { Text(verbatim: $0.name).tag(Optional($0.path)) }
                    }
                    .task { await loadProfiles() }
                }
                if !display.isBuiltin {
                    // Rebuilt on each display change: a refresh or HDR change gives another list (#384).
                    AdvancedColorModePicker(display: display)
                        .id(screenChanges)
                }
                HDRToggleView(display: display, inForm: true)
                DitheringToggle(display: display)
                    .id(screenChanges)
            }
            Section {
                // The panel's slider. An HStack, not LabeledContent (the form puts that label at the top of a
                // slider row); labelsHidden, or the empty label takes a column.
                HStack {
                    Text("Brightness")
                    Spacer()
                    BrightnessSliderView(display: display, compact: true, inForm: true)
                        .labelsHidden()
                        .padding(.horizontal, -12)  // the panel's row inset
                        .frame(width: 300)
                }
                if !display.isBuiltin {
                    BrightnessControlPicker(display: display)
                }
                ExtraBrightnessView(display: display, inForm: true)
                SystemAutoBrightnessView(display: display)
                    .id(screenChanges)
            }
            Section("Connection") {
                // Only where DDC can reach the display (a DisplayLink dock has none).
                if !display.isBuiltin,
                   display.ddcOff || BrightnessService.shared.brightnessControlRow(for: display).visible {
                    // swiftlint:disable:next line_length - localized literal, splitting would change its catalog key
                    CenteredToggle(title: "Hardware Control (DDC)", detail: Text("Brightness, volume and input over the cable. Turn off if this display blanks or drops out when Crisp starts, as it can behind some USB-C hubs."),
                                   isOn: Binding(
                        get: { !display.ddcOff },
                        set: { DDCService.shared.setOff(!$0, for: display) }
                    ))
                }
                AdvancedInputPicker(display: display)
                // A display stops being main only when another one becomes main.
                Toggle("Main Display", isOn: Binding(get: { display.isMain }, set: { if $0 { makeMain() } }))
                    .disabled(display.isMain)
                if !display.isBuiltin, !display.ddcOff {
                    // On: a monitor that never answers the 0x62 probe is write-only for volume (#57). Off:
                    // stop volume commands to a monitor whose DDC dies after repeated writes (#245). Shown
                    // whatever Show Volume Sliders says: the keys use DDC volume too.
                    CenteredToggle(title: "Volume Control", detail: Text(
                        // swiftlint:disable:next line_length - localized literal, splitting would change its catalog key
                        "Speaker volume over DDC, or HDMI-CEC for a TV. Turn it off if the display stops answering, or on if a monitor doesn't report volume."),
                                   isOn: Binding(
                        get: { display.volumeSupported },
                        set: { VolumeService.shared.setEnabled($0, for: display) }
                    ))
                }
                if PhysicalDisplayToggleService.shared.isSupported,
                   !PhysicalDisplayToggleService.shared.wouldLeaveNoActiveDisplay(display.displayID) {
                    CenteredRow(title: "Disconnect Display",
                                detail: Text("Stays disconnected until you reconnect it from the menu bar.")) {
                        Button("Disconnect") { disconnect() }.disabled(busy)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)  // the window's scroll view scrolls; this one took the wheel
        .onAppear {
            color.reload()
            rotation.reload()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
                .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
        ) { _ in
            screenChanges += 1
        }
    }

    private var resolutionPicker: some View {
        let groups = modes.resolutionGroups
        return Picker("Resolution", selection: Binding(
            get: { modes.currentGroup?.id ?? "" },
            set: { id in if let group = groups.first(where: { $0.id == id }) { modes.selectResolution(group) } }
        )) {
            ForEach(groups.filter(\.isDefault)) { Text(verbatim: $0.menuLabel).tag($0.id) }
            Section("HiDPI") {
                ForEach(groups.filter { $0.isHiDPI && !$0.isDefault }) { Text(verbatim: $0.resolutionString).tag($0.id) }
            }
            Section("Non-HiDPI") {
                ForEach(groups.filter { !$0.isHiDPI && !$0.isDefault }) { Text(verbatim: $0.menuLabel).tag($0.id) }
            }
        }
    }

    private func loadProfiles() async {
        let loaded = await ColorProfileService.shared.enumerateProfiles(for: display.displayUUID)
        let current = ColorProfileService.shared.currentProfileURL(for: display.displayID)
        profiles = loaded
        // Match by path: the registry URL and FileManager's can differ in percent-encoding.
        profilePath = loaded.first(where: { $0.path.path == current?.path })?.path ?? current
    }

    private func makeMain() {
        Task { @MainActor in
            if !(await ArrangementService.shared.setAsMainDisplay(display.displayID, among: displayManager.displays)) {
                showError(String(localized: "Failed to set main display"))
            }
        }
    }

    private func disconnect() {
        busy = true
        Task { @MainActor in
            let result = await PhysicalDisplayToggleService.shared.disconnect(display)
            displayManager.refreshDisplays()
            if case .failure(let err) = result { showError(err.description) }
            busy = false
        }
    }

    private func showError(_ text: String) {
        errorText = text
        clearErrorLater { [shown = errorText] in if errorText == shown { errorText = nil } }
    }
}

/// The card's Input row as a menu (#196). Choosing another input switches the monitor
/// and disconnects it, so the display leaves this tab; the way back is the Reconnect
/// row in the panel. Until Crisp knows this Mac's input, a choice only marks it.
private struct AdvancedInputPicker: View {
    @ObservedObject var display: DisplayInfo
    @EnvironmentObject var displayManager: DisplayManager
    @ObservedObject private var service = InputSwitchService.shared
    @State private var pending = false
    @State private var message: String?

    private var uuid: String { display.displayUUID }

    var body: some View {
        if service.isAvailable(for: display) {
            CenteredRow(title: "Input", detail: detail) {
                Picker("Input", selection: Binding(get: { service.selected(uuid) }, set: { if let value = $0 { pick(value) } })) {
                    if service.macInput[uuid] == nil { Text("").tag(UInt16?.none) }
                    ForEach(service.options(for: display), id: \.self) { Text(verbatim: inputLabel($0)).tag(Optional($0)) }
                    if service.offersChoosingAgain(for: display) {
                        Divider()
                        Text("Choose Again…").tag(Optional(Self.chooseAgainTag))
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(pending || service.reading.contains(uuid))
            }
            .task {
                await service.refreshInput(display)
                await service.readListIfNeeded(display)
            }
            KeepConnectedRow(uuid: uuid)
        }
    }

    /// Menu tag for Choose Again; no input uses 0xFFFF (DDC codes are below 0x20).
    private static let chooseAgainTag: UInt16 = .max

    private func pick(_ value: UInt16) {
        if value == Self.chooseAgainTag {
            service.forgetMark(for: display)
            message = nil
        } else {
            choose(value)
        }
    }

    private var detail: Text {
        if let message { return Text(message).foregroundColor(.red) }
        if service.macInput[uuid] == nil {
            return service.markedByUser.contains(uuid)
                ? Text("Choose which input this Mac is on.")
                : Text("Crisp could not read which input this Mac is on. Choose it once.")
        }
        if service.keepsConnected(uuid) {
            return Text("This display stays connected when you switch inputs.")
        }
        if PhysicalDisplayToggleService.shared.wouldLeaveNoActiveDisplay(display.displayID) {
            return Text("This is the only display, so it stays connected while it shows the other input.")
        }
        return Text("Another input disconnects this display. Reconnect it from the menu bar to switch back.")
    }

    private func choose(_ value: UInt16) {
        guard !pending, value != service.selected(uuid) else { return }
        guard service.macInput[uuid] != nil else {
            service.mark(value, for: display)
            message = nil
            return
        }
        pending = true
        Task { @MainActor in
            let result = await service.switchInput(display, to: value)
            pending = false
            displayManager.refreshDisplays()
            if case .failure(let error) = result {
                message = error.description
                clearErrorLater { [shown = message] in if message == shown { message = nil } }
            }
        }
    }
}

/// A form row with its control centred on the title and description, used for every row with a description
/// (Didrik, 2026-11-19; a stock row puts the control level with the title).
struct CenteredRow<Control: View>: View {
    let title: LocalizedStringKey
    let detail: Text
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                detail.font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            control
        }
    }
}

/// GPU dithering for this display (#381). Hidden where the display has no dithering entry.
private struct DitheringToggle: View {
    let display: DisplayInfo
    // Read at creation: an empty row never appears, so onAppear would never run.
    @State private var isOn: Bool?

    init(display: DisplayInfo) {
        self.display = display
        _isOn = State(initialValue: DitherService.shared.isOn(for: display))
    }

    var body: some View {
        if let isOn {
            // swiftlint:disable:next line_length - localized literal, splitting would change its catalog key
            CenteredToggle(title: "GPU Dithering", detail: Text("The Mac blends nearby colors to hide steps in gradients. Some people see it as a faint shimmer and turn it off. Whether it changes the picture depends on the display."),
                           isOn: Binding(get: { isOn }, set: {
                DitherService.shared.set($0, for: display)
                self.isOn = DitherService.shared.isOn(for: display)
            }))
        }
    }
}

private struct CenteredToggle: View {
    let title: LocalizedStringKey
    let detail: Text
    @Binding var isOn: Bool

    var body: some View {
        CenteredRow(title: title, detail: detail) {
            // In this row the switch has its name but no press action for VoiceOver (a press reported
            // success and did nothing, measured 2026-12-21), so it gets one.
            Toggle(title, isOn: $isOn).labelsHidden().accessibilityAction { isOn.toggle() }
        }
    }
}

/// Menu bar icon on or off. AppKit keeps the state and macOS's Menu Bar hide sets the same flag (measured on
/// 27.3), so Crisp keeps no setting. With the icon hidden, opening Crisp again shows Advanced Settings
/// (#345).
@MainActor final class MenuBarIconVisibility: ObservableObject {
    static let shared = MenuBarIconVisibility()
    weak var item: NSStatusItem?

    var isVisible: Bool {
        get { item?.isVisible ?? true }
        set {
            objectWillChange.send()
            item?.isVisible = newValue
        }
    }
}
