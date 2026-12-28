import XCTest

final class CECVolumeTests: XCTestCase {
    private final class Adapter: CECVolume.Registers {
        var tunnel: [UInt8] = [7, 1]
        var mask: [UInt8] = [0x10, 0x80]
        var received: [UInt8] = [0, 0, 0]
        var receiveInfo: UInt8 = 0xd2
        var frames: [[UInt8]] = []
        var rejectPress = false
        var connected = true
        var writes: [UInt32] = []
        /// 0x3004 after a send, one value per read, the last one repeated. [0] is a plain HDMI monitor.
        var flags: [UInt8] = [0x10]
        private var flagReads = 0
        private var transmitInfo: UInt8 = 0

        func read(_ address: UInt32, count: Int) throws -> [UInt8] {
            switch address {
            case 0x3000: return tunnel
            case 0x300e: return mask
            case 0x3002: return [receiveInfo]
            case 0x3003: return [transmitInfo]
            case 0x3004:
                if rejectPress && frames.last?[1] == 0x44 { return [0x40] }
                defer { flagReads += 1 }
                return [flags[min(flagReads, flags.count - 1)]]
            case 0x3010: return Array(received.prefix(count))
            default: throw CECVolume.Failure.unavailable
            }
        }

        func write(_ address: UInt32, bytes: [UInt8]) throws {
            writes.append(address)
            if address == 0x3020 { frames.append(bytes) }
            if address == 0x3003 {
                transmitInfo = bytes[0] & 0x7f
                flagReads = 0
            }
            if address == 0x3003, connected {
                receiveInfo = 0xd2
                switch frames.last?[1] {
                case 0x71: received = [4, 0x7a, 37]
                case 0x8f: received = [4, 0x90, 0]
                default: break
                }
            }
        }
    }

    func testRequiresMatchingTVReplyAndKnownLevel() {
        func parse(_ bytes: [UInt8], _ info: UInt8 = 0xd2) -> CECVolume.Status? {
            CECVolume.report(bytes, info: info, source: 4)
        }
        XCTAssertEqual(parse([4, 0x7a, 0xa5]), .init(level: 37, muted: true))
        XCTAssertEqual(parse([4, 0x7a, 0]), .init(level: 0, muted: false))
        XCTAssertNil(parse([4, 0x7a, 127]))
        XCTAssertNil(parse([4, 0x7a, 101]))
        XCTAssertNil(parse([0x54, 0x7a, 37]))
        XCTAssertNil(parse([8, 0x7a, 37]))
        XCTAssertNil(parse([4, 0x90, 0]))
        XCTAssertNil(parse([4, 0x7a]))
        XCTAssertNil(parse([4, 0x7a, 37], 0xd1))
        XCTAssertNil(parse([4, 0x7a, 37], 0x52))
        XCTAssertNil(parse([4, 0x7a, 37], 0xf2))
    }

    func testNoTunnelOrPlaybackAddressNeverWrites() {
        let adapter = Adapter()
        adapter.tunnel = [7, 0]
        XCTAssertThrowsError(try CECVolume(adapter)) { error in
            XCTAssertEqual(error as? CECVolume.Failure, .notReady)
        }
        adapter.tunnel = [0, 1]
        XCTAssertThrowsError(try CECVolume(adapter)) { error in
            XCTAssertEqual(error as? CECVolume.Failure, .notReady)
        }
        adapter.tunnel = [7, 1]
        adapter.mask = [0, 0x80]
        XCTAssertThrowsError(try CECVolume(adapter)) { error in
            XCTAssertEqual(error as? CECVolume.Failure, .notReady)
        }
        XCTAssertTrue(adapter.writes.isEmpty)
    }

    func testTunnelingWithoutWireOrWithStaleReplyDoesNotQualify() throws {
        let adapter = Adapter()
        adapter.connected = false
        let wire = try CECVolume(adapter)
        XCTAssertThrowsError(try wire.status())
        adapter.received = [4, 0x7a, 37]
        XCTAssertThrowsError(try wire.status())
    }

    func testFreshUnchangedLevelAndRemoteKeys() throws {
        let adapter = Adapter()
        let wire = try CECVolume(adapter)
        XCTAssertEqual(try wire.status().level, 37)
        XCTAssertEqual(try wire.status().level, 37)
        XCTAssertEqual(adapter.frames, [[0x40, 0x71], [0x40, 0x8f], [0x40, 0x71]])
        try wire.press(.down)
        try wire.press(.mute)
        XCTAssertEqual(adapter.frames.suffix(4), [[0x40, 0x44, 0x42], [0x40, 0x45], [0x40, 0x44, 0x43], [0x40, 0x45]])
        XCTAssertTrue(Set(adapter.writes).isSubset(of: [0x3003, 0x3004, 0x3020]))
    }

    func testSentFlagConfirmsTVWithoutReply() throws {
        let adapter = Adapter()
        adapter.connected = false
        XCTAssertTrue(try CECVolume(adapter).isTV())
        XCTAssertEqual(adapter.frames, [[0x40, 0x8f]])
        // The acknowledge lands after the flag read and before the send bit read.
        adapter.flags = [0, 0x10]
        XCTAssertTrue(try CECVolume(adapter).isTV())
        adapter.flags = [0, 0x40]
        XCTAssertThrowsError(try CECVolume(adapter).isTV())
        XCTAssertTrue(Set(adapter.writes).isSubset(of: [0x3003, 0x3004, 0x3020]))
    }

