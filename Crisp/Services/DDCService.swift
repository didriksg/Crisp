import Foundation
import CoreGraphics
import IOKit
import IOKit.i2c
import IOKit.graphics
import os.log

@_silgen_name("CGDisplayIOServicePort")
private func CGDisplayIOServicePort(_ display: CGDirectDisplayID) -> io_service_t

/// DDC/CI over I2C: IOAVService (Apple Silicon) or IOFramebuffer (Intel). Each display has its own
/// queue, so one blocked channel cannot stall another (docs/ddc-notes.md).
final class DDCService: @unchecked Sendable {
    static let shared = DDCService()

    static let brightnessVCP: UInt8 = 0x10
    static let volumeVCP: UInt8     = 0x62

    /// See docs/ddc-notes.md for log categories. Serials never appear in logs.
    private static let log = Logger(subsystem: "com.crisp.app", category: "ddc")
    /// Logged at notice above this (#72).
    private static let slowOpThresholdMs = 500.0

    private static func millisSince(_ start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    private static func hex(_ code: UInt8) -> String { String(format: "0x%02X", code) }
    private var lastPairingSummary = ""

    private let operationQueues = DDCOperationQueuePool()

    // MARK: - VCP Read Cache (5-second TTL)

    private struct VCPCacheEntry {
        let current: UInt16
        let max: UInt16
        let timestamp: Date
        var isExpired: Bool { Date().timeIntervalSince(timestamp) > 5.0 }
    }

    private var vcpCache: [CGDirectDisplayID: [UInt8: VCPCacheEntry]] = [:]
    private let cacheLock = NSLock()

    // MARK: - IOAVService Cache (ARM64 only)

#if arch(arm64)
    private struct AVChannel {
        let service: IOAVService
        let providerClass: String?
        var chipAddress: UInt32 { DDCServiceMatcher.chipAddress(providerClass: providerClass) }
    }

    private var avServiceCache: [CGDirectDisplayID: AVChannel] = [:]
    /// A recent "no channel" miss, so a wedged display is not re-probed on every op (#33). Under avServiceLock.
    private var noChannelSince: [CGDirectDisplayID: Date] = [:]
    private let noChannelRetryInterval: TimeInterval = 20
    private let avServiceLock = NSLock()
    private let avServiceBuildLock = NSLock()
    private var avServiceTopology: UInt64 = 0
#endif

    private init() {}

    /// Stable channel location, so callers can tell a renumber from a moved panel.
    func channelLocation(for displayID: CGDirectDisplayID) -> String? {
        guard let dictionary = _CoreDisplayCreateInfoDictionary?(displayID)?.takeRetainedValue()
                as NSDictionary? else { return nil }
        return dictionary[kIODisplayLocationKey] as? String
    }

    // MARK: - ARM64 IOAVService Path

#if arch(arm64)
    // MARK: - ARM64 IORegistry-based AVService matching

    /// See docs/ddc-notes.md (AVService pairing) for the matching order.
    private func buildAVServiceMapByProximity() -> (map: [CGDirectDisplayID: AVChannel], ordered: [AVChannel]) {
        let externalIDs = CGHelpers.onlineDisplays().filter { CGDisplayIsBuiltin($0) == 0 }
        guard !externalIDs.isEmpty else { return ([:], []) }

        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            root, kIOServicePlane,
            IOOptionBits(kIORegistryIterateRecursively),
            &iterator
        ) == KERN_SUCCESS else { return ([:], []) }
        defer { IOObjectRelease(iterator) }

        var ordered: [AVChannel] = []
        var identities: [DDCServiceMatcher.Identity?] = []
        var lastIdentity: DDCServiceMatcher.Identity? = nil

        var entry = IOIteratorNext(iterator)
        while entry != IO_OBJECT_NULL {
            if let da = IORegistryEntryCreateCFProperty(
                    entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0
               )?.takeRetainedValue() as? [String: Any],
               let pa = da["ProductAttributes"] as? [String: Any],
                let id = Self.displayIdentity(from: pa, location: ioRegistryPath(for: entry)) {
                lastIdentity = id
            }

            // Enumerate only; probing here can block for seconds on some monitors.
            if ioClassName(entry) == "DCPAVServiceProxy" {
                let location = IORegistryEntryCreateCFProperty(
                    entry, "Location" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? String
                if location == nil || location == "External",
                   let avService = IOAVServiceCreateWithService(kCFAllocatorDefault, entry)?.takeRetainedValue() {
                    ordered.append(AVChannel(service: avService, providerClass: parentProviderClass(of: entry)))
                    identities.append(lastIdentity)
                }
            }

            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }

        // Matching lives in `DDCServiceMatcher` (Crisp/Models).
        let displays: [(id: CGDirectDisplayID, identity: DDCServiceMatcher.Identity)] = externalIDs.map {
            (id: $0, identity: DDCServiceMatcher.Identity(
                vendor: CGDisplayVendorNumber($0),
                product: CGDisplayModelNumber($0),
                serial: CGDisplaySerialNumber($0),
                location: channelLocation(for: $0)))
        }
        let result = DDCServiceMatcher.match(services: identities, displays: displays)

        // Log each outcome once; a no-channel walk reruns every op.
        var lines: [(error: Bool, text: String)] = []
        for display in displays {
            let vendorProduct = String(format: "vendor 0x%04X product 0x%04X",
                                       display.identity.vendor, display.identity.product)
            if let index = result.byDisplayID[display.id] {
                let byIdentity = identities[index].map {
                    $0.vendor == display.identity.vendor && $0.product == display.identity.product
                } ?? false
                let channel = ordered[index]
                let route = "\(channel.providerClass ?? "no provider class"), address \(String(format: "0x%02X", channel.chipAddress))"
                lines.append((false, "pairing: display \(display.id) (\(vendorProduct)) -> channel \(index) of \(ordered.count) by \(byIdentity ? "identity" : "traversal order") (\(route))"))
            } else {
                lines.append((true, "pairing: display \(display.id) (\(vendorProduct)) -> no DDC channel (\(ordered.count) found)"))
            }
        }
        let summary = lines.map(\.text).joined(separator: "\n")
        let changed = avServiceLock.withLock { () -> Bool in
            defer { lastPairingSummary = summary }
            return summary != lastPairingSummary
        }
        if changed {
            for line in lines {
                if line.error {
                    Self.log.error("\(line.text, privacy: .public)")
                } else {
                    Self.log.notice("\(line.text, privacy: .public)")
                }
            }
        }

        return (result.byDisplayID.mapValues { ordered[$0] }, ordered)
    }

    private func parentProviderClass(of entry: io_service_t) -> String? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(parent) }
        return IORegistryEntryCreateCFProperty(
            parent, "EPICProviderClass" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? String
    }

