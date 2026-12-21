import Foundation
import CoreGraphics

struct DisplayMode: Identifiable, Equatable {
    let id: Int32
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let isHiDPI: Bool
    let isNative: Bool
    /// The variable-refresh member of a duplicate pair (VariableRefreshModes); shown as
    /// "Variable (up to NHz)" like System Settings.
    var isVariableRefresh: Bool = false
    var ioDisplayModeID: Int32 { id }

    // MARK: - Display strings

    var resolutionString: String {
        "\(width)×\(height)"
    }

    var refreshRateString: String {
        RefreshRateFormat.label(refreshRate)
    }

    // MARK: - Enumeration helpers

    private static func nativePixelWidth(from rawModes: [CGDisplayMode]) -> Int {
        rawModes.filter { $0.pixelWidth == $0.width }.map { $0.pixelWidth }.max()
            ?? rawModes.map { $0.pixelWidth }.max() ?? 0
    }

    static func availableModes(for displayID: CGDirectDisplayID) -> [DisplayMode] {
        let options: CFDictionary = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        guard let rawModes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode],
              !rawModes.isEmpty else {
            return []
        }

        let maxPixelWidth = nativePixelWidth(from: rawModes)
        let variableIDs = variableModeIDs(for: displayID)

        var seen = Set<Int32>()
        var modes: [DisplayMode] = rawModes.compactMap { mode -> DisplayMode? in
            let modeID = mode.ioDisplayModeID
            guard seen.insert(modeID).inserted else { return nil }
            guard mode.isUsableForDesktopGUI() else { return nil }

            let w = mode.width
            let h = mode.height
            let pw = mode.pixelWidth
            let ph = mode.pixelHeight
            let refresh = mode.refreshRate

            return DisplayMode(
                id: modeID,
                width: w,
                height: h,
                pixelWidth: pw,
                pixelHeight: ph,
                refreshRate: refresh,
                isHiDPI: pw > w,
                isNative: pw >= maxPixelWidth,
                isVariableRefresh: variableIDs.contains(modeID)
            )
        }

        // Merge in every GPU-scaled HiDPI mode CG hides (cgsHiddenHiDPIModes): CGS carries these
        // with no override, as BetterDisplay applies them.
        let knownIDs = Set(modes.map { $0.id })
        let nativeAR = DisplayModeGeometry.nativeAspect(from: rawModes.map {
            DisplayModeGeometry(width: $0.width, height: $0.height,
                                pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight)
        })
        modes += cgsHiddenHiDPIModes(for: displayID, excludingIDs: knownIDs,
                                     maxPixelWidth: maxPixelWidth, nativeAspect: nativeAR,
                                     variableIDs: variableIDs)

        return modes.sorted { lhs, rhs in
            if lhs.width != rhs.width { return lhs.width > rhs.width }
            if lhs.height != rhs.height { return lhs.height > rhs.height }
            if lhs.refreshRate != rhs.refreshRate { return lhs.refreshRate > rhs.refreshRate }
            if lhs.isVariableRefresh != rhs.isVariableRefresh { return lhs.isVariableRefresh }
            if lhs.isHiDPI != rhs.isHiDPI { return lhs.isHiDPI }
            return false
        }
    }

    /// WindowServer's own per-mode VRR answer (the one System Settings shows). Through dlsym: a
    /// private SkyLight call, absent on some macOS versions.
    private static let isDisplayModeVRR: (@convention(c) (CGDirectDisplayID, Int32) -> Bool)? = {
        guard let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let sym = dlsym(skyLight, "SLSIsDisplayModeVRR") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) (CGDirectDisplayID, Int32) -> Bool).self)
    }()

    private static func variableModeIDs(for displayID: CGDirectDisplayID) -> Set<Int32> {
        let isVRR = isDisplayModeVRR.map { call in { (id: Int32) in call(displayID, id) } }
        return VariableRefreshModes.variableModeIDs(from: cgsModeRecords(for: displayID), isVRR: isVRR)
    }

    private static func cgsModeRecords(for displayID: CGDirectDisplayID) -> [VRRModeRecord] {
        var count: Int32 = 0
        guard CGSGetNumberOfDisplayModes(displayID, &count) == .success, count > 0 else { return [] }
        let length = Int32(MemoryLayout<CGSDisplayModeDescription>.size)
        var out: [VRRModeRecord] = []
        for i in 0..<count {
            var d = CGSDisplayModeDescription()
            guard CGSGetDisplayModeDescriptionOfLength(displayID, i, &d, length) == .success else { continue }
            out.append(VRRModeRecord(id: Int32(bitPattern: d.modeNumber),
                                     width: Int(d.width), height: Int(d.height),
                                     freq: Int(d.freq), density: d.density, flags: d.flags))
        }
        return out
    }

    /// GPU-scaled HiDPI modes CG omits; the private CGS list carries them with no override plist.
    /// Same id space as CG, so ResolutionService applies them via CGSConfigureDisplayMode: no
    /// override write, reconnect or blank.
    private static func cgsHiddenHiDPIModes(for displayID: CGDirectDisplayID,
                                            excludingIDs known: Set<Int32>,
                                            maxPixelWidth: Int,
                                            nativeAspect: Double,
                                            variableIDs: Set<Int32>) -> [DisplayMode] {
        var count: Int32 = 0
        guard CGSGetNumberOfDisplayModes(displayID, &count) == .success, count > 0 else { return [] }
        let length = Int32(MemoryLayout<CGSDisplayModeDescription>.size)

        var out: [DisplayMode] = []
        for i in 0..<count {
            var d = CGSDisplayModeDescription()
            guard CGSGetDisplayModeDescriptionOfLength(displayID, i, &d, length) == .success else { continue }
            if d.flags & 0x40000000 != 0 { continue }   // macOS-unusable (isUsableForDesktopGUI == false)
            guard d.density >= 1.5 else { continue }      // HiDPI (2x backing) only
            let id = Int32(bitPattern: d.modeNumber)
            if known.contains(id) { continue }            // already surfaced by CG
            let w = Int(d.width), h = Int(d.height)
            // Panel aspect only: CGS also lists off-aspect HiDPI modes (4:3 on 16:9) that render
            // pillar-boxed; drop them, like the built-in notch filter.
            if nativeAspect > 0, abs(Double(w) / Double(h) - nativeAspect) / nativeAspect >= 0.02 { continue }
            let pw = Int((Float(d.width) * d.density).rounded())
            let ph = Int((Float(d.height) * d.density).rounded())
            out.append(DisplayMode(id: id, width: w, height: h,
                                   pixelWidth: pw, pixelHeight: ph,
                                   refreshRate: Double(d.freq),
                                   isHiDPI: pw > w, isNative: pw >= maxPixelWidth,
                                   isVariableRefresh: variableIDs.contains(id)))
        }
        return out
    }

    static func currentMode(for displayID: CGDirectDisplayID) -> DisplayMode? {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else { return nil }

        let options: CFDictionary = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let allModes = (CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode]) ?? []
        let maxPixelWidth = nativePixelWidth(from: allModes)

        let w = mode.width
        let h = mode.height
        let pw = mode.pixelWidth
        let ph = mode.pixelHeight
        let refresh = mode.refreshRate
        let modeID = mode.ioDisplayModeID
        let variableIDs = variableModeIDs(for: displayID)

        return DisplayMode(
            id: modeID,
            width: w,
            height: h,
            pixelWidth: pw,
            pixelHeight: ph,
            refreshRate: refresh,
            isHiDPI: pw > w,
            isNative: pw >= maxPixelWidth,
            isVariableRefresh: variableIDs.contains(modeID)
        )
    }
}
