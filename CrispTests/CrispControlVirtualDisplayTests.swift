import XCTest

/// The crispctl virtual commands: the menu's list and its Activate/Deactivate switch.
final class CrispControlVirtualDisplayTests: XCTestCase {
    private func virtual(_ id: String, _ name: String, active: Bool) -> CrispControlVirtualDisplay {
        CrispControlVirtualDisplay(id: id, name: name, width: 1920, height: 1080, hiDPI: false, active: active)
    }

    private func set(_ selector: String, _ enabled: Bool, in virtuals: [CrispControlVirtualDisplay]) -> CrispControlResult {
        CrispControlModel.handle(
            Data(#"{"command":"setVirtualDisplay","selector":"\#(selector)","enabled":\#(enabled)}"#.utf8),
            displays: [], virtualDisplays: virtuals
        )
    }

    /// Scripts parse this reply, so its field names are the contract.
    func testListRepliesWithEveryVirtualDisplayUnderStableKeys() throws {
        let list = CrispControlModel.handle(
            Data(#"{"command":"listVirtualDisplays"}"#.utf8), displays: [], virtualDisplays: [virtual("V1", "Headless", active: true)]
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: CrispControlModel.encode(list.response)) as? [String: Any])
        let listed = try XCTUnwrap((json["virtualDisplays"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(listed.keys), ["id", "name", "width", "height", "hiDPI", "active", "refreshRate"])
    }

    func testOnAndOffChangeOnlyADisplayInTheOtherState() {
        let virtuals = [virtual("V1", "Headless", active: false), virtual("V2", "Desk", active: true)]
        XCTAssertEqual(set("headless", true, in: virtuals).virtualDisplayChange, .init(id: "V1", enabled: true))
        XCTAssertEqual(set("V2", false, in: virtuals).virtualDisplayChange, .init(id: "V2", enabled: false))
        // Already in the asked state: succeeds with the display and changes nothing.
        let already = set("Desk", true, in: virtuals)
        XCTAssertNil(already.virtualDisplayChange)
        XCTAssertEqual(already.response, .success(virtualDisplay: virtuals[1]))
        XCTAssertNil(set("V1", false, in: virtuals).virtualDisplayChange)
    }

    func testSelectorsResolveLikePresets() {
        let shared = [virtual("V1", "TV", active: false), virtual("V2", "tv", active: false)]
        XCTAssertEqual(set("TV", true, in: shared).response, .failure("2 virtual displays are named 'TV'; use an id: V1, V2"))
        XCTAssertEqual(set("Nope", true, in: shared).response, .failure("no virtual display named 'Nope'; virtual displays: TV, tv"))
        XCTAssertEqual(set("Nope", true, in: []).response, .failure("no virtual display named 'Nope'; virtual displays: none saved"))
        let missing = CrispControlModel.handle(Data(#"{"command":"setVirtualDisplay","selector":"V1"}"#.utf8), displays: [])
        XCTAssertEqual(missing.response, .failure("virtual display and on|off are required"))
    }

    // MARK: create, reconfigure, remove (#297)

    private func edit(_ arguments: [String], in virtuals: [CrispControlVirtualDisplay] = []) -> CrispControlResult {
        guard case .request(let request) = CrispControlCLIModel.parse(arguments: arguments) else {
            XCTFail("\(arguments) did not parse"); return .init(.failure("parse"), nil, nil, nil)
        }
        return CrispControlModel.handle((try? CrispControlModel.encode(request)) ?? Data(), displays: [], virtualDisplays: virtuals)
    }

    func testCreateFillsTheEditorDefaults() {
        XCTAssertEqual(edit(["virtual", "create", "--width", "1920", "--height", "1200"]).virtualDisplayEdit,
                       .init(action: .create, width: 1920, height: 1200, refreshRate: 60, hiDPI: false))
        XCTAssertEqual(edit(["virtual", "create", "--hidpi", "--width", "2732", "--height", "2048",
                             "--refresh", "120", "--name", "iPad"]).virtualDisplayEdit,
                       .init(action: .create, name: "iPad", width: 2732, height: 2048, refreshRate: 120, hiDPI: true))
    }

    func testCreateRefusesWhatTheEditorDoesNotOffer() {
        XCTAssertEqual(edit(["virtual", "create", "--width", "1920"]).response, .failure("width and height are required"))
        XCTAssertEqual(edit(["virtual", "create", "--width", "320", "--height", "200"]).response,
                       .failure("size must be 640 to 8192 by 480 to 8192"))
        XCTAssertEqual(edit(["virtual", "create", "--width", "1920", "--height", "1080", "--refresh", "90"]).response,
                       .failure("refresh rate must be 50, 60, 75, 120 or 144"))
        XCTAssertEqual(edit(["virtual", "create", "--width", "1921", "--height", "1080", "--hidpi"]).response,
                       .failure("HiDPI needs an even width and height"))
        XCTAssertNil(edit(["virtual", "create", "--width", "1921", "--height", "1080", "--hidpi"]).virtualDisplayEdit)
    }

    func testUnknownOrIncompleteOptionsDoNotParse() {
        for arguments in [["virtual", "create", "--width"], ["virtual", "create", "--depth", "8"],
                          ["virtual", "create", "--width", "wide", "--height", "1080"], ["virtual", "remove"]] {
            guard case .failure = CrispControlCLIModel.parse(arguments: arguments) else { return XCTFail("\(arguments)") }
        }
    }

    func testReconfigureKeepsWhatItLeavesOut() {
        var saved = virtual("V1", "Headless", active: true)
        saved.refreshRate = 75
        let wider = edit(["virtual", "reconfigure", "headless", "--width", "2560", "--height", "1440"], in: [saved])
        XCTAssertEqual(wider.virtualDisplayEdit,
                       .init(action: .reconfigure(id: "V1"), name: "Headless", width: 2560, height: 1440, refreshRate: 75, hiDPI: false))
        XCTAssertEqual(edit(["virtual", "reconfigure", "V1"], in: [saved]).response,
                       .failure("nothing to change; give --width, --height, --refresh, --hidpi, --no-hidpi or --name"))
        // The check runs on the merged values: 1080 is even, but HiDPI is refused on an odd saved width.
        let odd = CrispControlVirtualDisplay(id: "V2", name: "Odd", width: 1921, height: 1080, hiDPI: false, active: false)
        XCTAssertEqual(edit(["virtual", "reconfigure", "Odd", "--hidpi"], in: [odd]).response,
                       .failure("HiDPI needs an even width and height"))
    }

    func testRemoveResolvesLikeOnAndOff() {
        let virtuals = [virtual("V1", "Headless", active: true)]
        XCTAssertEqual(edit(["virtual", "remove", "Headless"], in: virtuals).virtualDisplayEdit, .init(action: .remove(id: "V1")))
        XCTAssertEqual(edit(["virtual", "remove", "Nope"], in: virtuals).response,
                       .failure("no virtual display named 'Nope'; virtual displays: Headless"))
    }
}