    private func ioRegistryPath(for entry: io_service_t) -> String? {
        let path = UnsafeMutablePointer<CChar>.allocate(capacity: 1024)
        defer { path.deallocate() }
        guard IORegistryEntryGetPath(entry, kIOServicePlane, path) == KERN_SUCCESS else {
            return nil
        }
        return String(cString: path)
    }

    private func ioClassName(_ entry: io_service_t) -> String? {
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: 128)
        defer { buf.deallocate() }
        guard IOObjectGetClass(entry, buf) == KERN_SUCCESS else { return nil }
        return String(cString: buf)
    }

    /// Cache only, cheap enough for a view body. False until a read or write has looked the channel up.
    func hasKnownChannel(for displayID: CGDirectDisplayID) -> Bool {
        avServiceLock.withLock { avServiceCache[displayID] != nil }
    }

    private func findAVService(for displayID: CGDirectDisplayID) -> AVChannel? {
        if Self.isOff(displayID) { return nil }
        avServiceLock.lock()
        if let cached = avServiceCache[displayID] {
            avServiceLock.unlock()
            return cached
        }
        if let since = noChannelSince[displayID], Date().timeIntervalSince(since) < noChannelRetryInterval {
            avServiceLock.unlock()
            return nil
        }
        avServiceLock.unlock()

        avServiceBuildLock.lock()
        defer { avServiceBuildLock.unlock() }

        avServiceLock.lock()
        if let cached = avServiceCache[displayID] {
            avServiceLock.unlock()
            return cached
        }
        let topology = avServiceTopology
        avServiceLock.unlock()

        let (serviceMap, ordered) = buildAVServiceMapByProximity()

        guard !ordered.isEmpty else {
            avServiceLock.withLock { noChannelSince[displayID] = Date() }
            return nil
        }

        avServiceLock.lock()
        guard topology == avServiceTopology else {
            avServiceLock.unlock()
            return nil
        }
        for (extID, avService) in serviceMap {
            avServiceCache[extID] = avService
        }
        let result = avServiceCache[displayID]
        noChannelSince[displayID] = result == nil ? Date() : nil
        avServiceLock.unlock()

        return result
    }

    func invalidateAVServiceCache(for displayID: CGDirectDisplayID) {
        avServiceLock.lock()
        avServiceTopology &+= 1
        avServiceCache.removeValue(forKey: displayID)
        avServiceLock.unlock()
    }

    /// Each message goes out twice, 10 ms before each copy, as in MonitorControl, BetterDisplay and m1ddc:
    /// some monitors act only on the second (docs/ddc-notes.md, PR #245).
    private func arm64Send(_ channel: AVChannel, _ buf: inout [UInt8]) -> IOReturn {
        var ret = kIOReturnSuccess
        for _ in 0..<2 {
            Thread.sleep(forTimeInterval: 0.01)
            ret = IOAVServiceWriteI2C(channel.service, channel.chipAddress, 0x51, &buf, UInt32(buf.count))
            // A deaf channel can take seconds per call: a failed first copy ends it.
            guard ret == kIOReturnSuccess else { break }
        }
        return ret
    }

    /// Set VCP.
    private func arm64Write(displayID: CGDirectDisplayID, command: UInt8, value: UInt16) -> Bool {
        guard let channel = findAVService(for: displayID) else {
            Self.log.debug("write \(Self.hex(command), privacy: .public) display \(displayID, privacy: .public): no DDC channel")
            return false
        }

        let valueHigh = UInt8((value >> 8) & 0xFF)
        let valueLow  = UInt8(value & 0xFF)
        let payload: [UInt8] = [0x84, 0x03, command, valueHigh, valueLow]
        var buf = payload + [ddcChecksum(destAddress: 0x6E, bytes: [0x51] + payload)]
        let ret = arm64Send(channel, &buf)
        if ret != kIOReturnSuccess {
            Self.log.debug("write \(Self.hex(command), privacy: .public)=\(value, privacy: .public) display \(displayID, privacy: .public): I2C error \(String(format: "0x%08X", ret), privacy: .public)")
        }
        return ret == kIOReturnSuccess
    }

    /// Get VCP. Reply bytes 4-7 are [maxHigh, maxLow, curHigh, curLow].
    private func arm64Read(displayID: CGDirectDisplayID, command: UInt8) -> (current: UInt16, max: UInt16)? {
        guard let channel = findAVService(for: displayID) else {
            Self.log.debug("read \(Self.hex(command), privacy: .public) display \(displayID, privacy: .public): no DDC channel")
            return nil
        }
        func fail(_ reason: String) -> (current: UInt16, max: UInt16)? {
            Self.log.notice("read \(Self.hex(command), privacy: .public) display \(displayID, privacy: .public): \(reason, privacy: .public)")
            return nil
        }

        let requestPayload: [UInt8] = [0x82, 0x01, command]
        var requestBuf = requestPayload + [ddcChecksum(destAddress: 0x6E, bytes: [0x51] + requestPayload)]

        let writeRet = arm64Send(channel, &requestBuf)
        guard writeRet == kIOReturnSuccess else {
            return fail("request write I2C error \(String(format: "0x%08X", writeRet))")
        }

        Thread.sleep(forTimeInterval: 0.05)

        var replyBuf = [UInt8](repeating: 0, count: 11)
        let readRet = IOAVServiceReadI2C(channel.service, channel.chipAddress, 0x51, &replyBuf, UInt32(replyBuf.count))
        guard readRet == kIOReturnSuccess else {
            return fail("reply read I2C error \(String(format: "0x%08X", readRet))")
        }

        // Reply: [0x6E, len 0x88, 0x02, result, VCP echo, type, maxHi, maxLo, curHi, curLo, chk]

        // A monitor can ack the read yet return stale EDID bytes or a null frame: check the DDC/CI
        // signature and VCP echo before trusting bytes 6-9 (docs/ddc-notes.md).
        guard replyBuf[0] == 0x6E,      // source address
              replyBuf[2] == 0x02,      // Get VCP Feature Reply opcode
              replyBuf[3] == 0x00,      // result code: no error
              replyBuf[4] == command    // echo of the VCP code we asked for
        else {
            let head = replyBuf.prefix(6).map { String(format: "%02X", $0) }.joined(separator: " ")
            return fail("bad reply header [\(head)] (null frame, echo, or stale EDID bytes)")
        }

        // Header alone is weak: a wedged controller (docs/ddc-notes.md) can pass it with
        // garbage values. The checksum (0x50 seed over bytes 0-9) must match byte 10 too.
        guard ddcChecksum(destAddress: 0x50, bytes: Array(replyBuf[0...9])) == replyBuf[10] else {
            return fail("bad reply checksum")
        }

        let maxVal = (UInt16(replyBuf[6]) << 8) | UInt16(replyBuf[7])
        let curVal = (UInt16(replyBuf[8]) << 8) | UInt16(replyBuf[9])
        // Max 0 would make every write 0. Input select has no scale and some monitors report 0 for it.
        guard maxVal > 0 || command == DDCInputSource.vcp else {
            return fail("reply carries max 0")
        }
        Self.log.notice("read \(Self.hex(command), privacy: .public) display \(displayID, privacy: .public): ok \(curVal, privacy: .public)/\(maxVal, privacy: .public)")
        return (current: curVal, max: maxVal)
    }

    enum CapabilitiesChunk { case data([UInt8]), bad, noChannel }

    private func arm64CapabilitiesChunk(displayID: CGDirectDisplayID, offset: Int) -> CapabilitiesChunk {
        guard let channel = findAVService(for: displayID) else { return .noChannel }
        var request = DDCCapabilities.request(offset: offset)
        // One copy: doubled chunk requests stopped a monitor's DDC until a replug (PR #245).
        guard IOAVServiceWriteI2C(channel.service, channel.chipAddress, 0x51, &request, UInt32(request.count)) == kIOReturnSuccess else {
            return .bad
        }
        Thread.sleep(forTimeInterval: 0.05)
        var reply = [UInt8](repeating: 0, count: DDCCapabilities.replyLength)
        guard IOAVServiceReadI2C(channel.service, channel.chipAddress, 0x51, &reply, UInt32(reply.count)) == kIOReturnSuccess,
              let data = DDCCapabilities.data(fromReply: reply, offset: offset) else { return .bad }
        return .data(data)
    }
