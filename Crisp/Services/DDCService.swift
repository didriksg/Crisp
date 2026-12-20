import Foundation
import Combine
import CoreGraphics
import ColorSync
import IOKit
import IOKit.i2c
import IOKit.graphics
import os.log

@_silgen_name("CGDisplayIOServicePort")
private func CGDisplayIOServicePort(_ display: CGDirectDisplayID) -> io_service_t

private let coreDisplayCreateInfoDictionary:
    (@convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?)? = {
        guard let handle = dlopen(
            "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay",
            RTLD_LAZY
        ), let symbol = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary") else {
            return nil
        }
        return unsafeBitCast(
            symbol,
            to: (@convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?).self
        )
    }()

/// DDC/CI I2C communication service for external displays.
/// Supports two hardware paths:
///   - ARM64 (Apple Silicon): IOAVService via DCPAVServiceProxy
///   - x86_64 (Intel):        IOFramebuffer I2C via IOFBCopyI2CInterfaceForBus
/// Each display's I2C operations run on their own private background queue, so
/// one blocked channel cannot stall another (see docs/ddc-notes.md).
final class DDCService: ObservableObject, @unchecked Sendable {
    static let shared = DDCService()

    // VCP feature codes (DDC/CI standard)
    static let brightnessVCP: UInt8 = 0x10
    static let volumeVCP: UInt8     = 0x62

    /// See docs/ddc-notes.md for log categories. Serials never appear in logs.
    private static let log = Logger(subsystem: "com.crisp.app", category: "ddc")
    /// Logged at notice above this threshold (issue #72). See docs/ddc-notes.md.
    private static let slowOpThresholdMs = 500.0

    private static func millisSince(_ start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    private static func hex(_ code: UInt8) -> String { String(format: "0x%02X", code) }
    /// Last logged pairing outcome, guarded by avServiceLock; reset on the map flush.
    private var lastPairingSummary = ""
    static let powerVCP: UInt8      = 0xD6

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
    private var avServiceCache: [CGDirectDisplayID: IOAVService] = [:]
    /// Caches a recent "no channel" miss so a slow/wedged display isn't re-probed on every
    /// op (issue #33). See docs/ddc-notes.md (the hold around enable and disable).
    /// Under avServiceLock.
    private var noChannelSince: [CGDirectDisplayID: Date] = [:]
    private let noChannelRetryInterval: TimeInterval = 20
    private let avServiceLock = NSLock()
    private let avServiceBuildLock = NSLock()
    private var avServiceTopology: UInt64 = 0
    /// Ordered list of all external AVServices found during last enumeration.
    private var allExternalAVServices: [IOAVService] = []
#endif

    private init() {}

    /// Stable physical-channel location for a display, or nil if CoreDisplay reports none.
    /// Survives an ID reshuffle, so callers can tell a pure renumber from a moved panel.
    func channelLocation(for displayID: CGDirectDisplayID) -> String? {
        guard let dictionary = coreDisplayCreateInfoDictionary?(displayID)?.takeRetainedValue()
                as NSDictionary? else { return nil }
        return dictionary[kIODisplayLocationKey] as? String
    }

    // MARK: - ARM64 IOAVService Path

#if arch(arm64)
    // MARK: - ARM64 IORegistry-based AVService matching

    /// Mapping warning exposed to UI when more than one external display is connected
    /// and we fall back to traversal-order AVService assignment.
    @Published var mappingWarning: String? = nil

    /// Builds a display->AVService map by walking the IOService registry depth-first.
    /// See docs/ddc-notes.md (AVService pairing) for why and the matching order.
    /// Returns the map plus the external AVServices in traversal order.
    private func buildAVServiceMapByProximity() -> (map: [CGDirectDisplayID: IOAVService], ordered: [IOAVService]) {
        var displayCount: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &displayCount)
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetOnlineDisplayList(displayCount, &displayIDs, &displayCount)
        let externalIDs = (0..<Int(displayCount))
            .map { displayIDs[$0] }
            .filter { CGDisplayIsBuiltin($0) == 0 }
        guard !externalIDs.isEmpty else { return ([:], []) }

        // Depth-first walk of the entire IOService plane.
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            root, kIOServicePlane,
            IOOptionBits(kIORegistryIterateRecursively),
            &iterator
        ) == KERN_SUCCESS else { return ([:], []) }
        defer { IOObjectRelease(iterator) }

