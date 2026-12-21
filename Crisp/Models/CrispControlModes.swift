import Foundation

// crispctl's volume and display mode commands. A file of its own: CrispControlModel.swift is at the lint length limit.

/// `index` is the mode's place in the list the server gave the model, the one `display mode list` prints.
struct CrispControlModeChange: Equatable {
    let displayID: UInt32
    let index: Int
}
/// `percent` nil flips mute: Crisp's mute is volume 0 with the level before it remembered.
struct CrispControlVolumeChange: Equatable {
    let displayID: UInt32
    let percent: Double?
}
extension CrispControlResolution {
    /// The current mode can report 59.94 Hz where the list has 60.
    func isSameMode(as other: CrispControlResolution) -> Bool {
        logicalWidth == other.logicalWidth && logicalHeight == other.logicalHeight && isHiDPI == other.isHiDPI
            && (isVariableRefresh ?? false) == (other.isVariableRefresh ?? false)
            && abs(refreshRate - other.refreshRate) < 1
    }
}
extension CrispControlModel {
    private static func refused(_ error: String) -> CrispControlResult { .init(.failure(error), nil, nil, nil) }

    private static func connectedTarget(
        of request: CrispControlRequest, in displays: [CrispControlDisplay]
    ) -> (display: CrispControlDisplay?, refusal: CrispControlResult?) {
        guard hasDisplaySelector(request) else { return (nil, refused("display is required")) }
        guard let display = target(of: request, in: displays) else { return (nil, refused("display not found")) }
        guard display.connected ?? true else { return (nil, refused("display is not connected")) }
        return (display, nil)
    }

    /// One case in `handle`, which is at the lint complexity limit.
    static func handleDisplaySetting(
        _ request: CrispControlRequest, displays: [CrispControlDisplay],
        rotation: (UInt32) -> Int?, modes: (UInt32) -> [CrispControlResolution]?
    ) -> CrispControlResult {
        switch request.command {
        case .getRotation, .setRotation: return handleRotation(request, displays: displays, rotation: rotation)
        case .getVolume, .setVolume, .setMute: return handleVolume(request, displays: displays)
        default: return handleMode(request, displays: displays, modes: modes)
        }
    }

    private static func handleVolume(_ request: CrispControlRequest, displays: [CrispControlDisplay]) -> CrispControlResult {
        let (found, refusal) = connectedTarget(of: request, in: displays)
        guard let display = found else { return refusal ?? refused("display not found") }
        guard let volume = display.volume else { return refused("volume control is not available for this display") }
        switch request.command {
        case .setVolume:
            guard let percent = request.value, (0...100).contains(percent) else {
                return refused("volume must be between 0 and 100")
            }
            return .init(.success(), nil, nil, nil, volumeChange: .init(displayID: display.id, percent: percent))
        case .setMute:
            guard let mute = request.enabled else { return refused("mute must be on or off") }
            let change = mute == (volume <= 0) ? nil : CrispControlVolumeChange(displayID: display.id, percent: nil)
            return .init(.success(), nil, nil, nil, volumeChange: change)
        default:
            return .init(.success(display: display), nil, nil, nil)
        }
    }

    private static func handleMode(
        _ request: CrispControlRequest, displays: [CrispControlDisplay], modes: (UInt32) -> [CrispControlResolution]?
    ) -> CrispControlResult {
        let (found, refusal) = connectedTarget(of: request, in: displays)
        guard let display = found else { return refusal ?? refused("display not found") }
        guard let list = modes(display.id), !list.isEmpty else { return refused("this display lists no modes") }
        switch request.command {
        case .listModes: return .init(.success(modes: list, of: display), nil, nil, nil)
        case .getMode: return .init(.success(display: display), nil, nil, nil)
        default:
            guard let width = request.width, let height = request.height else {
                return refused("a size such as 1920x1080 is required")
            }
            let picked = modeIndex(
                width: width, height: height, refreshRate: request.refreshRate, hiDPI: request.hiDPI,
                variable: request.variableRefresh == true, current: display.resolution, in: list)
            guard let index = picked else {
                return refused("the display has no such mode; 'crispctl display mode list \(display.id)' lists them")
            }
            let same = display.resolution.map(list[index].isSameMode) == true
            return .init(
                .success(display: display), nil, nil, nil,
                modeChange: same ? nil : .init(displayID: display.id, index: index))
        }
    }

