// Diagnostic for HDMI-CEC over the DisplayPort AUX tunnel (#371): prints what the registry says about CEC,
// then each external display's tunnel registers (DPCD 0x3000 and up). Read-only by default: only DPCD reads,
// no frame goes on the CEC wire, nothing is written. It prints no serial number and no EDID.
//   swift scripts/cec-probe.swift
// With --ask it also sends two questions to logical address 0 (the TV), Give Device Power Status and Give
// Audio Status, and prints what comes back. That puts two short frames on the CEC wire:
//   swift scripts/cec-probe.swift --ask
import Foundation
import IOKit

let ask = CommandLine.arguments.contains("--ask")

typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
typealias Read = @convention(c) (CFTypeRef, UInt32, UnsafeMutableRawPointer, UInt32) -> Int32
typealias Write = @convention(c) (CFTypeRef, UInt32, UnsafeRawPointer, UInt32) -> Int32

func symbol<T>(_ name: String, as type: T.Type) -> T? {
    guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
          let address = dlsym(handle, name) else { return nil }
    return unsafeBitCast(address, to: type)
}

func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined(separator: " ") }
func milliseconds(since start: ContinuousClock.Instant) -> Int {
    let passed = ContinuousClock.now - start
    return Int(passed.components.seconds * 1000) + Int(passed.components.attoseconds / 1_000_000_000_000_000)
}

func services(_ className: String) -> [io_service_t] {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS
    else { return [] }
    defer { IOObjectRelease(iterator) }
    var found: [io_service_t] = []
    while case let entry = IOIteratorNext(iterator), entry != 0 { found.append(entry) }
    return found
}

