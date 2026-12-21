import Foundation
import CoreGraphics
@preconcurrency import ColorSync

struct ICCProfile: Identifiable, Equatable {
    let id: UUID
    let name: String
    let path: URL
    let colorSpaceType: String  // "RGB", "CMYK", "Gray", etc.
    let deviceClass: String

    /// Safe to assign as a display's ColorSync profile: only RGB monitor ("mntr") or working-space ("spac")
    /// profiles. Printer, scanner, CMYK and LUT profiles crash WindowServer building the display transform
    /// (Safe Mode to recover), so never offer them.
    var isDisplayProfile: Bool {
        colorSpaceType == "RGB" && (deviceClass == "mntr" || deviceClass == "spac")
    }

    init(name: String, path: URL, colorSpaceType: String, deviceClass: String) {
        self.id = UUID()
        self.name = name
        self.path = path
        self.colorSpaceType = colorSpaceType
        self.deviceClass = deviceClass
    }

    init?(url: URL) {
        guard let profile = ColorProfileService.makeProfile(from: url) else { return nil }
        self = profile
    }

    static func == (lhs: ICCProfile, rhs: ICCProfile) -> Bool {
        lhs.path == rhs.path
    }
}

final class ColorProfileService: @unchecked Sendable {
    static let shared = ColorProfileService()
    private init() {}

    // MARK: - Profile Enumeration

    /// Display-assignable ICC profiles for `displayUUID`, matching macOS's own Displays list: standard RGB
    /// profiles plus only this display's factory profile.
    func enumerateProfiles(for displayUUID: String) async -> [ICCProfile] {
        await Task.detached(priority: .userInitiated) {
            var profiles: [ICCProfile] = []
            let searchURLs: [URL] = [
                URL(fileURLWithPath: "/Library/ColorSync/Profiles"),
                URL(fileURLWithPath: "/System/Library/ColorSync/Profiles"),
                URL(fileURLWithPath: NSHomeDirectory())
                    .appendingPathComponent("Library/ColorSync/Profiles")
            ]

            var seenPaths = Set<URL>()
            let fm = FileManager.default

            for dir in searchURLs {
                guard let enumerator = fm.enumerator(
                    at: dir,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }

                while let url = enumerator.nextObject() as? URL {
                    guard !seenPaths.contains(url) else { continue }
                    let ext = url.pathExtension.lowercased()
                    guard ext == "icc" || ext == "icm" else { continue }
                    seenPaths.insert(url)
                    if let profile = Self.makeProfileImpl(from: url) {
                        profiles.append(profile)
                    }
                }
            }

            return profiles
                .filter { $0.isDisplayProfile }
                .filter { profile in
                    // A per-display factory profile (.../ColorSync/Profiles/Displays/) shows
                    // only for the display whose UUID is in its filename.
                    let path = profile.path.path
                    guard path.contains("/ColorSync/Profiles/Displays/") else { return true }
                    return path.range(of: displayUUID, options: .caseInsensitive) != nil
                }
                .sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
        }.value
    }

    static func makeProfile(from url: URL) -> ICCProfile? {
        makeProfileImpl(from: url)
    }

    private static func makeProfileImpl(from url: URL) -> ICCProfile? {
        let name: String
        let csType: String
        let deviceClass: String

        if let rawProfile = ColorSyncProfileCreateWithURL(url as CFURL, nil) {
            let profile = rawProfile.takeRetainedValue()
            if let rawDesc = ColorSyncProfileCopyDescriptionString(profile) {
                name = rawDesc.takeRetainedValue() as String
            } else {
                name = url.deletingPathExtension().lastPathComponent
            }
            let sigs = headerSignatures(from: profile)
            csType = friendlyColorSpace(sigs.colorSpace)
            deviceClass = sigs.deviceClass
        } else {
            name = url.deletingPathExtension().lastPathComponent
            csType = "RGB"
            deviceClass = ""  // unreadable header -> treated as non-display, filtered out
        }

        return ICCProfile(name: name, path: url, colorSpaceType: csType, deviceClass: deviceClass)
    }