        var ordered: [IOAVService] = []
        var identities: [DDCServiceMatcher.Identity?] = []
        var lastIdentity: DDCServiceMatcher.Identity? = nil

        var entry = IOIteratorNext(iterator)
        while entry != IO_OBJECT_NULL {
            // Update the running identity whenever a framebuffer node exposes one.
            if let da = IORegistryEntryCreateCFProperty(
                    entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0
               )?.takeRetainedValue() as? [String: Any],
               let pa = da["ProductAttributes"] as? [String: Any],
                let id = Self.displayIdentity(from: pa, location: ioRegistryPath(for: entry)) {
                lastIdentity = id
            }

            // Enumerate channels only; probing here can block on some monitors for seconds.
            if ioClassName(entry) == "DCPAVServiceProxy" {
                let location = IORegistryEntryCreateCFProperty(
                    entry, "Location" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? String
                // Some drivers omit "Location"; still attempt those. Skip explicit non-External.
                if location == nil || location == "External",
                   let avService = IOAVServiceCreateWithService(kCFAllocatorDefault, entry)?.takeRetainedValue() {
                    ordered.append(avService)
                    identities.append(lastIdentity)
                }
            }

            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }

        // Matching itself lives in `DDCServiceMatcher` (Crisp/Models/DDCServiceMatcher.swift),
        // a pure, headless-testable function of the identities above and the CG display list.
        let displays: [(id: CGDirectDisplayID, identity: DDCServiceMatcher.Identity)] = externalIDs.map {
            (id: $0, identity: DDCServiceMatcher.Identity(
                vendor: CGDisplayVendorNumber($0),
                product: CGDisplayModelNumber($0),
                serial: CGDisplaySerialNumber($0),
                location: channelLocation(for: $0)))
        }
        let result = DDCServiceMatcher.match(services: identities, displays: displays)

        // Log each pairing outcome once; a no-channel walk reruns every op and would spam.
        var lines: [(error: Bool, text: String)] = []
        for display in displays {
            let vendorProduct = String(format: "vendor 0x%04X product 0x%04X",
                                       display.identity.vendor, display.identity.product)
            if let index = result.byDisplayID[display.id] {
                let byIdentity = identities[index].map {
                    $0.vendor == display.identity.vendor && $0.product == display.identity.product
                } ?? false
                lines.append((false, "pairing: display \(display.id) (\(vendorProduct)) -> channel \(index) of \(ordered.count) by \(byIdentity ? "identity" : "traversal order")"))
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

        var map: [CGDirectDisplayID: IOAVService] = [:]
        // Safe: each display ID is assigned exactly once, so Dictionary's iteration order
        // can't drop or overwrite an entry.
        for (displayID, serviceIndex) in result.byDisplayID {
            map[displayID] = ordered[serviceIndex]
        }

        // Warn only when the fallback had to guess among >1 indistinguishable displays.
        let warning = result.ambiguous
            ? "Multiple external displays: DDC identity matching failed; using traversal order"
            : nil
        DispatchQueue.main.async { self.mappingWarning = warning }

        return (map, ordered)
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

    /// Whether a DDC channel is known for the display, from the cache only: cheap enough
    /// for a view body. False until the first read or write has looked the channel up.
    func hasKnownChannel(for displayID: CGDirectDisplayID) -> Bool {
        avServiceLock.withLock { avServiceCache[displayID] != nil }
    }

    /// Finds and caches the IOAVService for a display; nil for built-ins or displays
    /// with no AV path. Matching strategy: see buildAVServiceMapByProximity.
    private func findAVService(for displayID: CGDirectDisplayID) -> IOAVService? {
        if Self.isOff(displayID) { return nil }
        // Fast path: return cached service if present, or a recent miss as nil.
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

        // Only one registry walk may publish a channel map at a time.
        avServiceBuildLock.lock()
        defer { avServiceBuildLock.unlock() }

        avServiceLock.lock()
        if let cached = avServiceCache[displayID] {
            avServiceLock.unlock()
            return cached
        }
        let topology = avServiceTopology
        avServiceLock.unlock()

        // Slow path: rebuild the channel map.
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
        allExternalAVServices = ordered
        for (extID, avService) in serviceMap {
            avServiceCache[extID] = avService
        }
        let result = avServiceCache[displayID]
        noChannelSince[displayID] = result == nil ? Date() : nil
        avServiceLock.unlock()

        return result
    }

    /// Invalidates the cached IOAVService for the given display (e.g. after display reconnect).
    func invalidateAVServiceCache(for displayID: CGDirectDisplayID) {
        avServiceLock.lock()
        avServiceTopology &+= 1
        avServiceCache.removeValue(forKey: displayID)
        avServiceLock.unlock()
    }

    /// Each message goes out twice, 10 ms before each copy, as in MonitorControl, BetterDisplay
    /// and m1ddc: some monitors act only on the second copy (docs/ddc-notes.md, PR #245).
    private func arm64Send(_ avService: IOAVService, _ buf: inout [UInt8]) -> IOReturn {
        var ret = kIOReturnSuccess
        for _ in 0..<2 {
            Thread.sleep(forTimeInterval: 0.01)
            ret = IOAVServiceWriteI2C(avService, 0x37, 0x51, &buf, UInt32(buf.count))
            // A deaf channel can take seconds per call, so a failed first copy ends it.
            guard ret == kIOReturnSuccess else { break }
        }
        return ret
    }

    /// ARM64 DDC write: Set VCP Feature over IOAVService.
    /// Payload: [0x84, 0x03, vcpCode, valueHigh, valueLow, checksum], checksum XORed
    /// from 0x50 (0x6E DDC dest ^ 0x51 sub-address) over the payload bytes.
    private func arm64Write(displayID: CGDirectDisplayID, command: UInt8, value: UInt16) -> Bool {
        guard let avService = findAVService(for: displayID) else {
            Self.log.debug("write \(Self.hex(command), privacy: .public) display \(displayID, privacy: .public): no DDC channel")
            return false
        }

        let valueHigh = UInt8((value >> 8) & 0xFF)
        let valueLow  = UInt8(value & 0xFF)
        var checksum  = UInt8(0x6E ^ 0x51)
        let payload: [UInt8] = [0x84, 0x03, command, valueHigh, valueLow]
        for b in payload { checksum ^= b }

        var buf: [UInt8] = payload + [checksum]
        let ret = arm64Send(avService, &buf)
        if ret != kIOReturnSuccess {
            Self.log.debug("write \(Self.hex(command), privacy: .public)=\(value, privacy: .public) display \(displayID, privacy: .public): I2C error \(String(format: "0x%08X", ret), privacy: .public)")
        }
        return ret == kIOReturnSuccess
    }

    /// ARM64 DDC read: send a Get VCP request then read the response via IOAVService.
    /// Request layout: [0x82, 0x01, vcpCode, checksum]
    /// Response bytes 4-7 carry: [maxHigh, maxLow, curHigh, curLow]
    private func arm64Read(displayID: CGDirectDisplayID, command: UInt8) -> (current: UInt16, max: UInt16)? {
        guard let avService = findAVService(for: displayID) else {
            Self.log.debug("read \(Self.hex(command), privacy: .public) display \(displayID, privacy: .public): no DDC channel")
            return nil
        }
        // Each failure gets its own log line (see docs/ddc-notes.md: unified log).
        func fail(_ reason: String) -> (current: UInt16, max: UInt16)? {
            Self.log.notice("read \(Self.hex(command), privacy: .public) display \(displayID, privacy: .public): \(reason, privacy: .public)")
            return nil
        }

        var requestChecksum = UInt8(0x6E ^ 0x51)
        let requestPayload: [UInt8] = [0x82, 0x01, command]
        for b in requestPayload { requestChecksum ^= b }
        var requestBuf: [UInt8] = requestPayload + [requestChecksum]

        let writeRet = arm64Send(avService, &requestBuf)
        guard writeRet == kIOReturnSuccess else {
            return fail("request write I2C error \(String(format: "0x%08X", writeRet))")
        }

        Thread.sleep(forTimeInterval: 0.05)

        var replyBuf = [UInt8](repeating: 0, count: 11)
        let readRet = IOAVServiceReadI2C(avService, 0x37, 0x51, &replyBuf, UInt32(replyBuf.count))
        guard readRet == kIOReturnSuccess else {
            return fail("reply read I2C error \(String(format: "0x%08X", readRet))")
        }

        // Reply: [source 0x6E, len 0x88, 0x02, result, VCP echo, type, maxHi, maxLo, curHi, curLo, chk]
        guard replyBuf.count >= 10 else { return nil }

        // A monitor can ack the I2C read yet return stale EDID bytes or a null frame
        // instead of a real reply; require the DDC/CI signature and VCP echo before
        // trusting bytes 6-9 (garbage there poisons the write scale; docs/ddc-notes.md).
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
        var expectedChecksum = UInt8(0x50)
        for i in 0...9 { expectedChecksum ^= replyBuf[i] }
        guard expectedChecksum == replyBuf[10] else {
            return fail("bad reply checksum")
        }

        let maxVal = (UInt16(replyBuf[6]) << 8) | UInt16(replyBuf[7])
        let curVal = (UInt16(replyBuf[8]) << 8) | UInt16(replyBuf[9])
        // A zero max is also invalid (would make every write 0); reject it. Input select
        // has no scale, and some monitors report max 0 for it.
        guard maxVal > 0 || command == DDCInputSource.vcp else {
            return fail("reply carries max 0")
        }
        Self.log.notice("read \(Self.hex(command), privacy: .public) display \(displayID, privacy: .public): ok \(curVal, privacy: .public)/\(maxVal, privacy: .public)")
        return (current: curVal, max: maxVal)
    }

    enum CapabilitiesChunk { case data([UInt8]), bad, noChannel }

    /// One chunk of the capabilities string (DDCCapabilities has the framing).
    private func arm64CapabilitiesChunk(displayID: CGDirectDisplayID, offset: Int) -> CapabilitiesChunk {
        guard let avService = findAVService(for: displayID) else { return .noChannel }
        var request = DDCCapabilities.request(offset: offset)
        // One copy: doubled chunk requests stopped a monitor's DDC until a replug (PR #245),
        // and a failed read only falls back to the standard input list.
        guard IOAVServiceWriteI2C(avService, 0x37, 0x51, &request, UInt32(request.count)) == kIOReturnSuccess else {
            return .bad
        }
        Thread.sleep(forTimeInterval: 0.05)
        var reply = [UInt8](repeating: 0, count: DDCCapabilities.replyLength)
        guard IOAVServiceReadI2C(avService, 0x37, 0x51, &reply, UInt32(reply.count)) == kIOReturnSuccess,
              let data = DDCCapabilities.data(fromReply: reply, offset: offset) else { return .bad }
        return .data(data)
    }
#endif

    // MARK: - Intel (x86_64) IOFramebuffer Path

    /// Extracts vendor/product/serial from a ProductAttributes dictionary (matches
    /// CGDisplayVendorNumber/ModelNumber/SerialNumber for the same display). Shared with
    /// DisplayLuminanceService so both parse identities the same way; some monitors
    /// report these as negative Int bit-patterns.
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

    /// Finds the IOFramebuffer service for a given external display.
    /// Returns a retained io_service_t, caller must IOObjectRelease.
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

        // Strategy 2: Fallback to vendor+model matching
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

            // Extract vendor and model IDs (may be stored as UInt32 or Int)
            let sVendor: UInt32
            let sModel: UInt32
            if let v = cfDict["DisplayVendorID"] as? UInt32 { sVendor = v } else if let v = cfDict["DisplayVendorID"] as? Int {
                sVendor = UInt32(bitPattern: Int32(truncatingIfNeeded: v))
            } else { continue }

            if let m = cfDict["DisplayProductID"] as? UInt32 { sModel = m } else if let m = cfDict["DisplayProductID"] as? Int {
                sModel = UInt32(bitPattern: Int32(truncatingIfNeeded: m))
            } else { continue }

            guard sVendor == vendor && sModel == model else { continue }

            // Walk up to parent IOFramebuffer
            var parent: io_service_t = 0
            guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS,
                  parent != 0 else { continue }
            return parent
        }
        return nil
    }

    // MARK: - DDC Checksum (Intel path)

    private func ddcChecksum(destAddress: UInt8, bytes: [UInt8]) -> UInt8 {
        var cs: UInt8 = destAddress
        for b in bytes { cs ^= b }
        return cs
    }

    // MARK: - Synchronous DDC I/O (called on a per-display queue)

    /// Synchronous DDC write (VCP Set). Returns true on success.
    /// On ARM64 uses the IOAVService path; on x86_64 uses the IOFramebuffer I2C path.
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
        if arm64Write(displayID: displayID, command: command, value: value) {
            return true
        }
        return false
#else
        return intelWriteSynchronous(displayID: displayID, command: command, value: value)
#endif
    }

