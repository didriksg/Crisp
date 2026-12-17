import Foundation
import CoreGraphics
import CoreAudio
import AudioToolbox
import IOKit
import AppKit
import os.log

/// DDC/CI speaker volume (VCP 0x62) for external monitors (issue #23):
/// support probing, a coalesced writer, mute, and default-audio-output
/// matching for the volume keys. Mute is modeled as "volume 0 + remembered
/// previous level", which works on every monitor that answers 0x62.
/// ponytail: real VCP 0x8D mute is the upgrade if monitors misbehave on 0.
@MainActor
final class VolumeService: ObservableObject {
    static let shared = VolumeService()
    private init() {}

    private static let log = Logger(subsystem: "com.crisp.app", category: "volume")

    /// DDC max volume per display (usually 100), from the probe read through
    /// DDCVolumeMax.
    private var ddcMax: [CGDirectDisplayID: UInt16] = [:]
    /// Volume to restore on unmute, captured when toggleMute drops to zero.
    private var preMuteVolume: [CGDirectDisplayID: Double] = [:]

    /// UUIDs of displays that have ever answered a 0x62 read. VCP support is a
    /// hardware fact, so remember it: a flaky launch-time probe (the
    /// wedged-read AOC) can miss, and without the memory the feature vanishes.
    private let capableKey = "crisp.volumeCapableDisplays"
    private lazy var rememberedCapable: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: capableKey) ?? [])

    private func rememberCapable(_ uuid: String) {
        guard rememberedCapable.insert(uuid).inserted else { return }
        UserDefaults.standard.set(Array(rememberedCapable), forKey: capableKey)
    }

    /// UUIDs the user forced volume-capable (issue #57): some monitors accept
    /// 0x62 writes but never answer a 0x62 read, so the probe can't prove
    /// support. Forced displays run write-only at the assumed max of 100.
    private let forcedKey = "crisp.volumeForcedDisplays"
    private var forcedCapable: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "crisp.volumeForcedDisplays") ?? [])

    /// UUIDs the user turned volume off for, though the monitor answers 0x62:
    /// some stop answering DDC after repeated Set VCP writes (two Alienwares,
    /// #245), which also takes their input switching until a replug.
    private let disabledKey = "crisp.volumeDisabledDisplays"
    private var disabled: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "crisp.volumeDisabledDisplays") ?? [])

    /// The card's Volume Control switch. On for a monitor that never answered
    /// the probe forces write-only volume (#57); off stops every volume read
    /// and write to the monitor, and the volume keys pass through.
    func setEnabled(_ on: Bool, for display: DisplayInfo) {
        let uuid = display.displayUUID
        if on {
            disabled.remove(uuid)
            if !rememberedCapable.contains(uuid) { forcedCapable.insert(uuid) }
        } else {
            disabled.insert(uuid)
            forcedCapable.remove(uuid)
            pending.removeValue(forKey: display.displayID)
        }
        UserDefaults.standard.set(Array(forcedCapable), forKey: forcedKey)
        UserDefaults.standard.set(Array(disabled), forKey: disabledKey)
        display.volumeSupported = on
        if on { refreshVolume(for: display) }
    }

    /// Drop per-display state for a disconnected display so a reused
    /// displayID cannot inherit it. rememberedCapable stays: it is UUID-keyed
    /// and deliberately permanent.
    func invalidate(for displayID: CGDirectDisplayID) {
        ddcMax.removeValue(forKey: displayID)
        preMuteVolume.removeValue(forKey: displayID)
    }

    // MARK: - Probe

    /// Reads VCP 0x62 once: success marks the display volume-capable and
    /// adopts the monitor's level, failure leaves the feature hidden. Safe to
    /// re-run on every refresh; a monitor answering late heals next pass.
    func refreshVolume(for display: DisplayInfo) {
        guard !display.isBuiltin, !display.ddcOff, !disabled.contains(display.displayUUID) else { return }
        // Seed from memory (or the user's force override) so a failed probe
        // can't hide the feature; the read below still adopts the monitor's
        // current level whenever it works.
        if rememberedCapable.contains(display.displayUUID) || forcedCapable.contains(display.displayUUID) {
            display.volumeSupported = true
        }
        let id = display.displayID
        let uuid = display.displayUUID
        DDCService.shared.readAsync(displayID: id, command: DDCService.volumeVCP) { result in
            Task { @MainActor in
                guard let result else {
                    // Only while the feature is hidden: a remembered or forced
                    // display failing a probe is the DDC layer's line to log.
                    if !display.volumeSupported {
                        Self.log.notice("\(display.name, privacy: .public): volume probe (VCP 0x62) got no valid reply, slider hidden; the Volume Control toggle forces write-only")
                    }
                    return
                }
                let volumeMax = DDCVolumeMax.from(result.max)
                if !self.rememberedCapable.contains(uuid) {
                    Self.log.notice("\(display.name, privacy: .public): volume probe ok \(result.current, privacy: .public)/\(volumeMax, privacy: .public), slider shown")
                }
                self.ddcMax[id] = volumeMax
                display.volumeSupported = true
                self.rememberCapable(uuid)
                // Adopt the hardware level only while our writer is idle, so a
                // stale cached read never fights an in-flight drag.
                if self.pending[id] == nil, !self.pumpActive.contains(id) {
                    display.volume = Double(result.current) / Double(volumeMax) * 100.0
                }
            }
        }
    }

    // MARK: - Set (coalesced)

    /// Latest pending percent per display; only one DDC write in flight each.
    private var pending: [CGDirectDisplayID: Double] = [:]
    private var pumpActive: Set<CGDirectDisplayID> = []

    /// Sets speaker volume (0–100). Coalesced like the brightness writer:
    /// latest value wins, writes paced to the MCCS ~50ms spacing so slider
    /// drags don't flood the I2C bus that brightness shares.
    func setVolume(_ percent: Double, for display: DisplayInfo) {
        let clamped = max(0.0, min(100.0, percent))
        display.volume = clamped
        pending[display.displayID] = clamped
        pump(for: display.displayID)
    }

    /// Mute key behavior: at zero, restore the remembered pre-mute level (or
    /// 25 if there is none); otherwise remember the level and drop to zero.
    func toggleMute(for display: DisplayInfo) {
        if display.volume <= 0 {
            setVolume(preMuteVolume[display.displayID] ?? 25, for: display)
        } else {
            preMuteVolume[display.displayID] = display.volume
            setVolume(0, for: display)
        }
    }

    private func pump(for id: CGDirectDisplayID) {
        guard !pumpActive.contains(id), let percent = pending.removeValue(forKey: id) else { return }
        pumpActive.insert(id)
        let raw = UInt16((percent / 100.0 * Double(ddcMax[id] ?? 100)).rounded())
        DDCService.shared.writeAsync(displayID: id, command: DDCService.volumeVCP, value: raw) { _ in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 50_000_000)  // MCCS write spacing
                self.pumpActive.remove(id)
                self.pump(for: id)
            }
        }
    }

    // MARK: - Volume-key routing

    /// The displays the volume keys drive, or empty to pass them through (#276).
    func volumeKeyTargets(in displays: [DisplayInfo]) -> [DisplayInfo] {
        let candidates = displays.filter { !$0.isBuiltin && $0.volumeSupported }
        guard !candidates.isEmpty else { return [] }

        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != 0 else { return [] }

        let transport = audioTransportType(deviceID)
        let output = VolumeKeyRouting.Output(
            displayUUID: audioDeviceUID(deviceID).flatMap { cachedDisplayUUID(owningAudioDeviceUID: $0, among: candidates) },
            name: audioDeviceName(deviceID),
            isDisplayAudio: transport == kAudioDeviceTransportTypeHDMI
                || transport == kAudioDeviceTransportTypeDisplayPort,
            hasSystemVolume: hasSystemVolume(deviceID)
        )
        let settings = SettingsService.shared
        let picked = VolumeKeyRouting.targets(
            output: output,
            candidates: candidates.map { .init(name: $0.name, uuid: $0.displayUUID) },
            target: settings.volumeKeyTarget,
            selectedUUIDs: settings.volumeKeySelectedDisplayUUIDs
        )
        return picked.map { candidates[$0] }
    }

    /// The IORegistry ties already looked up, by audio device UID and candidates. The keys
    /// ask on every press, and the walk only changes with the displays.
    private var audioOutputTies: [String: String?] = [:]

    /// Drops the cached ties; DisplayManager calls it on every display change.
    func forgetAudioOutputTies() {
        audioOutputTies.removeAll()
    }

    private func cachedDisplayUUID(owningAudioDeviceUID uid: String, among candidates: [DisplayInfo]) -> String? {
        let key = ([uid] + candidates.map(\.displayUUID)).joined(separator: "|")
        if let tie = audioOutputTies[key] { return tie }
        let tie = displayUUID(owningAudioDeviceUID: uid, among: candidates)
        audioOutputTies[key] = tie
        return tie
    }

    /// The candidate whose DisplayPort/HDMI audio device has this UID, or nil to
    /// leave it to the names. See docs/ddc-notes.md (volume keys and the audio output).
    private func displayUUID(owningAudioDeviceUID uid: String, among candidates: [DisplayInfo]) -> String? {
        #if arch(arm64)
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("DCPAVAudioDriver"), &iterator
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var controller: String?
        var entry = IOIteratorNext(iterator)
        while entry != IO_OBJECT_NULL {
            let deviceUID = IORegistryEntryCreateCFProperty(
                entry, "device UID" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? String
            if deviceUID == uid, controller == nil {
                var path = [CChar](repeating: 0, count: 512)
                if IORegistryEntryGetPath(entry, kIOServicePlane, &path) == KERN_SUCCESS {
                    let bytes = path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                    controller = String(bytes: bytes, encoding: .utf8)
                        .flatMap(VolumeKeyRouting.displayController(inRegistryPath:))
                }
            }
            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }
        guard let controller else { return nil }
        return candidates.first { display in
            DDCService.shared.channelLocation(for: display.displayID)
                .flatMap(VolumeKeyRouting.displayController(inRegistryPath:)) == controller
        }?.displayUUID
        #else
        return nil
        #endif
    }

    private func audioDeviceUID(_ deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid) == noErr,
              let cf = uid?.takeRetainedValue() else { return nil }
        return cf as String
    }

    /// Whether macOS sets this device's volume itself: true for built-in speakers
    /// and headphones, false for HDMI/DisplayPort audio and a Multi-Output Device.
    private func hasSystemVolume(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr && settable.boolValue
    }

    private func audioDeviceName(_ deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &name) == noErr,
              let cf = name?.takeRetainedValue() else { return nil }
        return cf as String
    }

    private func audioTransportType(_ deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else { return nil }
        return transport
    }
}
