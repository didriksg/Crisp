import Foundation

/// HDMI-CEC over the DisplayPort AUX tunnel (#371). The tunnel registers read the same with a TV and with a
/// plain HDMI monitor. Look for a sent flag or a fresh power status from the TV (#416).
struct CECVolume {
    struct Status: Equatable {
        let level: Int
        let muted: Bool
    }

    enum Key: UInt8 { case up = 0x41, down = 0x42, mute = 0x43 }
    enum Failure: Error, Equatable { case unavailable, notReady, busy, transmission, noReply }

    protocol Registers {
        func read(_ address: UInt32, count: Int) throws -> [UInt8]
        func write(_ address: UInt32, bytes: [UInt8]) throws
    }

    private let io: any Registers
    private let source: UInt8

    init(_ io: any Registers) throws {
        self.io = io
        // Leave the tunnel, snooping and logical addresses entirely to macOS.
        let tunnel = try io.read(0x3000, count: 2)
        let bytes = try io.read(0x300e, count: 2)
        let mask = UInt16(bytes[0]) | UInt16(bytes[1]) << 8
        guard tunnel[0] & 1 != 0, tunnel[1] & 1 != 0,
              let address = [4, 8, 11].first(where: { mask & (1 << $0) != 0 })
        else { throw Failure.notReady }
        source = UInt8(address)
    }

    static func report(_ frame: [UInt8], info: UInt8, source: UInt8) -> Status? {
        // Message ended, no HPD loss, encoded length 2 (three bytes).
        guard info & 0xaf == 0x82, frame.count == 3, frame[0] == source, frame[1] == 0x7a else { return nil }
        let level = Int(frame[2] & 0x7f)
        guard level <= 100 else { return nil } // 0x7f means unknown.
        return Status(level: level, muted: frame[2] & 0x80 != 0)
    }

    private func byte(_ address: UInt32) throws -> UInt8 {
        try io.read(address, count: 1)[0]
    }

    /// `unconfirmed`: the send bit cleared and no flag was seen. A plain monitor ends like that, and so can a
    /// TV, because corercd shares the flag register and can clear it first.
    enum Sent { case acknowledged, unconfirmed }

    @discardableResult
    private func send(_ payload: [UInt8]) throws -> Sent {
        let frame = [source << 4] + payload
        let deadline = ContinuousClock.now + .milliseconds(350)
        let releasing = payload == [0x45]
        while try byte(0x3003) & 0x80 != 0 {
            if !releasing { try Task.checkCancellation() }
            guard .now < deadline else { throw Failure.busy }
            Thread.sleep(forTimeInterval: 0.005)
        }
        // Once the send bit is set, finish the transmission and always
        // release a pressed key, even when a new gesture cancels this task.
        if !releasing { try Task.checkCancellation() }
        // Clear only transmit flags. corercd owns the receive queue.
        try io.write(0x3004, bytes: [0xf0])
        try io.write(0x3020, bytes: frame)
        let descriptor = UInt8(frame.count - 1) | 0x10
        try io.write(0x3003, bytes: [descriptor | 0x80])
        let end = ContinuousClock.now + .milliseconds(600)
        repeat {
            var flags = try byte(0x3004)
            // The acknowledge can land between the two reads, so the flags are read once more.
            let done = try flags & 0xf0 == 0 && byte(0x3003) == descriptor
            if done { flags = try byte(0x3004) }
            guard flags & 0xe0 == 0 else { throw Failure.transmission }
            if flags & 0x10 != 0 { return .acknowledged }
            if done { return .unconfirmed }
            Thread.sleep(forTimeInterval: 0.002)
        } while .now < end
        throw Failure.transmission
    }

    /// One Give Device Power Status to address 0. The receive buffer can survive a cable swap, so
    /// only a change after the question can make up for a sent flag that macOS cleared first.
    func isTV() throws -> Bool {
        let before = try? receivedMessage().frame
        if try send([0x8f]) == .acknowledged { return true }
        guard var previous = before else { return false }

        // A busy TV took about 1.5 s to reply on #416. This runs on the controller's AUX queue.
        let end = ContinuousClock.now + .milliseconds(1600)
        repeat {
            try Task.checkCancellation()
            let message = try receivedMessage()
            if message.frame != previous, Self.isPowerReport(message.frame, info: message.info, source: source) { return true }
            previous = message.frame
            Thread.sleep(forTimeInterval: 0.02)
        } while .now < end
        return false
    }