func properties(_ entry: io_service_t) -> [String: Any] {
    var unmanaged: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(entry, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
          let dictionary = unmanaged?.takeRetainedValue() as? [String: Any] else { return [:] }
    return dictionary
}

func path(_ entry: io_service_t) -> String {
    var buffer = [CChar](repeating: 0, count: 512)
    guard IORegistryEntryGetPath(entry, kIOServicePlane, &buffer) == KERN_SUCCESS else { return "" }
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

/// The display controller in a registry path ("dispext0"), the name that ties a display to its AUX endpoint.
func controller(_ path: String) -> String {
    path.split(separator: "/")
        .map { String($0.prefix { $0 != "@" && $0 != ":" }) }
        .last { $0.range(of: #"^disp(ext)?\d+$"#, options: .regularExpression) != nil } ?? "?"
}

/// One line per value, cut short. Keys that can identify one device are left out.
func show(_ dictionary: [String: Any], only keys: [String]? = nil) {
    let hidden = ["serial", "uuid", "edid", "eventlog"]
    for key in dictionary.keys.sorted() where keys?.contains(key) ?? true {
        guard !hidden.contains(where: key.lowercased().contains) else { continue }
        let text = String(describing: dictionary[key]!).replacingOccurrences(of: "\n", with: " ")
        print("    \(key) = \(text.prefix(140))")
    }
}

// 1. The Mac.
var size = 0
sysctlbyname("hw.model", nil, &size, nil, 0)
var model = [CChar](repeating: 0, count: max(size, 1))
sysctlbyname("hw.model", &model, &size, nil, 0)
print("=== Mac ===")
print("\(String(decoding: model.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")

let pgrep = Process()
pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
pgrep.arguments = ["-x", "corercd"]
pgrep.standardOutput = FileHandle.nullDevice
try? pgrep.run()
pgrep.waitUntilExit()
print("corercd (the system's CEC daemon) running: \(pgrep.terminationStatus == 0 ? "yes" : "no")")

// 2. What the registry says with no traffic at all.
print("\n=== Registry ===")
for className in ["IOCECService", "IODPCECInterface", "IODPCECController"] {
    let nodes = services(className)
    print("\(className): \(nodes.count) node(s)")
    for node in nodes {
        print("  on \(controller(path(node)))")
        show(properties(node))
        IOObjectRelease(node)
    }
}
for node in services("AppleHDMIPortController") {
    print("AppleHDMIPortController:")
    show(properties(node), only: ["PortTypeDescription", "ConnectionActive", "ConnectionCount", "HDMI_HPD",
                                  "FeaturesSupported", "FeaturesEnabled", "TransportsActive"])
    IOObjectRelease(node)
}
var names: [String: String] = [:]
for node in services("IOMobileFramebuffer") {
    let attributes = properties(node)["DisplayAttributes"] as? [String: Any]
    if let name = (attributes?["ProductAttributes"] as? [String: Any])?["ProductName"] as? String {
        names[controller(path(node))] = name
    }
    IOObjectRelease(node)
}

// 3. The tunnel registers of each external display.
guard let create = symbol("IODPDeviceCreateWithService", as: Create.self),
      let readDPCD = symbol("IODPDeviceReadDPCD", as: Read.self),
      let writeDPCD = symbol("IODPDeviceWriteDPCD", as: Write.self) else {
    print("\nThe IODPDevice functions are not in this macOS; nothing more to read.")
    exit(0)
}

struct Tunnel {
    let device: CFTypeRef
    let readDPCD: Read
    let writeDPCD: Write

    func read(_ address: UInt32, _ count: Int) -> [UInt8]? {
        var data = [UInt8](repeating: 0, count: count)
        return readDPCD(device, address, &data, UInt32(count)) == 0 ? data : nil
    }

    /// Only the transmit registers the app itself writes: the transmit flags, the buffer and the send descriptor.
    func write(_ address: UInt32, _ bytes: [UInt8]) -> Bool {
        guard [0x3003, 0x3004, 0x3020].contains(address) else { return false }
        return writeDPCD(device, address, bytes, UInt32(bytes.count)) == 0
    }

    func line(_ label: String, _ address: UInt32, _ count: Int) -> [UInt8]? {
        let start = ContinuousClock.now
        let bytes = read(address, count)
        let took = milliseconds(since: start)
        print("  \(String(format: "0x%04x", address)) \(label): \(bytes.map(hex) ?? "read failed") (\(took) ms)")
        return bytes
    }

    /// Sends one frame as the app does and says what the transmit registers showed.
    func send(_ frame: [UInt8]) -> String {
        let start = ContinuousClock.now
        while let info = read(0x3003, 1), info[0] & 0x80 != 0 {
            guard milliseconds(since: start) < 350 else { return "not sent: the transmitter stayed busy" }
            Thread.sleep(forTimeInterval: 0.005)
        }
        guard write(0x3004, [0xf0]), write(0x3020, frame) else { return "not sent: a register write failed" }
        let descriptor = UInt8(frame.count - 1) | 0x10
        guard write(0x3003, [descriptor | 0x80]) else { return "not sent: the send write failed" }
        var seen: Set<UInt8> = []
        while milliseconds(since: start) < 950 {
            guard let flags = read(0x3004, 1)?[0], let info = read(0x3003, 1)?[0] else { return "a read failed after the send" }
            seen.insert(flags)
            let all = seen.sorted().map { String(format: "%02x", $0) }.joined(separator: ",")
            if flags & 0xe0 != 0 { return "error flag after \(milliseconds(since: start)) ms (0x3004 values seen: \(all))" }
            if flags & 0x10 != 0 { return "sent flag after \(milliseconds(since: start)) ms (0x3004 values seen: \(all))" }
            if info == descriptor { return "send bit cleared after \(milliseconds(since: start)) ms, no flag seen (0x3004 values seen: \(all))" }
            Thread.sleep(forTimeInterval: 0.002)
        }
        return "no completion in 950 ms"
    }

    /// Prints the receive buffer each time it changes, for one second.
    func listen() {
        let start = ContinuousClock.now
        var last: [UInt8] = []
        while milliseconds(since: start) < 1000 {
            if let info = read(0x3002, 1), let frame = read(0x3010, 4), info + frame != last {
                last = info + frame
                print("    +\(milliseconds(since: start)) ms: info \(hex(info)), buffer \(hex(frame))")
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
}

print("\n=== External displays ===")
var externals = 0
for node in services("DCPDPDeviceProxy") {
    defer { IOObjectRelease(node) }
    let values = properties(node)
    let location = values["Location"] as? String ?? "?"
    guard location != "Embedded" else { continue } // The built-in panel has no CEC.
    externals += 1
    let name = controller(path(node))
    print("\(name) (\(names[name] ?? "name not found"), \(location))")
    show(values, only: ["BranchIEEEOUI", "BranchDeviceID", "SinkIEEEOUI", "SinkDeviceID"])
    guard let device = create(kCFAllocatorDefault, node)?.takeRetainedValue() else {
        print("  no AUX endpoint")
        continue
    }
    let tunnel = Tunnel(device: device, readDPCD: readDPCD, writeDPCD: writeDPCD)
    let capability = tunnel.line("tunnel capability", 0x3000, 1)
    let control = tunnel.line("tunnel control", 0x3001, 1)
    let mask = tunnel.line("logical address mask", 0x300e, 2)
    _ = tunnel.line("receive info", 0x3002, 1)
    // The last frame macOS's own CEC traffic received. A first byte 0x0N is a frame from the TV (address 0).
    _ = tunnel.line("receive buffer", 0x3010, 4)
    _ = tunnel.line("transmit info", 0x3003, 1)
    _ = tunnel.line("flags", 0x3004, 1)
    guard let capability, let control, let mask else {
        print("  result: a read failed, so the tunnel state is unknown")
        continue
    }
    let claimed = (0..<16).filter { (UInt16(mask[0]) | UInt16(mask[1]) << 8) & (1 << $0) != 0 }
    let source = [4, 8, 11].first(where: claimed.contains)
    print("  tunnel capable: \(capability[0] & 1 != 0), enabled: \(control[0] & 1 != 0), addresses macOS claimed: \(claimed)")
    guard capability[0] & 1 != 0, control[0] & 1 != 0, let source else {
        print("  result: not ready for CEC (no frame would be sent)")
        continue
    }
    print("  result: ready, macOS holds playback address \(source)")
    guard ask else { continue }

    let header = UInt8(source << 4)
    let before = tunnel.read(0x3010, 4) ?? []
    print("  receive buffer before the questions: \(hex(before))")
    // The question whose answer is not already in the buffer goes first, so each answer shows as a change.
    let questions: [(String, UInt8)] = [("Give Device Power Status (0x8f), answer 0x90", 0x8f),
                                        ("Give Audio Status (0x71), answer 0x7a", 0x71)]
    for (label, opcode) in before.count > 1 && before[1] == 0x90 ? questions.reversed() : questions {
        print("  \(label): \(tunnel.send([header, opcode]))")
        tunnel.listen()
    }
}
if externals == 0 { print("none") }
