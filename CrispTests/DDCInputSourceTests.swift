import XCTest

/// Headless tests for input select (#196): the capabilities parser, the text a person
/// types for an input, and the capabilities chunk framing.
final class DDCInputSourceTests: XCTestCase {

    /// The full string an AOC Q27G3XMN sent over DisplayPort (2026-10-05). Its ports
    /// are HDMI 1, HDMI 2 and DisplayPort 1, in that order, after a space inside `60(`.
    private let aocCapabilities = "(prot(monitor)type(lcd)model(Q27G3XMN)cmds(01 02 03 07 0C E3 F3)"
        + "vcp(02 04 05 08 10 12 14(01 05 06 08 0B) 16 18 1A 52 60( 11 12 0F) 62 8D(01 02) AC AE B6 C0 "
        + "C6 C8 C9 CA(01 02) CC(02 03 04 05 07 08 09 0A 0D 01 06 0B 12 14 16 1E) "
        + "86(01 02 05 0B 0C 0F 10 11) D6(01 05) DC(00 0B 0C 0D 0E 0F 10) DF E2A020(000204)"
        + "E2A018(0001020304)FF)mswhql(1)asset_eep(40)mccs_ver(2.2))"

    func testRealMonitorStringListsItsPorts() {
        XCTAssertEqual(DDCInputSource.values(inCapabilities: aocCapabilities), [0x11, 0x12, 0x0F])
    }

    /// Strings in the field run codes together, use lower case, and nest other lists
    /// before the input entry.
    func testRunTogetherAndLowerCaseEntries() {
        let caps = "(vcp(02 04 14(05 08 0b) 1a5260(0f1011 1b) aa(01 02)))"
        XCTAssertEqual(DDCInputSource.values(inCapabilities: caps), [0x0F, 0x10, 0x11, 0x1B])
    }

    /// No input entry means the standard list applies, and a `vcpname(...)` list that
    /// names code 60 is not the vcp list.
    func testMissingEntryIsNil() {
        XCTAssertNil(DDCInputSource.values(inCapabilities: "(vcp(02 10 12 62)vcpname(60(Input)))"))
        XCTAssertNil(DDCInputSource.values(inCapabilities: "(prot(monitor)type(lcd))"))
        XCTAssertNil(DDCInputSource.values(inCapabilities: ""))
    }

    func testTypedInputs() {
        let cases: [(String, UInt16?)] = [
            ("HDMI 1", 0x11), ("hdmi2", 0x12), ("DisplayPort 1", 0x0F), ("dp2", 0x10),
            ("usb-c", 0x1B), ("USBC", 0x1B), ("17", 17), ("0x11", 0x11), ("0XD0", 0xD0),
            ("0", nil), ("0x", nil), ("hdmi 9", nil), ("70000", nil), ("", nil)
        ]
        for (text, expected) in cases {
            XCTAssertEqual(DDCInputSource.value(from: text), expected, text)
        }
    }

    /// The input is in the low byte; a monitor that sets the high byte still matches.
    func testCurrentInputIgnoresHighByte() {
        XCTAssertEqual(DDCInputSource.current(fromReply: 0x010F), 0x0F)
    }

    func testCapabilitiesRequestBytes() {
        XCTAssertEqual(DDCCapabilities.request(offset: 0x20), [0x83, 0xF3, 0x00, 0x20, 0x6F])
    }

    func testCapabilitiesReplyFraming() {
        let reply: [UInt8] = [0x6E, 0x85, 0xE3, 0x00, 0x00, 0x61, 0x62, 0x5B]
        XCTAssertEqual(DDCCapabilities.data(fromReply: reply, offset: 0), [0x61, 0x62])
        // A reply for another offset, or with a wrong checksum, is a bad read to retry.
        XCTAssertNil(DDCCapabilities.data(fromReply: reply, offset: 2))
        XCTAssertNil(DDCCapabilities.data(fromReply: [0x6E, 0x85, 0xE3, 0x00, 0x00, 0x61, 0x62, 0x5C], offset: 0))
        // An empty reply is the end of the string.
        XCTAssertEqual(DDCCapabilities.data(fromReply: [0x6E, 0x83, 0xE3, 0x00, 0x02, 0x5C], offset: 2), [])
    }
}