    /// Past this many consecutive read failures, reads are quarantined (fail fast, no
    /// I2C traffic); writes are unaffected. See docs/ddc-notes.md for why.
    private var readFailStreak: [CGDirectDisplayID: Int] = [:]
    private let readStateLock = NSLock()
    private let readQuarantineThreshold = 6
    /// After expiry, one fresh probe window opens (streak resets); persistent failure
    /// re-quarantines, so a transient burst can't kill reads for the rest of the session.
    private var readQuarantineUntil: [CGDirectDisplayID: Date] = [:]
    private let readQuarantineInterval: TimeInterval = 600
    /// A failed attempt this slow is a channel that does not ack at all (the I2C call gives
    /// up after about 6 s), not a garbage reply, so it quarantines at once: the reads queued
    /// behind it fail fast, and a hold before an enable or disable waits for one attempt
    /// instead of all of them. See docs/ddc-notes.md (the hold around enable and disable).
    private static let deafAttemptMs = 3000.0
    /// Displays whose channel stopped acking a write (an attempt over `deafAttemptMs`,
    /// #167): every later write fails at once instead of holding the I2C engine for 6 s
    /// each, so brightness falls back to software in one slow write plus two fast ones.
    /// Cleared on reconnect (the flushes below) and by Brightness Control: Hardware.
    private var deafWrites: Set<CGDirectDisplayID> = []

