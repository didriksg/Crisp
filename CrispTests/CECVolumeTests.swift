import XCTest

final class CECVolumeTests: XCTestCase {
    private final class Adapter: CECVolume.Registers {
        var tunnel: [UInt8] = [7, 1]
        var mask: [UInt8] = [0x10, 0x80]
        var received: [UInt8] = [0, 0, 0]
        var frames: [[UInt8]] = []
        var rejectPress = false
        var connected = true
        var writes: [UInt32] = []

        func read(_ address: UInt32, count: Int) throws -> [UInt8] {
            switch address {
            case 0x3000: return tunnel
            case 0x300e: return mask
            case 0x3002: return [0xd2]
            case 0x3003: return [0]
            case 0x3004: return [rejectPress && frames.last?[1] == 0x44 ? 0x40 : 0x10]
            case 0x3010: return Array(received.prefix(count))
            default: throw CECVolume.Failure.unavailable
            }
        }

        func write(_ address: UInt32, bytes: [UInt8]) throws {
            writes.append(address)
            if address == 0x3020 { frames.append(bytes) }
            if address == 0x3003, connected {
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

    func testProbeHoldLetsTheConnectRetryThroughThenWaitsTenMinutes() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var hold = CECProbeHold()
        XCTAssertTrue(hold.allowsProbe(now: start))
        hold.missed(now: start)
        XCTAssertTrue(hold.allowsProbe(now: start + 3))
        hold.missed(now: start + 3)
        XCTAssertFalse(hold.allowsProbe(now: start + 60))
        XCTAssertTrue(hold.allowsProbe(now: start + 603))
        hold.missed(now: start + 603)
        XCTAssertFalse(hold.allowsProbe(now: start + 660))
    }

    func testProbeHoldIgnoresBusyAndWakeOnlyLinkNotReady() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var hold = CECProbeHold()
        for _ in 0..<5 {
            hold.record(.busy, whileWaking: false, now: start)
            hold.record(.notReady, whileWaking: true, now: start)
        }
        XCTAssertTrue(hold.allowsProbe(now: start))

        hold.record(.notReady, whileWaking: false, now: start)
        hold.record(.notReady, whileWaking: false, now: start + 1)
        XCTAssertFalse(hold.allowsProbe(now: start + 60))
        XCTAssertTrue(hold.allowsProbe(now: start + 601))
    }

    func testProbeHoldStillCountsNoReplyDuringWake() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var hold = CECProbeHold()
        hold.record(.noReply, whileWaking: true, now: start)
        hold.record(.noReply, whileWaking: true, now: start + 4)
        XCTAssertFalse(hold.allowsProbe(now: start + 60))
    }
}
