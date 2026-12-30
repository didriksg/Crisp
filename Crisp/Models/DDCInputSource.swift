import Foundation

/// Input select over DDC (VCP 0x60, #196): the inputs a monitor lists in its capabilities
/// string, their MCCS names, and the text a person types. Measured behaviour (bad reply rate,
/// what macOS does while the monitor shows another source): docs/ddc-notes.md (input switching).
enum DDCInputSource {
    static let vcp: UInt8 = 0x60

    /// Offered when the monitor lists none: DisplayPort 1 and 2, HDMI 1 and 2, USB-C (0x1B,
    /// outside MCCS but what most monitors use).
    static let standard: [UInt16] = [0x0F, 0x10, 0x11, 0x12, 0x1B]

    private static let names: [UInt16: String] = [
        0x01: "VGA 1", 0x02: "VGA 2", 0x03: "DVI 1", 0x04: "DVI 2",
        0x0F: "DisplayPort 1", 0x10: "DisplayPort 2",
        0x11: "HDMI 1", 0x12: "HDMI 2", 0x1B: "USB-C"
    ]

    static func name(for value: UInt16) -> String? { names[value] }

    /// The current input as reported: MCCS puts it in the low byte; some monitors set flags in the high byte.
    static func current(fromReply value: UInt16) -> UInt16 { value & 0xFF }

    /// The values in the `60(...)` entry of a capabilities string's `vcp(...)` list, in monitor
    /// order, or nil. Tolerates real strings: spaces in the parentheses, codes run together,
    /// lower-case hex, odd tokens like `E2A020(000204)`.
    static func values(inCapabilities capabilities: String) -> [UInt16]? {
        let chars = Array(capabilities.uppercased())
        guard let start = vcpListStart(in: chars) else { return nil }
        var depth = 1
        var token = ""
        var index = start
        while index < chars.count, depth > 0 {
            let char = chars[index]
            index += 1
            switch char {
            case "(":
                let code = String(token.suffix(2))
                token = ""
                var inner = ""
                var level = 1
                while index < chars.count {
                    let next = chars[index]
                    index += 1
                    if next == "(" { level += 1 } else if next == ")" {
                        level -= 1
                        if level == 0 { break }
                    }
                    inner.append(next)
                }
                if code == "60" { return hexValues(inner) }
            case ")":
                depth -= 1
            case " ", "\t", "\n", "\r":
                token = ""
            default:
                token.append(char)
            }
        }
        return nil
    }

    private static func vcpListStart(in chars: [Character]) -> Int? {
        let marker: [Character] = ["V", "C", "P", "("]
        guard chars.count >= marker.count else { return nil }
        for index in 0...(chars.count - marker.count) where Array(chars[index..<index + marker.count]) == marker {
            if index > 0, chars[index - 1].isLetter { continue }
            return index + marker.count
        }
        return nil
    }

    private static func hexValues(_ text: String) -> [UInt16] {
        var values: [UInt16] = []
        for word in text.split(whereSeparator: \.isWhitespace) {
            let digits = Array(word)
            guard digits.count.isMultiple(of: 2) else { continue }
            for pair in stride(from: 0, to: digits.count, by: 2) {
                if let value = UInt16(String(digits[pair...pair + 1]), radix: 16), value != 0,
                   !values.contains(value) {
                    values.append(value)
                }
            }
        }
        return values
    }

    /// The value for what a person typed: a connector name in any case and spacing ("HDMI 1",
    /// "hdmi1", "dp2", "usb-c"), a decimal ("17", as m1ddc takes it) or hex ("0x11"). nil otherwise or for 0.
    static func value(from text: String) -> UInt16? {
        let compact = text.lowercased().filter { !" -_".contains($0) }
        if let named = aliases[compact] { return named }
        let parsed = compact.hasPrefix("0x") ? UInt16(compact.dropFirst(2), radix: 16) : UInt16(compact)
        guard let parsed, parsed != 0 else { return nil }
        return parsed
    }

    private static let aliases: [String: UInt16] = {
        var aliases: [String: UInt16] = ["dp1": 0x0F, "dp2": 0x10]
        for (value, name) in names { aliases[name.lowercased().filter { !" -".contains($0) }] = value }
        return aliases
    }()
}

/// The capabilities string travels in chunks: a request names an offset, the reply carries up
/// to 32 bytes, an empty reply ends it (DDC/CI 1.1, request 0xF3, reply 0xE3).
enum DDCCapabilities {
    /// The request bytes after the 0x51 sub-address, checksum included.
    static func request(offset: Int) -> [UInt8] {
        let payload: [UInt8] = [0x83, 0xF3, UInt8((offset >> 8) & 0xFF), UInt8(offset & 0xFF)]
        return payload + [payload.reduce(UInt8(0x6E ^ 0x51), ^)]
    }