    func clearDeafWrites(for displayID: CGDirectDisplayID) {
        readStateLock.withLock { _ = deafWrites.remove(displayID) }
    }

    private func readsQuarantined(_ displayID: CGDirectDisplayID) -> Bool {
        readStateLock.withLock { readQuarantineUntil[displayID].map { Date() < $0 } ?? false }
    }

    /// Synchronous DDC read (VCP Get). Returns (current, max) or nil on failure.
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
            readFailStreak[displayID] = 0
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

        var quarantinedAt: Int?
        readStateLock.withLock {
            if result == nil {
                var streak = readFailStreak[displayID, default: 0] + 1
                if ms >= Self.deafAttemptMs { streak = max(streak, readQuarantineThreshold) }
                readFailStreak[displayID] = streak
                if streak >= readQuarantineThreshold {
                    readQuarantineUntil[displayID] = Date().addingTimeInterval(readQuarantineInterval)
                    quarantinedAt = streak
                }
            } else {
                readFailStreak[displayID] = 0
            }
        }
        if let streak = quarantinedAt {
            let why = ms >= Self.deafAttemptMs ? "a read timed out" : "\(streak) consecutive read failures"
            Self.log.notice("display \(displayID, privacy: .public): \(why, privacy: .public), reads quarantined for \(Int(self.readQuarantineInterval), privacy: .public) s")
        }
        return result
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