    /// Reads the ICC header's device-class (bytes 12-15) and data-color-space (16-19) signatures, e.g.
    /// ("mntr", "RGB"); empty if the header is short or not printable ASCII.
    private static func headerSignatures(from profile: ColorSyncProfile) -> (deviceClass: String, colorSpace: String) {
        guard let rawData = ColorSyncProfileCopyHeader(profile) else { return ("", "") }
        let data = rawData.takeRetainedValue() as Data
        guard data.count >= 20 else { return ("", "") }
        func sig(_ range: Range<Int>) -> String {
            // 4CC fields come back host-endian, so on a little-endian Mac their bytes are
            // reversed ("rtnm" for "mntr"); reverse to recover the ASCII signature.
            let bytes = Array([UInt8](data[range]).reversed())
            guard bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }),
                  let str = String(bytes: bytes, encoding: .ascii) else { return "" }
            return str.trimmingCharacters(in: .whitespaces)
        }
        return (sig(12..<16), sig(16..<20))
    }

    private static func friendlyColorSpace(_ sig: String) -> String {
        // ICC data-color-space signatures are case-sensitive: Lab is "Lab", not "LAB".
        // Unknown spaces must NOT masquerade as "RGB", isDisplayProfile keys on it.
        switch sig {
        case "RGB":  return "RGB"
        case "CMYK": return "CMYK"
        case "GRAY": return "Gray"
        case "Lab":  return "Lab"
        case "XYZ":  return "XYZ"
        default:     return sig.isEmpty ? "Unknown" : sig
        }
    }

    // MARK: - Current Color Info

    func currentColorSpaceName(for displayID: CGDirectDisplayID) -> String {
        // CGColorSpace.name exists only for named system spaces; a display's
        // space is an unnamed ICC profile, so ask ColorSync for the profile
        // description (the name System Settings shows, e.g. "Color LCD").
        if let raw = ColorSyncProfileCreateWithDisplayID(displayID) {
            let profile = raw.takeRetainedValue()
            if let rawDesc = ColorSyncProfileCopyDescriptionString(profile) {
                let desc = rawDesc.takeRetainedValue() as String
                if !desc.isEmpty { return desc }
            }
        }
        let colorSpace = CGDisplayCopyColorSpace(displayID)
        guard let cfName = colorSpace.name else { return "Unknown" }
        return humanReadable(cfName as String)
    }

    private func humanReadable(_ name: String) -> String {
        if name == (CGColorSpace.displayP3 as String) { return "Display P3" }
        if name == (CGColorSpace.sRGB as String) { return "sRGB IEC61966-2.1" }
        if name == (CGColorSpace.adobeRGB1998 as String) { return "Adobe RGB (1998)" }
        if name == (CGColorSpace.genericRGBLinear as String) { return "Generic RGB Linear" }
        if name == (CGColorSpace.extendedSRGB as String) { return "Extended sRGB" }
        if name == (CGColorSpace.linearSRGB as String) { return "Linear sRGB" }
        if name == (CGColorSpace.extendedLinearSRGB as String) { return "Extended Linear sRGB" }
        if name == (CGColorSpace.genericGrayGamma2_2 as String) { return "Generic Gray Gamma 2.2" }
        if name.hasPrefix("kCGColorSpace") {
            return String(name.dropFirst("kCGColorSpace".count))
        }
        return name
    }

    // MARK: - Current Profile URL

    func currentProfileURL(for displayID: CGDirectDisplayID) -> URL? {
        guard let rawUUID = CGDisplayCreateUUIDFromDisplayID(displayID) else { return nil }
        let uuid = rawUUID.takeRetainedValue()

        guard let deviceClass = kColorSyncDisplayDeviceClass?.takeUnretainedValue(),
              let profileIDKey = kColorSyncDeviceDefaultProfileID?.takeUnretainedValue()
        else { return nil }

        guard let rawInfo = ColorSyncDeviceCopyDeviceInfo(deviceClass, uuid) else { return nil }
        let info = rawInfo.takeRetainedValue() as NSDictionary

        // Active mode key from FactoryProfiles[DeviceDefaultProfileID]: a String on some displays ("HDMI
        // HD"), a Number on others (the built-in registers mode 1), so keep it opaque.
        let factoryProfiles = info["FactoryProfiles"] as? NSDictionary
        guard let activeMode = factoryProfiles?[profileIDKey] else { return nil }

        if let customProfiles = info["CustomProfiles"] as? NSDictionary,
           let value = customProfiles[activeMode] {
            if let url = value as? NSURL { return url as URL }
            if let str = value as? String { return URL(string: str) }
        }

        if let modeDict = factoryProfiles?[activeMode] as? NSDictionary,
           let value = modeDict["DeviceProfileURL"] {
            if let url = value as? NSURL { return url as URL }
            if let str = value as? String { return URL(string: str) }
        }

        return nil
    }

    // MARK: - Profile Switching

    @discardableResult
    func setProfile(_ profile: ICCProfile, for displayID: CGDirectDisplayID) -> Bool {
        guard profile.isDisplayProfile else {
            return false
        }

        guard let rawUUID = CGDisplayCreateUUIDFromDisplayID(displayID) else { return false }
        let uuid = rawUUID.takeRetainedValue()

        // kColorSyncDisplayDeviceClass and kColorSyncDeviceDefaultProfileID are
        // Unmanaged<CFString>? in the current SDK; use takeUnretainedValue() to borrow them.
        guard let deviceClass = kColorSyncDisplayDeviceClass?.takeUnretainedValue(),
              let profileIDKey = kColorSyncDeviceDefaultProfileID?.takeUnretainedValue()
        else { return false }

        let profileInfo: NSDictionary = [profileIDKey: profile.path as NSURL]

        return ColorSyncDeviceSetCustomProfiles(
            deviceClass,
            uuid,
            profileInfo as CFDictionary
        )
    }
}