#endif

    // MARK: - Intel (x86_64) IOFramebuffer Path

    /// Shared with DisplayLuminanceService. Some monitors report these as negative Int bit-patterns.
    nonisolated static func displayIdentity(
        from productAttributes: [String: Any],
        location: String? = nil
    ) -> DDCServiceMatcher.Identity? {
        func u32(_ value: Any?) -> UInt32? {
            if let v = value as? UInt32 { return v }
            if let v = value as? Int { return UInt32(bitPattern: Int32(truncatingIfNeeded: v)) }
            if let v = value as? NSNumber { return v.uint32Value }
            return nil
        }
        guard let vendor = u32(productAttributes["LegacyManufacturerID"]),
              let product = u32(productAttributes["ProductID"]) else { return nil }
        return DDCServiceMatcher.Identity(vendor: vendor, product: product,
                                          serial: u32(productAttributes["SerialNumber"]) ?? 0,
                                          location: location)
    }

    /// Returns a retained io_service_t; the caller releases it.
    private func framebufferService(for displayID: CGDirectDisplayID) -> io_service_t? {
        if Self.isOff(displayID) { return nil }
        // Strategy 1: Use CGDisplayIOServicePort (deprecated but functional on macOS 15)
        let servicePort = CGDisplayIOServicePort(displayID)
        if servicePort != MACH_PORT_NULL && servicePort != 0 {
            var parent: io_service_t = 0
            if IORegistryEntryGetParentEntry(servicePort, kIOServicePlane, &parent) == KERN_SUCCESS, parent != 0 {
                return parent
            }
        }

        let vendor = CGDisplayVendorNumber(displayID)
        let model  = CGDisplayModelNumber(displayID)

        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IODisplayConnect"),
            &iter
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }

        var service = IOIteratorNext(iter)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iter) }

            guard let cfDict = IODisplayCreateInfoDictionary(
                service,
                IOOptionBits(kIODisplayOnlyPreferredName)
            )?.takeRetainedValue() as? NSDictionary else { continue }

            let sVendor: UInt32
            let sModel: UInt32
            if let v = cfDict["DisplayVendorID"] as? UInt32 { sVendor = v } else if let v = cfDict["DisplayVendorID"] as? Int {
                sVendor = UInt32(bitPattern: Int32(truncatingIfNeeded: v))
            } else { continue }

            if let m = cfDict["DisplayProductID"] as? UInt32 { sModel = m } else if let m = cfDict["DisplayProductID"] as? Int {
                sModel = UInt32(bitPattern: Int32(truncatingIfNeeded: m))
            } else { continue }

            guard sVendor == vendor && sModel == model else { continue }

            var parent: io_service_t = 0
            guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS,
                  parent != 0 else { continue }
            return parent
        }
        return nil
    }

    // MARK: - DDC Checksum

    private func ddcChecksum(destAddress: UInt8, bytes: [UInt8]) -> UInt8 {
        var cs: UInt8 = destAddress
        for b in bytes { cs ^= b }
        return cs
    }

    // MARK: - Synchronous DDC I/O (called on a per-display queue)

    private func writeSynchronous(displayID: CGDirectDisplayID, command: UInt8, value: UInt16) -> Bool {
        if Self.isOff(displayID) { return false }
        let start = DispatchTime.now()
        defer {
            let ms = Self.millisSince(start)
            if ms > Self.slowOpThresholdMs {
                Self.log.notice("slow write \(Self.hex(command), privacy: .public) display \(displayID, privacy: .public): \(Int(ms), privacy: .public) ms")
            }
        }
#if arch(arm64)
        return arm64Write(displayID: displayID, command: command, value: value)
#else
        return intelWriteSynchronous(displayID: displayID, command: command, value: value)
#endif
    }

    /// Past this many consecutive failed reads of one value, reads are quarantined; writes are not
    /// (docs/ddc-notes.md). Per VCP code, so the limit means the same number of rounds on a monitor with
    /// brightness only and on one with brightness, volume and input. A good read of any value clears all.
    private var readFailStreak: [CGDirectDisplayID: [UInt8: Int]] = [:]
    private let readStateLock = NSLock()
    private let readQuarantineThreshold = 6
    /// After expiry one fresh probe window opens, so a transient burst cannot kill reads for the session.
    private var readQuarantineUntil: [CGDirectDisplayID: Date] = [:]
    private let readQuarantineInterval: TimeInterval = 600
    /// An attempt this slow is a channel that does not ack at all (the I2C call gives up after about 6 s):
    /// quarantine at once, so a hold before an enable or disable waits for one attempt, not all of them.
    private static let deafAttemptMs = 3000.0
    /// Channels that stopped acking a write (an attempt over `deafAttemptMs`, #167): later writes fail at
    /// once, so brightness falls back to software after one slow write. Cleared on reconnect and by
    /// Brightness Control: Hardware.
    private var deafWrites: Set<CGDirectDisplayID> = []

    func clearDeafWrites(for displayID: CGDirectDisplayID) {
        readStateLock.withLock { _ = deafWrites.remove(displayID) }
    }

    func isDeafToWrites(_ displayID: CGDirectDisplayID) -> Bool {
        readStateLock.withLock { deafWrites.contains(displayID) }
    }

    private func readsQuarantined(_ displayID: CGDirectDisplayID) -> Bool {
        readStateLock.withLock { readQuarantineUntil[displayID].map { Date() < $0 } ?? false }
    }

    private func readSynchronous(
        displayID: CGDirectDisplayID,
        command: UInt8
    ) -> (current: UInt16, max: UInt16)? {
        if Self.isOff(displayID) { return nil }
        var quarantineExpired = false
        let quarantined = readStateLock.withLock { () -> Bool in
            guard let until = readQuarantineUntil[displayID] else { return false }
            guard Date() >= until else { return true }
            readQuarantineUntil.removeValue(forKey: displayID)
            readFailStreak[displayID] = nil
            quarantineExpired = true
            return false
        }
        guard !quarantined else { return nil }
        if quarantineExpired {
            Self.log.notice("display \(displayID, privacy: .public): read quarantine expired, probing again")
        }

        let start = DispatchTime.now()
#if arch(arm64)
        let result = arm64Read(displayID: displayID, command: command)
#else
        let result = intelReadSynchronous(displayID: displayID, command: command)
#endif
        let ms = Self.millisSince(start)
        if ms > Self.slowOpThresholdMs {
            Self.log.notice("slow read \(Self.hex(command), privacy: .public) display \(displayID, privacy: .public): \(Int(ms), privacy: .public) ms")
        }

        // An attempt this slow is a deaf channel: stop at once, the other attempts would wait as long.
        if result == nil, ms >= Self.deafAttemptMs {
            readStateLock.withLock {
                readQuarantineUntil[displayID] = Date().addingTimeInterval(readQuarantineInterval)
            }
            Self.log.notice("display \(displayID, privacy: .public): a read timed out, reads quarantined for \(Int(self.readQuarantineInterval), privacy: .public) s")
        }
        return result
    }

    /// One strike per read, whatever number of attempts it made. The attempts are 50 ms apart, so a strike per
    /// attempt let two reads in a monitor's first second after a wake use the whole allowance, and the hold
    /// then blocked the re-read 3 s later (docs/ddc-notes.md, "Reads right after a wake").
    private func noteRead(_ displayID: CGDirectDisplayID, command: UInt8, answered: Bool) {
        let quarantinedAt: Int? = readStateLock.withLock {
            guard !answered else { readFailStreak[displayID] = nil; return nil }
            guard readQuarantineUntil[displayID] == nil else { return nil }
            let streak = readFailStreak[displayID, default: [:]][command, default: 0] + 1
            readFailStreak[displayID, default: [:]][command] = streak
            guard streak >= readQuarantineThreshold else { return nil }
            readQuarantineUntil[displayID] = Date().addingTimeInterval(readQuarantineInterval)
            return streak
        }
        if let quarantinedAt {
            Self.log.notice("display \(displayID, privacy: .public): \(quarantinedAt, privacy: .public) consecutive failed reads of \(Self.hex(command), privacy: .public), reads quarantined for \(Int(self.readQuarantineInterval), privacy: .public) s")
        }
    }

    /// False for a display with no DDC channel (a virtual display): nothing is sent, so nothing counts.
    private func hasChannel(_ displayID: CGDirectDisplayID) -> Bool {
#if arch(arm64)
        return findAVService(for: displayID) != nil
#else
        return true
#endif
    }

    // MARK: - Intel Write/Read

    private func intelWriteSynchronous(displayID: CGDirectDisplayID, command: UInt8, value: UInt16) -> Bool {
        guard let fb = framebufferService(for: displayID) else {
            return false
        }
        defer { IOObjectRelease(fb) }

        // Try all I2C buses (DDC bus is not always bus 0)
        for busIndex: UInt32 in 0..<8 {
            var iface: io_service_t = 0
            guard IOFBCopyI2CInterfaceForBus(fb, busIndex, &iface) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iface) }

            var conn: IOI2CConnectRef?
            guard IOI2CInterfaceOpen(iface, IOOptionBits(0), &conn) == KERN_SUCCESS,
                  let conn = conn else { continue }
            defer { IOI2CInterfaceClose(conn, IOOptionBits(0)) }

            // Set VCP packet: [0x51, 0x84, 0x03, VCP, val_hi, val_lo, checksum]
            var buf: [UInt8] = [
                0x51,
                0x84,
                0x03,
                command,
                UInt8(value >> 8),
                UInt8(value & 0xFF)
            ]
            buf.append(ddcChecksum(destAddress: 0x6E, bytes: buf))
            let bufCount = buf.count

            let ok = buf.withUnsafeMutableBytes { raw -> Bool in
                guard let ptr = raw.baseAddress else { return false }
                var req = IOI2CRequest()
                req.commFlags           = 0
                req.sendAddress         = 0x6E
                req.sendTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
                req.sendSubAddress      = 0
                req.sendBuffer          = UInt(bitPattern: ptr)
                req.sendBytes           = UInt32(bufCount)
                req.replyTransactionType = IOOptionBits(kIOI2CNoTransactionType)
                req.replyBytes          = 0
                req.minReplyDelay       = 10_000_000 // 10ms
                let kr = IOI2CSendRequest(conn, IOOptionBits(0), &req)
                return kr == KERN_SUCCESS && req.result == KERN_SUCCESS
            }
            if ok {
                return true
            }
        }
        return false
    }

    private func intelReadSynchronous(displayID: CGDirectDisplayID, command: UInt8) -> (current: UInt16, max: UInt16)? {
        guard let fb = framebufferService(for: displayID) else { return nil }
        defer { IOObjectRelease(fb) }

        for busIndex: UInt32 in 0..<8 {
            var iface: io_service_t = 0
            guard IOFBCopyI2CInterfaceForBus(fb, busIndex, &iface) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iface) }

            var conn: IOI2CConnectRef?
            guard IOI2CInterfaceOpen(iface, IOOptionBits(0), &conn) == KERN_SUCCESS,
                  let conn = conn else { continue }
            defer { IOI2CInterfaceClose(conn, IOOptionBits(0)) }

            // Get VCP request: [0x51, 0x82, 0x01, VCP, checksum]
            var sendBuf: [UInt8] = [0x51, 0x82, 0x01, command]
            sendBuf.append(ddcChecksum(destAddress: 0x6E, bytes: sendBuf))

            var replyBuf = [UInt8](repeating: 0, count: 12)
            var result: (current: UInt16, max: UInt16)? = nil

            let sendCount  = sendBuf.count
            let replyCount = replyBuf.count

            sendBuf.withUnsafeMutableBytes { sendRaw in
                replyBuf.withUnsafeMutableBytes { replyRaw in
                    guard let sp = sendRaw.baseAddress,
                          let rp = replyRaw.baseAddress else { return }

                    var req = IOI2CRequest()
                    req.commFlags           = 0
                    req.sendAddress         = 0x6E
                    req.sendTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
                    req.sendSubAddress      = 0
                    req.sendBuffer          = UInt(bitPattern: sp)
                    req.sendBytes           = UInt32(sendCount)
                    req.replyAddress        = 0x6F
                    req.replyTransactionType = IOOptionBits(kIOI2CDDCciReplyTransactionType)
                    req.replySubAddress     = 0
                    req.replyBuffer         = UInt(bitPattern: rp)
                    req.replyBytes          = UInt32(replyCount)
                    req.minReplyDelay       = 50_000_000 // 50ms

                    guard IOI2CSendRequest(conn, IOOptionBits(0), &req) == KERN_SUCCESS,
                          req.result == KERN_SUCCESS else { return }

                    let rb = replyRaw.bindMemory(to: UInt8.self)
                    // Validate before trusting (see arm64Read): an ack is not a real reply.
                    guard rb[0] == 0x6E, rb[2] == 0x02, rb[3] == 0x00, rb[4] == command else { return }
                    guard self.ddcChecksum(destAddress: 0x50, bytes: Array(rb[0...9])) == rb[10] else { return }
                    let maxVal = (UInt16(rb[6]) << 8) | UInt16(rb[7])
                    let curVal = (UInt16(rb[8]) << 8) | UInt16(rb[9])
                    guard maxVal > 0 || command == DDCInputSource.vcp else { return }
                    result = (current: curVal, max: maxVal)
                }
            }
            if let r = result { return r }
        }
        return nil
    }

    // MARK: - Cache Cleanup

    func clearCache(for displayID: CGDirectDisplayID) {
        cacheLock.lock()
        vcpCache.removeValue(forKey: displayID)
        cacheLock.unlock()
        readStateLock.withLock {
            readFailStreak.removeValue(forKey: displayID)
            readQuarantineUntil.removeValue(forKey: displayID)
            deafWrites.remove(displayID)
        }
#if arch(arm64)
        invalidateAVServiceCache(for: displayID)
#endif
    }

    /// Flushes pairings and read quarantines so the next op re-matches by identity. Runs on any
    /// reconfiguration (docs/ddc-notes.md, failure classes).
    func invalidateAllChannelMappings() {
        Self.log.notice("display reconfiguration: channel map flushed, pairing re-runs on the next DDC op")
        readStateLock.withLock {
            readFailStreak.removeAll()
            readQuarantineUntil.removeAll()
            deafWrites.removeAll()
        }
#if arch(arm64)
        avServiceLock.lock()
        avServiceTopology &+= 1
        avServiceCache.removeAll()
        noChannelSince.removeAll()
        lastPairingSummary = ""
        avServiceLock.unlock()
#endif
    }

    /// Pauses every display's DDC queue until the closure is called (15 s cap). Required around a display
    /// enable or disable: WindowServer's enable waits behind an in-flight I2C transaction and freezes the Mac
    /// (docs/ddc-notes.md, the hold around enable and disable).
    func hold() async -> @Sendable () -> Void {
        let idle = DispatchSemaphore(value: 0)
        let release = operationQueues.hold(timeout: 15) { idle.signal() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                idle.wait()
                continuation.resume()
            }
        }
        return release
    }

    // MARK: - Input select (#196)

    /// Never cached: the input changes outside Crisp (OSD, the other computer).
    func readInput(displayID: CGDirectDisplayID) async -> UInt16? {
        cacheLock.withLock { vcpCache[displayID]?[DDCInputSource.vcp] = nil }
        return await withCheckedContinuation { continuation in
            readAsync(displayID: displayID, command: DDCInputSource.vcp) { result in
                continuation.resume(returning: result.map { DDCInputSource.current(fromReply: $0.current) })
            }
        }
    }

    func writeInput(displayID: CGDirectDisplayID, value: UInt16) async -> Bool {
        await withCheckedContinuation { continuation in
            writeAsync(displayID: displayID, command: DDCInputSource.vcp, value: value) { continuation.resume(returning: $0) }
        }
    }

    /// One chunk per queue turn so brightness and volume keep flowing. Some monitors fail most chunk replies
    /// (about 9 in 10 on the AOC Q27G3XMN), so a bad chunk is retried within a budget. nil when the budget runs
    /// out, with no channel, and on Intel (the input list falls back to the standard one).
    func readCapabilities(displayID: CGDirectDisplayID) async -> String? {
#if arch(arm64)
        var bytes: [UInt8] = []
        var bad = 0
        while bytes.count < 4096 {
            // A deaf channel would take about 6 s per chunk, up to 400 times.
            guard !readsQuarantined(displayID) else {
                Self.log.notice("capabilities display \(displayID, privacy: .public): reads quarantined, stopped at byte \(bytes.count, privacy: .public)")
                return nil
            }
            let offset = bytes.count
            let chunk = await withCheckedContinuation { continuation in
                operationQueues.queue(for: displayID).async {
                    let start = DispatchTime.now()
                    let chunk = self.arm64CapabilitiesChunk(displayID: displayID, offset: offset)
                    if case .bad = chunk, Self.millisSince(start) >= Self.deafAttemptMs {
                        self.readStateLock.withLock {
                            self.readQuarantineUntil[displayID] = Date().addingTimeInterval(self.readQuarantineInterval)
                        }
                        Self.log.notice("capabilities display \(displayID, privacy: .public): a chunk timed out, reads quarantined for \(Int(self.readQuarantineInterval), privacy: .public) s")
                    }
                    continuation.resume(returning: chunk)
                }
            }
            switch chunk {
            case .noChannel:
                return nil
            case .bad:
                bad += 1
                guard bad < 400 else {
                    Self.log.notice("capabilities display \(displayID, privacy: .public): gave up after \(bad, privacy: .public) bad replies at byte \(offset, privacy: .public)")
                    return nil
                }
            case .data(let data):
                guard !data.isEmpty else {
                    Self.log.notice("capabilities display \(displayID, privacy: .public): \(bytes.count, privacy: .public) bytes, \(bad, privacy: .public) bad replies")
                    return String(bytes: bytes.filter { $0 != 0 }, encoding: .isoLatin1)
                }
                bytes += data
            }
        }
        return String(bytes: bytes.filter { $0 != 0 }, encoding: .isoLatin1)
#else
        return nil
#endif
    }

    /// Looks past an old no-channel miss. Reads the registry only, so the monitor gets no traffic; on the
    /// display's queue, so it waits out a hold.
    func hasChannelAfterReconnect(displayID: CGDirectDisplayID) async -> Bool {
        await withCheckedContinuation { continuation in
            operationQueues.queue(for: displayID).async {
#if arch(arm64)
                self.avServiceLock.withLock { _ = self.noChannelSince.removeValue(forKey: displayID) }
#endif
                continuation.resume(returning: self.hasChannel(displayID))
            }
        }
    }
}