            // Build DDC/CI Set VCP packet:
            // [0x51, 0x84, 0x03, VCP, val_hi, val_lo, checksum]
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

        // Try all I2C buses
        for busIndex: UInt32 in 0..<8 {
            var iface: io_service_t = 0
            guard IOFBCopyI2CInterfaceForBus(fb, busIndex, &iface) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iface) }

            var conn: IOI2CConnectRef?
            guard IOI2CInterfaceOpen(iface, IOOptionBits(0), &conn) == KERN_SUCCESS,
                  let conn = conn else { continue }
            defer { IOI2CInterfaceClose(conn, IOOptionBits(0)) }

            // Build DDC/CI Get VCP request:
            // [0x51, 0x82, 0x01, VCP, checksum]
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

                    // Reply: [0x6E, 0x88, 0x02, errCode, VCP echo, type, maxHi, maxLo, curHi, curLo, chk]
                    let rb = replyRaw.bindMemory(to: UInt8.self)
                    // Validate before trusting (see arm64Read): ack doesn't guarantee a real reply.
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

    /// Flushes every channel pairing and read quarantine so the next op re-walks and
    /// re-matches by identity. Called on any reconfiguration: see docs/ddc-notes.md
    /// (failure classes) for why a per-removed-ID cleanup isn't enough.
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
        allExternalAVServices.removeAll()
        lastPairingSummary = ""
        avServiceLock.unlock()
