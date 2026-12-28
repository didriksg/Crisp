import Foundation
import CoreGraphics
import CoreAudio
import AudioToolbox
import IOKit
import os.log

/// Speaker volume for external monitors. Prefer DDC/CI (VCP 0x62).
/// TVs without DDC volume can answer over HDMI-CEC instead (#371).
@MainActor
final class VolumeService: ObservableObject {
    static let shared = VolumeService()
    private init() {}

    private static let log = Logger(subsystem: "com.crisp.app", category: "volume")

    /// Max volume per display (usually 100), from the probe read through DDCVolumeMax.
    private var ddcMax: [CGDirectDisplayID: UInt16] = [:]
    /// The same maximum saved per UUID: a write before the first good read scales by it, as the saved level does.
    private static let maxPrefix = "crisp.volumeMax.uuid."
    private var preMuteVolume: [CGDirectDisplayID: Double] = [:]

    /// UUIDs that ever answered a 0x62 read. Support is a hardware fact: a flaky launch probe (the AOC) can
    /// miss, and without this the feature vanishes.
    private let capableKey = "crisp.volumeCapableDisplays"
    private lazy var rememberedCapable: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: capableKey) ?? [])

    private func rememberCapable(_ uuid: String) {
        guard rememberedCapable.insert(uuid).inserted else { return }
        UserDefaults.standard.set(Array(rememberedCapable), forKey: capableKey)
    }

    /// UUIDs the user forced volume-capable (#57): some monitors accept 0x62 writes but never answer a read.
    /// Forced displays run write-only at an assumed max of 100.
    private static let forcedKey = "crisp.volumeForcedDisplays"
    private var forcedCapable: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: forcedKey) ?? [])

    /// UUIDs the user turned volume off for: some monitors stop answering DDC after repeated Set VCP writes
    /// (two Alienwares, #245), which also takes input switching until a replug.
    private static let disabledKey = "crisp.volumeDisabledDisplays"
    private var disabled: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: disabledKey) ?? [])

    /// The card's Volume Control switch. On forces write-only volume for a monitor that never answered the
    /// probe (#57); off stops every volume read and write, and the keys pass through.
    func setEnabled(_ on: Bool, for display: DisplayInfo) {
        let uuid = display.displayUUID
        if on {
            disabled.remove(uuid)
            if !rememberedCapable.contains(uuid), !knownTVs.contains(uuid) { forcedCapable.insert(uuid) }
        } else {
            invalidate(for: display.displayID)
            disabled.insert(uuid)
            forcedCapable.remove(uuid)
        }
        UserDefaults.standard.set(Array(forcedCapable), forKey: Self.forcedKey)
        UserDefaults.standard.set(Array(disabled), forKey: Self.disabledKey)
        display.volumeBackend = on && rememberedCapable.contains(uuid) ? .ddc : nil
        if on { refreshVolume(for: display) }
    }

    /// Displays that answered 0x62 once but not at their last read, so the level shown is the saved one. The
    /// next panel open reads them again.
    private var unanswered: Set<CGDirectDisplayID> = []

    /// True while the level is not known from the monitor: never probed with an answer, or the last read failed.
    func needsRead(_ display: DisplayInfo) -> Bool {
        !display.volumeSupported || unanswered.contains(display.displayID)
    }

    /// Reused IDs must not inherit state. rememberedCapable stays: UUID-keyed and permanent.
    func invalidate(for displayID: CGDirectDisplayID) {
        probes.invalidate(displayID: displayID)
        cec.removeValue(forKey: displayID)?.invalidate()
        pending.removeValue(forKey: displayID)
        unanswered.remove(displayID)
        ddcMax.removeValue(forKey: displayID)
        preMuteVolume.removeValue(forKey: displayID)
    }

    // MARK: - CEC fallback

    private var cec: [CGDirectDisplayID: CECVolumeSession] = [:]
    private var probes = DDCOperationGeneration()
    private var sleeping = false
    private var lastWake: ContinuousClock.Instant?
    /// A wake brings displays back as arrivals, measured up to 27 s after it. An arrival inside this window
    /// sends no frame (CECDetection).
    private static let wakeWindow = Duration.seconds(60)

    /// UUIDs of TVs that acknowledged or answered a CEC frame. Only a yes is kept: a TV can be silent while it starts
    /// or sits in standby, and nothing tells Crisp when that ends.
    private static let tvKey = "crisp.cecTVDisplays"
    private var knownTVs: Set<String> = Set(UserDefaults.standard.stringArray(forKey: tvKey) ?? [])

    func screensWillSleep() {
        sleeping = true
        for session in cec.values { session.invalidate() }
        cec.removeAll()
        for display in DisplayManagerAccessor.shared.displays where display.volumeBackend == .cec {
            probes.invalidate(displayID: display.displayID)
            display.volumeBackend = nil
        }
    }

    func screensDidWake() {
        sleeping = false
        lastWake = .now
    }

    /// Sleep drops every CEC session. A known TV gets its keys back here with no frame; a TV's tunnel can take
    /// seconds longer than its video link, so each wake pass tries.
    func retryAfterWake(_ displays: [DisplayInfo]) {
        guard !sleeping else { return }
        for display in displays where !display.isBuiltin && !display.volumeSupported
            && knownTVs.contains(display.displayUUID) && cec[display.displayID] == nil {
            refreshVolume(for: display)
        }
    }

    /// A display with no answer yet, or none at its last read, is asked again. CEC buttons have no level to refresh.
    func panelOpened(_ displays: [DisplayInfo]) {
        for display in displays where !display.isBuiltin && needsRead(display) {
            refreshVolume(for: display, trigger: .panelOpen)
        }
    }

    /// After a failed 0x62 read. One try at a time per display.
    private func detectTV(_ display: DisplayInfo, trigger: CECDetection.Trigger) {
        let id = display.displayID
        let uuid = display.displayUUID
        guard !sleeping, !rememberedCapable.contains(uuid), cec[id] == nil else { return }
        #if arch(arm64)
        let nearWake = lastWake.map { .now - $0 < Self.wakeWindow } ?? false
        let step = CECDetection.step(trigger, knownTV: knownTVs.contains(uuid), nearWake: nearWake)
        // Launching with the screens already asleep gives us no sleep notification.
        if step != .nothing, step != .ask || CGDisplayIsAsleep(id) == 0,
           let path = DDCService.shared.channelLocation(for: id),
           let controller = VolumeKeyRouting.displayController(inRegistryPath: path) {
            let session = CECVolumeSession(controller: controller)
            cec[id] = session
            session.onStatus = { [weak display] status in
                guard let display, display.displayUUID == uuid, display.volumeBackend == .cec else { return }
                display.tvMuted = status?.muted
            }
            let what = step == .ask ? "CEC frame at \(trigger.rawValue)" : "known TV, no frame"
            session.start(ask: step == .ask) { [weak display, weak self] result in
                guard let self, let display, display.displayUUID == uuid else { return }
                guard result == .success(true) else {
                    self.cec.removeValue(forKey: id)?.invalidate()
                    let outcome = switch result {
                    case .success: "no sent flag or fresh power report"
                    case .failure(let failure): String(describing: failure)
                    }
                    Self.log.notice("display \(id, privacy: .public): \(what, privacy: .public): \(outcome, privacy: .public)")
                    if self.forcedCapable.contains(uuid) { display.volumeBackend = .ddc }
                    return
                }
                if self.forcedCapable.remove(uuid) != nil {
                    UserDefaults.standard.set(Array(self.forcedCapable), forKey: Self.forcedKey)
                }
                if self.knownTVs.insert(uuid).inserted {
                    UserDefaults.standard.set(Array(self.knownTVs), forKey: Self.tvKey)
                }
                Self.log.notice("display \(id, privacy: .public): \(what, privacy: .public): using CEC keys")
                display.volumeBackend = .cec
            }
            return
        }
        #endif
        if forcedCapable.contains(uuid) { display.volumeBackend = .ddc }
    }

    // MARK: - Probe

    /// Prefer VCP 0x62. Only try CEC when DDC has no known volume support.
    func refreshVolume(for display: DisplayInfo, trigger: CECDetection.Trigger = .other) {
        let id = display.displayID
        let uuid = display.displayUUID
        guard !display.isBuiltin, !display.ddcOff, !DDCService.isOff(display.displayID),
              !disabled.contains(display.displayUUID) else { return }
        // Preserve a known DDC monitor through a transient read failure.
        if display.volumeBackend == .cec { return }
        if rememberedCapable.contains(display.displayUUID) { display.volumeBackend = .ddc }
        if ddcMax[id] == nil, let saved = UserDefaults.standard.object(forKey: Self.maxPrefix + uuid) as? Int,
           (1...255).contains(saved) {
            ddcMax[id] = UInt16(saved)
        }
        let token = probes.nextRequest(for: id)
        DDCService.shared.readAsync(displayID: id, command: DDCService.volumeVCP) { result in
            Task { @MainActor in
                guard self.probes.isLatestRequest(token, for: id), display.displayUUID == uuid,
                      !display.ddcOff, !DDCService.isOff(id), !self.disabled.contains(uuid) else { return }
                guard let result else {
                    // Not for a forced write-only monitor (#57): it never answers, so a read per panel open is waste.
                    if self.rememberedCapable.contains(uuid) { self.unanswered.insert(id) }
                    self.detectTV(display, trigger: trigger)
                    return
                }
                self.cec.removeValue(forKey: id)?.invalidate()
                let volumeMax = DDCVolumeMax.from(result.max)
                if !self.rememberedCapable.contains(uuid) {
                    Self.log.notice("\(display.name, privacy: .public): volume probe ok \(result.current, privacy: .public)/\(volumeMax, privacy: .public), slider shown")
                }
                self.ddcMax[id] = volumeMax
                UserDefaults.standard.set(Int(volumeMax), forKey: Self.maxPrefix + uuid)
                self.unanswered.remove(id)
                display.volumeBackend = .ddc
                self.rememberCapable(uuid)
                // Adopt the hardware level only while the writer is idle, so a stale read never fights a drag.
                if self.pending[id] == nil, !self.pumpActive.contains(id) {
                    display.volume = Double(result.current) / Double(volumeMax) * 100.0
                }
            }
        }
    }

    // MARK: - Set (coalesced)

    private var pending: [CGDirectDisplayID: Double] = [:]
    private var pumpActive: Set<CGDirectDisplayID> = []

    /// Coalesced like the brightness writer: latest wins, paced to the MCCS ~50ms spacing so drags do not flood
    /// the I2C bus brightness shares.
    func setVolume(_ percent: Double, for display: DisplayInfo) {
        guard display.volumeBackend == .ddc else { return }
        let clamped = max(0.0, min(100.0, percent))
        display.volume = clamped
        pending[display.displayID] = clamped
        pump(for: display.displayID)
    }

    func stepVolume(for display: DisplayInfo, up: Bool, fine: Bool = false) {
        if display.volumeBackend == .cec {
            cec[display.displayID]?.press(up ? .up : .down)
        } else {
            setVolume(BrightnessKeySteps.next(from: display.volume, up: up, fine: fine), for: display)
        }
    }

    /// CEC toggles mute directly. DDC restores the previous level or drops to zero.
    func toggleMute(for display: DisplayInfo) {
        if display.volumeBackend == .cec {
            cec[display.displayID]?.press(.mute)
            return
        }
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

    /// IORegistry ties by audio device UID and candidates: the keys ask on every press, the walk changes only with the displays.
    private var audioOutputTies: [String: String?] = [:]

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

    /// The candidate owning this DisplayPort/HDMI audio device UID, or nil to leave it to names
    /// (docs/ddc-notes.md, volume keys and the audio output).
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
        audioString(deviceID, kAudioDevicePropertyDeviceUID)
    }

    private func audioDeviceName(_ deviceID: AudioDeviceID) -> String? {
        audioString(deviceID, kAudioObjectPropertyName)
    }

    private func audioString(_ deviceID: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr,
              let cf = value?.takeRetainedValue() else { return nil }
        return cf as String
    }

    /// True for built-in speakers and headphones, false for HDMI/DisplayPort audio and a Multi-Output Device.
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