// MARK: - Public Async API (with retry)

// In an extension to keep the class body under swiftlint's type_body_length.
extension DDCService {
    /// Retries up to 3 times; clears the cached value for the code on success.
    func writeAsync(
        displayID: CGDirectDisplayID,
        command: UInt8,
        value: UInt16,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        // Async as every other answer: BrightnessService's pump calls this with its lock held, and its
        // completion takes that lock.
        if Self.isOff(displayID) {
            operationQueues.queue(for: displayID).async { completion?(false) }
            return
        }
        operationQueues.queue(for: displayID).async {
            if self.isDeafToWrites(displayID) {
                completion?(false)
                return
            }
            for attempt in 0..<3 {
                let start = DispatchTime.now()
                if self.writeSynchronous(displayID: displayID, command: command, value: value) {
                    self.cacheLock.lock()
                    self.vcpCache[displayID]?[command] = nil
                    self.cacheLock.unlock()
                    Self.log.debug("write \(Self.hex(command), privacy: .public)=\(value, privacy: .public) display \(displayID, privacy: .public): ok (attempt \(attempt + 1, privacy: .public))")
                    completion?(true)
                    return
                }
                if Self.millisSince(start) >= Self.deafAttemptMs {
                    self.markDeafAfterWrite(displayID)
                    completion?(false)
                    return
                }
                if attempt < 2 { Thread.sleep(forTimeInterval: 0.05) }
            }
            Self.log.error("write \(Self.hex(command), privacy: .public)=\(value, privacy: .public) display \(displayID, privacy: .public): failed all 3 attempts")
            completion?(false)
        }
    }