#endif
    }

    /// Pauses every display's DDC queue until the returned closure is called (15 s safety
    /// cap). Do not skip this around a display enable/disable: WindowServer's enable waits
    /// behind an in-flight I2C transaction and freezes the whole Mac with it. See
    /// docs/ddc-notes.md (the hold around enable and disable).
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

    /// The monitor's current input from a validated read, or nil. Never from the cache:
    /// the input changes outside Crisp (the monitor's OSD, the other computer).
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

    /// The capabilities string, one chunk per queue turn so brightness and volume keep
    /// flowing between chunks. Some monitors fail most chunk replies (about 9 in 10 on
    /// the AOC Q27G3XMN, docs/ddc-notes.md), so a bad chunk is asked again within a
    /// budget. nil when the budget runs out, when there is no channel, and on Intel,
    /// where the input list falls back to the standard one.
    func readCapabilities(displayID: CGDirectDisplayID) async -> String? {
#if arch(arm64)
        var bytes: [UInt8] = []
        var bad = 0
        while bytes.count < 4096 {
            // A deaf channel would otherwise take about 6 s per chunk, up to 400 times.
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

    /// The input write that switches a reconnected monitor back to this Mac. Its
    /// channel is back by the time the reconnect returns (docs/ddc-notes.md), so this
    /// only clears a no-channel miss from while it was away and writes once.
    func writeInputAfterReconnect(displayID: CGDirectDisplayID, value: UInt16) async -> Bool {
#if arch(arm64)
        avServiceLock.withLock { _ = noChannelSince.removeValue(forKey: displayID) }
#endif
        return await writeInput(displayID: displayID, value: value)
    }

    /// Reads a batch of common VCP codes asynchronously.
    /// Every requested code appears in the result dictionary:
    ///   - `.some(value)` means the code was read successfully (or served from cache)
    ///   - `.none` means the I2C read was attempted but failed
    func readBatchVCPCodes(displayID: CGDirectDisplayID) async -> [UInt8: UInt16?] {
        let codes: [UInt8] = [0x10, 0x12, 0x14, 0x16, 0x18, 0x1A, 0x60, 0x62, 0x87, 0xD6, 0xDC]

        // Check if we have a full fresh cache for all codes
        let cachedResult: [UInt8: UInt16?]? = cacheLock.withLock {
            guard let existingCache = vcpCache[displayID] else { return nil }
            let allCached = codes.allSatisfy { existingCache[$0].map { !$0.isExpired } ?? false }
            guard allCached else { return nil }
            return Dictionary(uniqueKeysWithValues: codes.map { code -> (UInt8, UInt16?) in
                guard let entry = existingCache[code] else { return (code, nil) }
                return (code, entry.current)
            })
        }
        if let cachedResult {
            return cachedResult
        }

        return await withCheckedContinuation { continuation in
            operationQueues.queue(for: displayID).async {
                var result: [UInt8: UInt16?] = [:]
                var cachedCodes = Set<UInt8>()

                // Seed result with any still-valid cached values
                self.cacheLock.lock()
                if let cache = self.vcpCache[displayID] {
                    for code in codes {
                        if let entry = cache[code], !entry.isExpired {
                            result[code] = entry.current
                            cachedCodes.insert(code)
                        }
                    }
                }
                self.cacheLock.unlock()

                for code in codes {
                    if cachedCodes.contains(code) { continue }
                    if let r = self.readSynchronous(displayID: displayID, command: code) {
                        result[code] = r.current
                        self.cacheLock.lock()
                        if self.vcpCache[displayID] == nil { self.vcpCache[displayID] = [:] }
                        self.vcpCache[displayID]![code] = VCPCacheEntry(
                            current: r.current, max: r.max, timestamp: Date()
                        )
                        self.cacheLock.unlock()
                        // No extra delay here, arm64Read already waits for the reply
                    } else {
                        result[code] = nil
                    }
                }
                continuation.resume(returning: result)
            }
        }
    }
}

// MARK: - Public Async API (with retry)

// In an extension to keep the class body under swiftlint's type_body_length.
extension DDCService {
    /// Asynchronously write a VCP value, retrying up to 3 times.
    /// Invalidates the cache for the written VCP code on success.
    func writeAsync(
        displayID: CGDirectDisplayID,
        command: UInt8,
        value: UInt16,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        if Self.isOff(displayID) { completion?(false); return }
        operationQueues.queue(for: displayID).async {
            if self.readStateLock.withLock({ self.deafWrites.contains(displayID) }) {
                completion?(false)
                return
            }
            for attempt in 0..<3 {
                let start = DispatchTime.now()
                if self.writeSynchronous(displayID: displayID, command: command, value: value) {
                    // Invalidate cached value so next read reflects the new setting.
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

    /// A write that timed out means the channel does not ack at all: stop writes, and
    /// reads too, since each would wait the same 6 s (docs/ddc-notes.md, deaf channel).
    private func markDeafAfterWrite(_ displayID: CGDirectDisplayID) {
        readStateLock.withLock {
            deafWrites.insert(displayID)
            readQuarantineUntil[displayID] = Date().addingTimeInterval(readQuarantineInterval)
        }
        Self.log.notice("display \(displayID, privacy: .public): a write timed out, DDC writes and reads stopped until reconnect or Brightness Control: Hardware")
    }

    /// Asynchronously read a VCP value.
    /// Returns a cached result if available and not expired (5-second TTL).
    func readAsync(
        displayID: CGDirectDisplayID,
        command: UInt8,
        completion: @escaping @Sendable ((current: UInt16, max: UInt16)?) -> Void
    ) {
        if Self.isOff(displayID) { completion(nil); return }
        // Fast path: return cached value if still fresh
        cacheLock.lock()
        if let entry = vcpCache[displayID]?[command], !entry.isExpired {
            cacheLock.unlock()
            completion((current: entry.current, max: entry.max))
            return
        }
        cacheLock.unlock()

        operationQueues.queue(for: displayID).async {
            for attempt in 0..<3 {
                if let r = self.readSynchronous(displayID: displayID, command: command) {
                    self.cacheLock.lock()
                    if self.vcpCache[displayID] == nil { self.vcpCache[displayID] = [:] }
                    self.vcpCache[displayID]![command] = VCPCacheEntry(
                        current: r.current, max: r.max, timestamp: Date()
                    )
                    self.cacheLock.unlock()
                    completion(r)
                    return
                }
                if attempt < 2 { Thread.sleep(forTimeInterval: 0.05) }
            }
            Self.log.notice("read \(Self.hex(command), privacy: .public) display \(displayID, privacy: .public): no valid reply in 3 attempts")
            completion(nil)
        }
    }
}

// MARK: - Hardware Control switch (#346)

extension DDCService {
    /// Display UUIDs the user turned DDC off for (Hardware Control on the display's page):
    /// Crisp sends them nothing, also at launch and reconnect, for a hub whose DDC path
    /// blanks or drops the display at a single request (#346).
    static let offKey = "crisp.ddcOffDisplayUUIDs"

    static func isOff(_ displayID: CGDirectDisplayID) -> Bool {
        guard let off = UserDefaults.standard.stringArray(forKey: offKey), !off.isEmpty,
              let cfUUID = CGDisplayCreateUUIDFromDisplayID(displayID),
              let uuid = CFUUIDCreateString(nil, cfUUID.takeRetainedValue()) as String? else { return false }
        return off.contains(uuid)
    }

    /// Turns DDC off or back on for one display. Off: brightness goes to software and the
    /// volume and input controls hide. On: the next reads probe the display again.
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
            display.volumeSupported = false
        } else {
            VolumeService.shared.refreshVolume(for: display)
            Task { await InputSwitchService.shared.refreshInput(display) }
        }
    }
}