/// Tests for `MacInputStore`: user marks must win over DDC reads, and Choose Again
/// must stay available while blocking bogus reads until the user picks again.
final class MacInputStoreTests: XCTestCase {
    private let displayA = "10B8B0D9-6853-4FCD-BB6F-E7C407C5E22F"
    private let displayB = "37D8832A-2D66-02CA-B9F7-8F30A301B230"

    func testReadsUpdateUnmarkedDisplayAndOfferChooseAgain() {
        var store = MacInputStore()
        XCTAssertTrue(store.shouldRead(displayA))
        XCTAssertFalse(store.canChooseAgain(displayA))
        XCTAssertFalse(store.hasState(displayA))

        XCTAssertTrue(store.recordRead(0x0F, for: displayA))
        XCTAssertEqual(store.inputs[displayA], 0x0F)
        XCTAssertTrue(store.shouldRead(displayA))
        XCTAssertTrue(store.canChooseAgain(displayA))
        XCTAssertTrue(store.hasState(displayA))

        // Identical read is a no-op; a changed read updates the unmarked display.
        XCTAssertFalse(store.recordRead(0x0F, for: displayA))
        XCTAssertTrue(store.recordRead(0x11, for: displayA))
        XCTAssertEqual(store.inputs[displayA], 0x11)
    }

    func testUserMarkWinsOverSubsequentReads() {
        var store = MacInputStore()
        XCTAssertTrue(store.recordRead(0x0F, for: displayA))
        XCTAssertTrue(store.mark(0x11, for: displayA))
        XCTAssertFalse(store.mark(0x11, for: displayA))
        XCTAssertEqual(store.inputs[displayA], 0x11)
        XCTAssertTrue(store.marked.contains(displayA))
        XCTAssertFalse(store.shouldRead(displayA))

        // A subsequent or in-flight DDC read must not overwrite the user's mark.
        XCTAssertFalse(store.recordRead(0x0F, for: displayA))
        XCTAssertEqual(store.inputs[displayA], 0x11)
        XCTAssertTrue(store.marked.contains(displayA))
    }

    func testForgetBlocksBogusReadsUntilUserPicksAgain() {
        var store = MacInputStore()
        store.recordRead(0x0F, for: displayA)
        XCTAssertTrue(store.canChooseAgain(displayA))

        XCTAssertTrue(store.forget(displayA))
        XCTAssertFalse(store.forget(displayA))
        XCTAssertNil(store.inputs[displayA])
        XCTAssertFalse(store.canChooseAgain(displayA))
        XCTAssertTrue(store.hasState(displayA))
        XCTAssertFalse(store.shouldRead(displayA))

        // A monitor that misreports VCP 0x60 cannot re-populate while awaiting a pick.
        XCTAssertFalse(store.recordRead(0x0F, for: displayA))
        XCTAssertNil(store.inputs[displayA])

        // Picking a new input stores it, keeps reads locked out, and restores Choose Again.
        XCTAssertTrue(store.mark(0x1B, for: displayA))
        XCTAssertEqual(store.inputs[displayA], 0x1B)
        XCTAssertTrue(store.canChooseAgain(displayA))
        XCTAssertFalse(store.shouldRead(displayA))
        XCTAssertFalse(store.recordRead(0x0F, for: displayA))
        XCTAssertEqual(store.inputs[displayA], 0x1B)
    }