    /// A timed-out write means the channel does not ack: stop writes and reads, each would wait 6 s (docs/ddc-notes.md).
    private func markDeafAfterWrite(_ displayID: CGDirectDisplayID) {
        readStateLock.withLock {
            deafWrites.insert(displayID)
            readQuarantineUntil[displayID] = Date().addingTimeInterval(readQuarantineInterval)
        }
        Self.log.notice("display \(displayID, privacy: .public): a write timed out, DDC writes and reads stopped until reconnect or Brightness Control: Hardware")
    }

    /// Cached for 5 s.
    func readAsync(
        displayID: CGDirectDisplayID,
        command: UInt8,
        completion: @escaping @Sendable ((current: UInt16, max: UInt16)?) -> Void
    ) {
        if Self.isOff(displayID) { completion(nil); return }
        cacheLock.lock()
        if let entry = vcpCache[displayID]?[command], !entry.isExpired {
            cacheLock.unlock()
            completion((current: entry.current, max: entry.max))
            return
        }
        cacheLock.unlock()

        operationQueues.queue(for: displayID).async {
            guard self.hasChannel(displayID) else { completion(nil); return }
            for attempt in 0..<3 {
                if let r = self.readSynchronous(displayID: displayID, command: command) {
                    self.cacheLock.lock()
                    self.vcpCache[displayID, default: [:]][command] = VCPCacheEntry(
                        current: r.current, max: r.max, timestamp: Date()
                    )
                    self.cacheLock.unlock()
                    self.noteRead(displayID, command: command, answered: true)
                    completion(r)
                    return
                }
                if attempt < 2 { Thread.sleep(forTimeInterval: 0.05) }
            }
            self.noteRead(displayID, command: command, answered: false)
            Self.log.notice("read \(Self.hex(command), privacy: .public) display \(displayID, privacy: .public): no valid reply in 3 attempts")
            completion(nil)
        }
    }
}