    /// Unless `hiDPI` says which: the default mode at the display's own size, else HiDPI when the size has it,
    /// so never a row the Resolution list calls low resolution. With no rate given: the current rate when the
    /// size has it, else the highest. A rate means the fixed mode, not its Variable twin; `variable` asks
    /// for the Variable row, and a display that is on a Variable mode stays on one.
    static func modeIndex(
        width: Int, height: Int, refreshRate: Double?, hiDPI: Bool?, variable: Bool = false,
        current: CrispControlResolution?, in list: [CrispControlResolution]
    ) -> Int? {
        let sized = list.indices.filter { list[$0].logicalWidth == width && list[$0].logicalHeight == height }
        let wantsHiDPI = hiDPI ?? (!sized.contains { list[$0].isDefault == true } && sized.contains { list[$0].isHiDPI })
        let scaled = sized.filter { list[$0].isHiDPI == wantsHiDPI }
        let fixed = scaled.filter { list[$0].isVariableRefresh != true }
        if variable {
            return scaled.filter { list[$0].isVariableRefresh == true }.max { list[$0].refreshRate < list[$1].refreshRate }
        }
        if let refreshRate { return fixed.first { abs(list[$0].refreshRate - refreshRate) < 1 } }
        let candidates = current?.isVariableRefresh == true ? scaled : fixed
        let kept = current.flatMap { now in candidates.first { abs(list[$0].refreshRate - now.refreshRate) < 1 } }
        return kept ?? fixed.max { list[$0].refreshRate < list[$1].refreshRate }
    }
}
extension CrispControlCLIModel {
    private static let onOff = ["on": true, "off": false]

    static func volumeOrModeRequest(_ arguments: [String]) -> CrispControlRequest? {
        guard arguments.count >= 3, arguments[0] == "volume", !arguments[2].isEmpty else { return modeRequest(arguments) }
        switch (arguments[1], arguments.count) {
        case ("get", 3): return .init(command: .getVolume, selector: arguments[2])
        case ("set", 4):
            guard let percent = Double(arguments[3]), (0...100).contains(percent) else { return nil }
            return .init(command: .setVolume, selector: arguments[2], value: percent)
        case ("mute", 4):
            return onOff[arguments[3]].map { .init(command: .setMute, selector: arguments[2], enabled: $0) }
        default: return nil
        }
    }

    private static func modeRequest(_ arguments: [String]) -> CrispControlRequest? {
        guard arguments.count >= 4, arguments[0...1] == ["display", "mode"], !arguments[3].isEmpty else { return nil }
        switch (arguments[2], arguments.count) {
        case ("list", 4): return .init(command: .listModes, selector: arguments[3])
        case ("get", 4): return .init(command: .getMode, selector: arguments[3])
        case ("set", 5), ("set", 7), ("set", 9):
            let size = arguments[4].lowercased().split(separator: "x", omittingEmptySubsequences: false).map { Int($0) }
            guard size.count == 2, let width = size[0], let height = size[1], width > 0, height > 0 else { return nil }
            var refreshRate: Double?
            var hiDPI: Bool?
            var variable: Bool?
            for option in stride(from: 5, to: arguments.count, by: 2) {
                switch arguments[option] {
                case "--refresh" where refreshRate == nil && variable == nil:
                    if arguments[option + 1] == "variable" { variable = true; continue }
                    guard let rate = Double(arguments[option + 1]), rate > 0 else { return nil }
                    refreshRate = rate
                case "--hidpi" where hiDPI == nil:
                    guard let on = onOff[arguments[option + 1]] else { return nil }
                    hiDPI = on
                default: return nil
                }
            }
            return .init(
                command: .setMode, selector: arguments[3], width: width, height: height,
                refreshRate: refreshRate, hiDPI: hiDPI, variableRefresh: variable)
        default: return nil
        }
    }

    static let volumeAndModeEntries: [Entry] = [
        Entry(group: .display, usage: "display mode list <display>", summary: "List a display's modes", detail: """
            The sizes and refresh rates of the Resolution list in the menu, one per line,
            with * at the current one. The sizes of the Smooth Scaling slider that need
            a mirror are not in the list.
            """),
        Entry(group: .display, usage: "display mode get <display>", summary: "Read a display's mode",
              detail: "The current size, refresh rate and whether it is HiDPI."),
        Entry(group: .display, usage: "display mode set <display> <width>x<height> [--refresh <hz>|variable] [--hidpi on|off]",
              summary: "Set a display's resolution and refresh rate", detail: """
            The same as choosing a row in the Resolution list. Without --hidpi the
            display's default mode is used at its own size, and at another size the
            HiDPI mode when there is one. Without --refresh the current rate stays when
            the size has it, else the highest. --refresh with a rate picks the fixed
            mode; '--refresh variable' picks the row the list marks variable. A mode
            that is not in 'display mode list' is refused. Asking for the mode it is already in succeeds and changes nothing.
            The reply comes after the display has changed.
            """),
        Entry(group: .volume, usage: "volume get <display>", summary: "Read a monitor's volume",
              detail: "The volume in percent, for a monitor that shows the Volume slider in the menu."),
        Entry(group: .volume, usage: "volume set <display> <percent>", summary: "Set a monitor's volume",
              detail: "0 to 100, the same as the Volume slider in the menu. It goes to the monitor's own speakers over DDC."),
        Entry(group: .volume, usage: "volume mute <display> on|off", summary: "Mute or unmute a monitor", detail: """
            Mute sets the volume to 0 and remembers the level; off puts that level back.
            Asking for the state it is already in succeeds and changes nothing.
            """)
    ]
}