    func testPerDisplayIsolation() {
        var store = MacInputStore()
        store.recordRead(0x0F, for: displayA)
        store.recordRead(0x11, for: displayB)

        store.forget(displayA)
        XCTAssertNil(store.inputs[displayA])
        XCTAssertFalse(store.shouldRead(displayA))
        XCTAssertEqual(store.inputs[displayB], 0x11)
        XCTAssertTrue(store.shouldRead(displayB))

        store.mark(0x1B, for: displayA)
        XCTAssertTrue(store.recordRead(0x12, for: displayB))
        XCTAssertEqual(store.inputs[displayA], 0x1B)
        XCTAssertEqual(store.inputs[displayB], 0x12)
    }
}

@MainActor
final class InputReturnTests: XCTestCase {
    func testChainedSwitchWaitsForDDCReadback() async {
        var ids: [UInt32?] = [2, nil, 7]
        var queried: [UInt32] = []
        let port = await InputReturn.read(resolve: { ids.removeFirst() }, wait: {}) { id in
            queried.append(id)
            return id == 7 ? 17 : nil
        }
        XCTAssertEqual(port, 17)
        XCTAssertEqual(queried, [2, 7])
    }

    func testReadFailureStopsWithoutGuessing() async {
        var reads = 0
        let port = await InputReturn.read(resolve: { 2 }, wait: {}) { _ in
            reads += 1
            return nil
        }
        XCTAssertNil(port)
        XCTAssertEqual(reads, 3)
    }

    func testReturnWaitsThroughSecondHotPlug() async {
        var ids: [UInt32?] = [2, 2, nil, nil, 7, 7, 7, 7, 7, 7]
        let online = await InputReturn.settled(resolve: { ids.removeFirst() }, wait: {})
        XCTAssertTrue(online)
        XCTAssertTrue(ids.isEmpty)
    }

    func testReturnDoesNotSettleWhileOffline() async {
        let online = await InputReturn.settled(resolve: { nil }, wait: {})
        XCTAssertFalse(online)
    }

    func testLateEnumerationWritesOnceUsingNewID() async {
        var polls = 0
        var writes: [UInt32] = []
        let result = await InputReturn.send(resolve: {
            polls += 1
            return polls == 39 ? 7 : nil
        }, wait: {}) { id in
            writes.append(id)
            return true
        }
        XCTAssertEqual(result, .sent)
        XCTAssertEqual(writes, [7])
    }

    func testMissingMonitorDoesNotReportSuccessOrWrite() async {
        var writes = 0
        let result = await InputReturn.send(resolve: { nil }, wait: {}) { _ in
            writes += 1
            return true
        }
        XCTAssertEqual(result, .offline)
        XCTAssertEqual(writes, 0)
    }

    func testFailedWriteIsReportedImmediately() async {
        let result = await InputReturn.send(resolve: { 2 }, wait: { throw CancellationError() }) { _ in false }
        XCTAssertEqual(result, .writeFailed)
    }

    func testCancelledWaitDoesNotSwitchLater() async {
        let result = await InputReturn.send(resolve: { nil }, wait: { throw CancellationError() }) { _ in true }
        XCTAssertEqual(result, .cancelled)
    }

    func testFailedReadHidesCachedTargetUntilFreshRead() {
        var store = MacInputStore()
        store.recordRead(15, for: "A")
        store.recordRead(17, for: "B")
        store.recordRead(nil, for: "A")
        XCTAssertNil(store.current["A"])
        XCTAssertEqual(store.current["B"], 17)
        XCTAssertTrue(store.hasState("A"))
        XCTAssertTrue(store.shouldRead("A"))
        store.recordRead(15, for: "A")
        XCTAssertEqual(store.current["A"], 15)
    }

    func testManualPortSurvivesFailedRead() {
        var store = MacInputStore()
        store.recordRead(15, for: "A")
        store.recordRead(nil, for: "A")
        store.mark(17, for: "A")
        store.recordRead(nil, for: "A")
        XCTAssertEqual(store.current["A"], 17)
    }
}
