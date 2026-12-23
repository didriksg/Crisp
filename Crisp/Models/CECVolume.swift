import Foundation

/// HDMI-CEC over the DisplayPort AUX tunnel (#371). A capability bit alone
/// says nothing about the CEC wire. Require a fresh reply from logical TV 0.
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

    private func send(_ payload: [UInt8]) throws {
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
            let flags = try byte(0x3004)
            guard flags & 0xe0 == 0 else { throw Failure.transmission }
            // macOS can acknowledge the IRQ before we see it. Completion
            // alone never establishes support: only the TV's reply does.
            if flags & 0x10 != 0 { return }
            if try byte(0x3003) == descriptor { return }
            Thread.sleep(forTimeInterval: 0.002)
        } while .now < end
        throw Failure.transmission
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
            try? send([0x45])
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

/// A display that gives no answer over CEC is most often a monitor, not a TV. The first two misses are
/// free (the probe at connect and its retry a few seconds later, when a TV can still be starting); after
/// that a panel open asks at most once in ten minutes.
struct CECProbeHold {
    private var misses = 0
    private var last = Date.distantPast

    /// Busy means the query never reached the wire. Not ready is transient only while the wake passes are
    /// trying a TV whose link can still be coming up; on a steady panel open it counts like any other miss.
    mutating func record(_ failure: CECVolume.Failure, whileWaking: Bool, now: Date = Date()) {
        if failure == .busy { return }
        if failure == .notReady && whileWaking { return }
        missed(now: now)
    }

    mutating func missed(now: Date = Date()) {
        misses += 1
        last = now
    }

    func allowsProbe(now: Date = Date()) -> Bool {
        misses < 2 || now.timeIntervalSince(last) >= 600
    }
}
