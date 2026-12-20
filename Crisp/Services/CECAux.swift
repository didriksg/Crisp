import Foundation
import IOKit

#if arch(arm64)
/// Match the display and the AUX endpoint by the same controller that ties
/// the HDMI audio output to a screen. Never guess from enumeration order.
final class CECAux: CECVolume.Registers {
    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias Read = @convention(c) (CFTypeRef, UInt32, UnsafeMutableRawPointer, UInt32) -> Int32
    private typealias Write = @convention(c) (CFTypeRef, UInt32, UnsafeRawPointer, UInt32) -> Int32
    private let device: CFTypeRef
    private struct API: Sendable {
        let create: Create
        let get: Read
        let put: Write

        init?() {
            guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
                  let make = dlsym(handle, "IODPDeviceCreateWithService"),
                  let read = dlsym(handle, "IODPDeviceReadDPCD"),
                  let write = dlsym(handle, "IODPDeviceWriteDPCD") else { return nil }
            create = unsafeBitCast(make, to: Create.self)
            get = unsafeBitCast(read, to: Read.self)
            put = unsafeBitCast(write, to: Write.self)
        }
    }
    private static let functions = API()
    private let api: API

    init(controller: String) throws {
        guard let api = Self.functions else { throw CECVolume.Failure.unavailable }
        self.api = api
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPDPDeviceProxy"), &iterator) == 0
        else { throw CECVolume.Failure.unavailable }
        defer { IOObjectRelease(iterator) }
        var match: CFTypeRef?
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            var path = [CChar](repeating: 0, count: 512)
            guard IORegistryEntryGetPath(entry, kIOServicePlane, &path) == KERN_SUCCESS,
                  let name = String(bytes: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8),
                  VolumeKeyRouting.displayController(inRegistryPath: name) == controller else { continue }
            guard match == nil else { throw CECVolume.Failure.unavailable }
            guard let device = api.create(kCFAllocatorDefault, entry) else { throw CECVolume.Failure.unavailable }
            match = device.takeRetainedValue()
        }
        guard let match else { throw CECVolume.Failure.unavailable }
        device = match
    }

    func read(_ address: UInt32, count: Int) throws -> [UInt8] {
        var data = [UInt8](repeating: 0, count: count)
        guard api.get(device, address, &data, UInt32(count)) == 0 else { throw CECVolume.Failure.unavailable }
        return data
    }

    func write(_ address: UInt32, bytes: [UInt8]) throws {
        guard (address == 0x3020 && (2...3).contains(bytes.count)) ||
              ((address == 0x3003 || address == 0x3004) && bytes.count == 1),
              api.put(device, address, bytes, UInt32(bytes.count)) == 0 else { throw CECVolume.Failure.transmission }
    }
}
#endif