    /// A one-byte poll can leave the previous opcode and operand in the buffer. Compare the
    /// encoded length too, so a new three-byte report with the same power state still counts.
    private func receivedMessage() throws -> (info: UInt8, frame: [UInt8]) {
        let info = try byte(0x3002)
        let frame = try info & 0x0f == 2 ? io.read(0x3010, count: 3) : []
        return (info, frame)
    }

    static func isPowerReport(_ frame: [UInt8], info: UInt8, source: UInt8) -> Bool {
        info & 0xaf == 0x82 && frame.count == 3 && frame[0] == source && frame[1] == 0x90 && frame[2] <= 3
    }

    func press(_ key: Key) throws {
        do {
            try send([0x44, key.rawValue])
        } catch is CancellationError {
            throw CancellationError()
        } catch Failure.busy {
            // No press was sent while another client owned the transmitter.
            throw Failure.busy
        } catch {
            // Even on timeout the press may have reached the TV.
            _ = try? send([0x45])
            throw error
        }
        Thread.sleep(forTimeInterval: 0.035)
        do { try send([0x45]) } catch { try send([0x45]) }
        Thread.sleep(forTimeInterval: 0.04)
    }

    func status() throws -> Status {
        // macOS can consume the receive IRQ before we see it. If the last
        // packet already holds a level, get a different, read-only reply
        // first. Re-reading an unchanged buffer is never proof of life.
        if try io.read(0x3010, count: 2) == [source, 0x7a] {
            try send([0x8f]) // Give Device Power Status, no power change.
            let deadline = ContinuousClock.now + .milliseconds(450)
            while try io.read(0x3010, count: 2) == [source, 0x7a] {
                try Task.checkCancellation()
                guard .now < deadline else { throw Failure.noReply }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        try send([0x71]) // Give Audio Status
        let end = ContinuousClock.now + .milliseconds(700)
        repeat {
            try Task.checkCancellation()
            let info = try byte(0x3002)
            let frame = try io.read(0x3010, count: 3)
            if let status = Self.report(frame, info: info, source: source) { return status }
            Thread.sleep(forTimeInterval: 0.01)
        } while .now < end
        throw Failure.noReply
    }
}

/// When Crisp may send the one frame that finds a TV. A person opening the panel, or a display that arrived
/// away from a wake: nothing else. A TV in standby can wake badly after a stray frame, and a wake brings
/// displays back as arrivals. A known TV is set up again with no frame.
enum CECDetection: Equatable {
    case restore, ask, nothing
    enum Trigger: String { case lateArrival = "late arrival", panelOpen = "panel open", other }

    static func step(_ trigger: Trigger, knownTV: Bool, nearWake: Bool) -> CECDetection {
        if knownTV { return .restore }
        switch trigger {
        case .panelOpen: return .ask
        case .lateArrival: return nearWake ? .nothing : .ask
        case .other: return .nothing
        }
    }
}

/// At most one press on the wire and three waiting. A reversal or mute
/// replaces the backlog, but the active key still gets its release.
struct CECKeyQueue {
    typealias Key = CECVolume.Key
    private(set) var active: Key?
    private var pending: [Key] = []
    private var expiry = ContinuousClock.now

    /// True only when the caller needs to start the transmitter.
    @discardableResult
    mutating func enqueue(_ key: Key, now: ContinuousClock.Instant = .now) -> Bool {
        guard active != nil else {
            active = key
            return true
        }
        if key == .mute || pending.last != key { pending.removeAll() }
        if key == .mute && active == .mute { return false }
        if pending.count < 3 { pending.append(key) }
        expiry = now + .milliseconds(750)
        return false
    }

    mutating func finished(success: Bool, now: ContinuousClock.Instant = .now) {
        // A missing ACK can still mean the TV acted. Drop same-direction
        // repeats on failure but keep a more recent reversal or mute.
        if now >= expiry || (!success && pending.first == active) { pending.removeAll() }
        active = pending.isEmpty ? nil : pending.removeFirst()
    }
}