    func testFreshPowerReplyConfirmsTVWhenSentFlagWasMissed() throws {
        let adapter = Adapter()
        adapter.flags = [0]
        adapter.received = [4, 0x46, 0x6d]
        XCTAssertTrue(try CECVolume(adapter).isTV())
        XCTAssertEqual(adapter.frames, [[0x40, 0x8f]])
    }

    func testPowerReportAfterPollWithIdenticalBufferBytes() throws {
        let adapter = Adapter()
        adapter.flags = [0]
        adapter.receiveInfo = 0xd0
        adapter.received = [4, 0x90, 0]
        XCTAssertTrue(try CECVolume(adapter).isTV())
    }

    func testPowerReportMustBeCompleteAndAddressedToThisPlayer() {
        func matches(_ frame: [UInt8], _ info: UInt8 = 0xd2) -> Bool {
            CECVolume.isPowerReport(frame, info: info, source: 8)
        }
        XCTAssertTrue(matches([8, 0x90, 3]))
        XCTAssertFalse(matches([4, 0x90, 0]))
        XCTAssertFalse(matches([0x58, 0x90, 0]))
        XCTAssertFalse(matches([8, 0x7a, 0]))
        XCTAssertFalse(matches([8, 0x90, 4]))
        XCTAssertFalse(matches([8, 0x90]))
        XCTAssertFalse(matches([8, 0x90, 0], 0xd0))
        XCTAssertFalse(matches([8, 0x90, 0], 0xf2))
    }

    func testUnchangedPowerReplyCannotIdentifyANewMonitor() throws {
        let adapter = Adapter()
        adapter.flags = [0]
        adapter.connected = false
        adapter.received = [4, 0x90, 0]
        XCTAssertFalse(try CECVolume(adapter).isTV())
        XCTAssertEqual(adapter.frames, [[0x40, 0x8f]])
    }

    /// corercd can clear the sent flag before Crisp reads it, so a key press with no flag still counts.
    func testPressWithNoFlagStillCountsAsSent() throws {
        let adapter = Adapter()
        adapter.flags = [0]
        try CECVolume(adapter).press(.up)
        XCTAssertEqual(adapter.frames, [[0x40, 0x44, 0x41], [0x40, 0x45]])
    }

    /// Frames to find a TV go out only at a panel open and for a display that arrived away from a wake.
    func testDetectionSendsAFrameOnlyAtPanelOpenAndLateArrival() {
        typealias Step = CECDetection
        for trigger in [Step.Trigger.lateArrival, .panelOpen, .other] {
            for nearWake in [false, true] {
                XCTAssertEqual(Step.step(trigger, knownTV: true, nearWake: nearWake), .restore)
            }
        }
        XCTAssertEqual(Step.step(.panelOpen, knownTV: false, nearWake: false), .ask)
        XCTAssertEqual(Step.step(.panelOpen, knownTV: false, nearWake: true), .ask)
        XCTAssertEqual(Step.step(.lateArrival, knownTV: false, nearWake: false), .ask)
        XCTAssertEqual(Step.step(.lateArrival, knownTV: false, nearWake: true), .nothing)
        XCTAssertEqual(Step.step(.other, knownTV: false, nearWake: false), .nothing)
        XCTAssertEqual(Step.step(.other, knownTV: false, nearWake: true), .nothing)
    }

    func testFailedPressStillReleasesWithoutRepeating() throws {
        let adapter = Adapter()
        adapter.mask = [0, 1]
        adapter.rejectPress = true
        let wire = try CECVolume(adapter)
        XCTAssertThrowsError(try wire.press(.up))
        XCTAssertEqual(adapter.frames, [[0x80, 0x44, 0x41], [0x80, 0x45]])
    }
}

extension CECVolumeTests {
    func testRapidInputIsBoundedAndReversalReplacesPendingKeys() {
        var queue = CECKeyQueue()
        let now = ContinuousClock.now
        XCTAssertTrue(queue.enqueue(.up, now: now))
        for _ in 0..<12 { XCTAssertFalse(queue.enqueue(.up, now: now)) }
        for _ in 0..<4 {
            XCTAssertEqual(queue.active, .up)
            queue.finished(success: true, now: now)
        }
        XCTAssertNil(queue.active)

        queue.enqueue(.up, now: now)
        queue.enqueue(.up, now: now)
        queue.enqueue(.down, now: now)
        queue.finished(success: false, now: now)
        XCTAssertEqual(queue.active, .down)
        queue.finished(success: true, now: now)
        XCTAssertNil(queue.active)
    }

    func testMuteDoesNotRepeatAndOldWheelInputExpires() {
        var queue = CECKeyQueue()
        let now = ContinuousClock.now
        queue.enqueue(.up, now: now)
        queue.enqueue(.up, now: now)
        queue.enqueue(.mute, now: now)
        queue.finished(success: true, now: now)
        XCTAssertEqual(queue.active, .mute)
        XCTAssertFalse(queue.enqueue(.mute, now: now))
        queue.finished(success: true, now: now)
        XCTAssertNil(queue.active)

        queue.enqueue(.down, now: now)
        queue.enqueue(.down, now: now)
        queue.finished(success: true, now: now + .seconds(1))
        XCTAssertNil(queue.active)
    }
}