    static let replyLength = 38

    /// The data in one reply, empty at the end of the string, or nil when the header, offset
    /// echo, length or checksum fails.
    static func data(fromReply reply: [UInt8], offset: Int) -> [UInt8]? {
        guard reply.count >= 6, reply[0] == 0x6E, reply[2] == 0xE3 else { return nil }
        let length = Int(reply[1] & 0x7F)
        guard length >= 3, length <= 35, reply.count > length + 2,
              Int(reply[3]) << 8 | Int(reply[4]) == offset else { return nil }
        let checksum = reply[0..<(length + 2)].reduce(UInt8(0x50), ^)
        guard checksum == reply[length + 2] else { return nil }
        return Array(reply[5..<(length + 2)])
    }
}

/// Which input this Mac is on, by display UUID. A user mark always wins over later or
/// in-flight DDC reads, and a forgotten value blocks automatic reads until the user picks
/// again, so a monitor that reports the wrong input can't overwrite the choice.
struct MacInputStore: Equatable, Sendable {
    var inputs: [String: UInt16] = [:]
    var marked: Set<String> = []

    // Keep the saved port for discovery, but never present a failed automatic read as current.
    private(set) var unreadable: Set<String> = []

    var current: [String: UInt16] { inputs.filter { !unreadable.contains($0.key) } }

    func shouldRead(_ uuid: String) -> Bool { !marked.contains(uuid) }

    func canChooseAgain(_ uuid: String) -> Bool { inputs[uuid] != nil }

    func hasState(_ uuid: String) -> Bool { inputs[uuid] != nil || marked.contains(uuid) }

    @discardableResult
    mutating func recordRead(_ value: UInt16?, for uuid: String) -> Bool {
        guard shouldRead(uuid) else { return false }
        guard let value else {
            unreadable.insert(uuid)
            return false
        }
        unreadable.remove(uuid)
        guard inputs[uuid] != value else { return false }
        inputs[uuid] = value
        return true
    }

    @discardableResult
    mutating func mark(_ value: UInt16, for uuid: String) -> Bool {
        guard inputs[uuid] != value || !marked.contains(uuid) else { return false }
        inputs[uuid] = value
        unreadable.remove(uuid)
        marked.insert(uuid)
        return true
    }

    @discardableResult
    mutating func forget(_ uuid: String) -> Bool {
        unreadable.remove(uuid)
        let removed = inputs.removeValue(forKey: uuid) != nil
        let inserted = marked.insert(uuid).inserted
        return removed || inserted
    }
}

/// WindowServer can acknowledge an enable many seconds before the monitor reappears.
@MainActor
enum InputReturn {
    enum Outcome: Equatable { case sent, offline, writeFailed, cancelled }

    // A chained Set Display Input can arrive while the monitor is still re-linking.
    // Resolve the UUID again on every attempt because the framebuffer can change.
    // Space out three probes to stay below the six-failure DDC quarantine threshold.
    static func read(
        resolve: () -> UInt32?,
        wait: () async throws -> Void = { try await Task.sleep(for: .seconds(2)) },
        query: (UInt32) async -> UInt16?
    ) async -> UInt16? {
        for attempt in 0...2 {
            guard !Task.isCancelled else { return nil }
            if let id = resolve(), let value = await query(id) { return value }
            guard attempt < 2 else { break }
            do { try await wait() } catch { return nil }
        }
        return nil
    }

    // Switching back can cause a second hot plug. Let the link settle before Shortcuts
    // resolves the display for the next action, even when the first poll still sees it.
    static func settled(
        resolve: () -> UInt32?,
        wait: () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) }
    ) async -> Bool {
        var stable = 0
        var previous: UInt32?
        for _ in 0..<24 {
            do { try await wait() } catch { return false }
            let id = resolve()
            stable = id == nil ? 0 : (id == previous ? stable + 1 : 1)
            previous = id
            if stable == 6 { return true }
        }
        return false
    }

    static func send(
        resolve: () -> UInt32?,
        wait: () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) },
        write: (UInt32) async -> Bool
    ) async -> Outcome {
        for attempt in 0...60 {
            guard !Task.isCancelled else { return .cancelled }
            if let id = resolve() { return await write(id) ? .sent : .writeFailed }
            guard attempt < 60 else { break }
            do { try await wait() } catch { return .cancelled }
        }
        return .offline
    }
}