// MARK: - Hardware Control switch (#346)

extension DDCService {
    /// Display UUIDs the user turned DDC off for: nothing is sent to them, also at launch and reconnect (#346).
    static let offKey = "crisp.ddcOffDisplayUUIDs"

    static func isOff(_ displayID: CGDirectDisplayID) -> Bool {
        guard let off = UserDefaults.standard.stringArray(forKey: offKey), !off.isEmpty,
              let uuid = CGHelpers.uuidString(for: displayID) else { return false }
        return off.contains(uuid)
    }

    /// Off: brightness goes to software and volume and input controls hide. On: the next reads probe again.
    @MainActor
    func setOff(_ off: Bool, for display: DisplayInfo) {
        var uuids = Set(UserDefaults.standard.stringArray(forKey: Self.offKey) ?? [])
        if off { uuids.insert(display.displayUUID) } else { uuids.remove(display.displayUUID) }
        UserDefaults.standard.set(uuids.sorted(), forKey: Self.offKey)
        display.ddcOff = off
        Self.log.notice("display \(display.displayID, privacy: .public): DDC turned \(off ? "off" : "on", privacy: .public) by the user")
        clearCache(for: display.displayID)
        BrightnessService.shared.ddcOffChanged(off, for: display)
        if off {
            VolumeService.shared.invalidate(for: display.displayID)
            display.volumeBackend = nil
        } else {
            VolumeService.shared.refreshVolume(for: display)
            Task { await InputSwitchService.shared.refreshInput(display) }
        }
    }
}
