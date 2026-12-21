import XCTest

/// crispctl's display mode and volume commands: which mode a size picks, and what counts as a change.
final class CrispControlModeTests: XCTestCase {
    private static func mode(
        _ width: Int, _ height: Int, _ rate: Double, hiDPI: Bool = false, isDefault: Bool? = nil
    ) -> CrispControlResolution {
        .init(logicalWidth: width, logicalHeight: height, pixelWidth: hiDPI ? width * 2 : width,
              pixelHeight: hiDPI ? height * 2 : height, refreshRate: rate, isHiDPI: hiDPI, isDefault: isDefault)
    }
    /// Index: 0 and 1 the default (native 1x) mode, 2 and 3 the HiDPI 1920x1080, 4 its 1x twin, 5 a 1x-only
    /// size, 6 the HiDPI twin of the default that Smooth Scaling adds, 7 and 8 a Variable row and its fixed twin.
    private let modes = [
        mode(2560, 1440, 170, isDefault: true), mode(2560, 1440, 60, isDefault: true),
        mode(1920, 1080, 170, hiDPI: true), mode(1920, 1080, 60, hiDPI: true), mode(1920, 1080, 60),
        mode(1600, 900, 120),
        mode(2560, 1440, 60, hiDPI: true),
        variable(mode(1280, 720, 170)), mode(1280, 720, 170)
    ]
    private static func variable(_ mode: CrispControlResolution) -> CrispControlResolution {
        var mode = mode
        mode.isVariableRefresh = true
        return mode
    }
    private var display: CrispControlDisplay {
        .init(id: 7, name: "Q27G3XMN", brightness: 56, isBuiltin: false, uuid: "A", resolution: modes[1], volume: 40)
    }

    private func handle(_ request: String, displays: [CrispControlDisplay]? = nil) -> CrispControlResult {
        CrispControlModel.handle(Data(request.utf8), displays: displays ?? [display], modes: { $0 == 7 ? self.modes : nil })
    }

    func testASizePicksHiDPIAndKeepsTheRefreshRateUnlessTold() {
        func pick(_ width: Int, _ height: Int, rate: Double? = nil, hiDPI: Bool? = nil) -> Int? {
            CrispControlModel.modeIndex(
                width: width, height: height, refreshRate: rate, hiDPI: hiDPI, current: modes[1], in: modes)
        }
        XCTAssertEqual(pick(1920, 1080), 3, "HiDPI when the size has it; the current 60 Hz stays")
        XCTAssertEqual(pick(1920, 1080, hiDPI: false), 4)
        XCTAssertEqual(pick(1920, 1080, rate: 170), 2)
        XCTAssertNil(pick(1920, 1080, rate: 170, hiDPI: false), "the 1x twin has no 170 Hz")
        XCTAssertEqual(pick(1600, 900), 5, "no 60 Hz at this size: the highest")
        XCTAssertNil(pick(1600, 900, hiDPI: true))
        XCTAssertNil(pick(1024, 768))
        XCTAssertEqual(pick(1280, 720, rate: 170), 8, "a rate is the fixed mode, not the Variable row above it")
        XCTAssertEqual(pick(1280, 720), 8)
        func variable(_ width: Int, _ height: Int) -> Int? {
            CrispControlModel.modeIndex(
                width: width, height: height, refreshRate: nil, hiDPI: nil, variable: true, current: modes[1], in: modes)
        }
        XCTAssertEqual(variable(1280, 720), 7)
        XCTAssertNil(variable(1920, 1080), "no Variable row at this size")
        XCTAssertEqual(pick(2560, 1440), 1, "the default mode at the display's own size, not its HiDPI twin")
        XCTAssertEqual(pick(2560, 1440, hiDPI: true), 6)
    }

    func testOnlyAnotherModeIsAChange() {
        XCTAssertEqual(handle(#"{"command":"setMode","selector":"7","width":1920,"height":1080}"#).modeChange,
                       .init(displayID: 7, index: 3))
        let same = handle(#"{"command":"setMode","selector":"7","width":2560,"height":1440}"#)
        XCTAssertTrue(same.response.ok)
        XCTAssertNil(same.modeChange)
        XCTAssertEqual(handle(#"{"command":"listModes","selector":"7"}"#).response.modes, modes)
    }

    func testModeAndVolumeRefusals() {
        let held = CrispControlDisplay(id: 9, name: "M32UC", brightness: 0, isBuiltin: false, uuid: "H", connected: false)
        let silent = CrispControlDisplay(id: 8, name: "U2412M", brightness: 50, isBuiltin: false, uuid: "S")
        let cases: [(String, String)] = [
            (#"{"command":"setMode","selector":"7","width":1024,"height":768}"#,
             "the display has no such mode; 'crispctl display mode list 7' lists them"),
            (#"{"command":"listModes","selector":"8"}"#, "this display lists no modes"),
            (#"{"command":"getMode","selector":"9"}"#, "display is not connected"),
            (#"{"command":"getVolume","selector":"8"}"#, "volume control is not available for this display"),
            (#"{"command":"setVolume","selector":"7","value":140}"#, "volume must be between 0 and 100"),
            (#"{"command":"getVolume"}"#, "display is required")
        ]
        for (request, error) in cases {
            let result = handle(request, displays: [display, silent, held])
            XCTAssertEqual(result.response.error, error, request)
            XCTAssertNil(result.modeChange, request)
            XCTAssertNil(result.volumeChange, request)
        }
    }

    func testMuteChangesOnlyWhenTheStateDiffers() {
        XCTAssertEqual(handle(#"{"command":"setVolume","selector":"7","value":30}"#).volumeChange, .init(displayID: 7, percent: 30))
        XCTAssertEqual(handle(#"{"command":"setMute","selector":"7","enabled":true}"#).volumeChange, .init(displayID: 7, percent: nil))
        let unmute = handle(#"{"command":"setMute","selector":"7","enabled":false}"#)
        XCTAssertTrue(unmute.response.ok)
        XCTAssertNil(unmute.volumeChange)
        XCTAssertEqual(handle(#"{"command":"getVolume","selector":"7"}"#).response.display?.volume, 40)
    }

    func testParserTakesTheModeOptionsInAnyOrder() {
        XCTAssertEqual(
            CrispControlCLIModel.parse(arguments: ["display", "mode", "set", "7", "1920x1080", "--hidpi", "off", "--refresh", "60"]),
            .request(.init(command: .setMode, selector: "7", width: 1920, height: 1080, refreshRate: 60, hiDPI: false)))
        XCTAssertEqual(CrispControlCLIModel.parse(arguments: ["display", "mode", "set", "7", "1920"]),
                       .failure("usage: crispctl display mode set <display> <width>x<height> [--refresh <hz>|variable] [--hidpi on|off]"))
        XCTAssertEqual(
            CrispControlCLIModel.parse(arguments: ["display", "mode", "set", "7", "1280x720", "--refresh", "variable"]),
            .request(.init(command: .setMode, selector: "7", width: 1280, height: 720, variableRefresh: true)))
        XCTAssertEqual(CrispControlCLIModel.parse(arguments: ["volume", "mute", "7", "on"]),
                       .request(.init(command: .setMute, selector: "7", enabled: true)))
        XCTAssertEqual(CrispControlCLIModel.parse(arguments: ["volume", "set", "7", "140"]),
                       .failure("usage: crispctl volume set <display> <percent>"))
    }
}
