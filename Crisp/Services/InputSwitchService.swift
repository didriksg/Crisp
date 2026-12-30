import Foundation
import CoreGraphics
import os.log

/// Input select over DDC (#196). Switching away writes the input, then disconnects the display, because
/// macOS keeps a monitor showing another source live and blank; Reconnect switches it back
/// (docs/ddc-notes.md, input switching).
@MainActor
final class InputSwitchService: ObservableObject {
    static let shared = InputSwitchService()

    private static let log = Logger(subsystem: "com.crisp.app", category: "ddc")

    /// Inputs each monitor's capabilities string lists, by display uuid. Read once: it takes 10 to 30 s on some.
    @Published private(set) var listed: [String: [UInt16]]
    @Published private(set) var reading: Set<String> = []
    private var readTasks: [String: Task<Void, Never>] = [:]
    /// When a monitor last gave no capabilities string. That read takes 10 to 30 s, so it is not repeated at
    /// every open of the list; it is tried again after 10 minutes, a reconnect or Brightness Control: Hardware.
    private var unanswered: [CGDirectDisplayID: Date] = [:]

    func invalidate(for displayID: CGDirectDisplayID) {
        unanswered.removeValue(forKey: displayID)
    }
    @Published private var store: MacInputStore
    var macInput: [String: UInt16] { store.inputs }
    var markedByUser: Set<String> { store.marked }

    private let listedKey = "crisp.InputSourcesListed"
    private let macInputKey = "crisp.InputMacSource"
    private let markedKey = "crisp.InputMarkedByUser"

    private init() {
        let defaults = UserDefaults.standard
        listed = Self.load(defaults.dictionary(forKey: listedKey))
        let inputs = (defaults.dictionary(forKey: macInputKey) as? [String: Int] ?? [:])
            .compactMapValues(UInt16.init(exactly:))
        let marked = Set(defaults.stringArray(forKey: markedKey) ?? [])
        store = MacInputStore(inputs: inputs, marked: marked)
    }

    // MARK: - Queries

    /// What the monitor lists, else the standard list. A monitor with its own codes is reached by number
    /// through crispctl and Shortcuts.
    func options(for display: DisplayInfo) -> [UInt16] {
        listed[display.displayUUID].flatMap { $0.isEmpty ? nil : $0 } ?? DDCInputSource.standard
    }

    /// An external whose DDC answers. Gated on write capability, not the brightness route: a display forced to
    /// software brightness still takes input writes.
    func isAvailable(for display: DisplayInfo) -> Bool {
        guard !display.isBuiltin, !display.hasNativeBrightness, !display.ddcOff else { return false }
        let uuid = display.displayUUID
        return store.hasState(uuid) || listed[uuid]?.isEmpty == false
            || BrightnessService.shared.isDDCAvailable(for: display.displayID) == true
    }

    func offersChoosingAgain(for display: DisplayInfo) -> Bool {
        store.canChooseAgain(display.displayUUID)
    }

    // MARK: - Reads

    private var refreshTasks: [String: Task<Void, Never>] = [:]

    func refreshInput(_ display: DisplayInfo) async {
        guard !display.isBuiltin, !display.hasNativeBrightness, !display.ddcOff else { return }
        let uuid = display.displayUUID
        let displayID = display.displayID
        guard store.shouldRead(uuid) else { return }
        // A new display's row and the panel can both ask in the same moment: one read on the wire, and
        // the second caller waits for it.
        if let task = refreshTasks[uuid] { return await task.value }
        let task = Task {
            defer { refreshTasks[uuid] = nil }
            if let current = await DDCService.shared.readInput(displayID: displayID) {
                if store.recordRead(current, for: uuid) { saveMacInput() }
            }
        }
        refreshTasks[uuid] = task
        await task.value
    }

    /// Once per monitor, when the list first opens, so an unused monitor sees no traffic. A second caller waits.
    func readListIfNeeded(_ display: DisplayInfo) async {
        let uuid = display.displayUUID
        let displayID = display.displayID
        guard listed[uuid] == nil else { return }
        if let last = unanswered[displayID], Date().timeIntervalSince(last) < 600 { return }
        if let task = readTasks[uuid] { return await task.value }
        let task = Task {
            reading.insert(uuid)
            defer { reading.remove(uuid); readTasks[uuid] = nil }
            guard let capabilities = await DDCService.shared.readCapabilities(displayID: displayID) else {
                unanswered[displayID] = Date()
                return
            }
            let values = DDCInputSource.values(inCapabilities: capabilities) ?? []
            Self.log.notice("display \(displayID, privacy: .public) lists inputs \(values.map { String(format: "0x%02X", $0) }.joined(separator: " "), privacy: .public)")
            listed[uuid] = values
            save(listed, forKey: listedKey)
        }
        readTasks[uuid] = task
        await task.value
    }

    func settle(_ display: DisplayInfo) async {
        await readListIfNeeded(display)
        await refreshInput(display)
    }

    // The last active display stays online when switched away. Keep its return port even
    // if the monitor stops answering reads on the inactive cable.
    private var away: [String: (mac: UInt16, other: UInt16)] = [:]

    func run(_ action: InputShortcut, displays: [DisplayInfo]) async -> Bool {
        let uuid = action.uuid
        if let held = PhysicalDisplayToggleService.shared.disconnected.first(where: { $0.uuid == uuid }) {
            guard let port = held.returnInput, action.canReconnect(to: port) else { return false }
            if case .success = await reconnect(uuid: uuid) { return true }
            return false
        }
        guard let display = displays.first(where: { $0.displayUUID == uuid }), isAvailable(for: display) else {
            return false
        }
        let id = display.displayID
        let previous = away[uuid]
        let current = await DDCService.shared.readInput(displayID: id) ?? previous?.other
        // A cable move can leave a saved pair pointing at the wrong return port.
        if let port = action.returnInput, let current, current != port && current != action.input {
            return false
        }
        let target = action.destination(current: current)
        guard let mac = action.returnInput ?? previous?.mac ?? macInput[uuid] ?? current else { return false }
        if target == mac {
            if current != mac {
                guard await DDCService.shared.writeInput(displayID: id, value: mac) else { return false }
            }
            away[uuid] = nil
            return true
        }
        if current == target { return true }
        if case .success(let disconnected) = await switchInput(display, to: target, knownMac: mac) {
            away[uuid] = disconnected ? nil : (mac, target)
            return true
        }
        return false
    }

    // MARK: - User changes

    func mark(_ value: UInt16, for display: DisplayInfo) {
        if store.mark(value, for: display.displayUUID) { saveMacInput() }
    }

    func forgetMark(for display: DisplayInfo) {
        if store.forget(display.displayUUID) { saveMacInput() }
    }

    enum SwitchError: Error, CustomStringConvertible {
        case macInputUnknown
        case writeFailed

        var description: String {
            switch self {
            case .macInputUnknown: String(localized: "Crisp could not read which input this Mac is on. Choose it once in the menu.")
            case .writeFailed: String(localized: "The monitor did not take the input change.")
            }
        }
    }

    /// Switches, then disconnects so macOS frees the space. Returns whether it disconnected: not on Intel, and
    /// not for the last display, where it still switches (decided 2026-10-05: the user goes to the other computer).
    func switchInput(_ display: DisplayInfo, to value: UInt16, knownMac: UInt16? = nil) async -> Result<Bool, SwitchError> {
        let uuid = display.displayUUID
        let displayID = display.displayID
        if knownMac == nil, store.shouldRead(uuid),
           let current = await DDCService.shared.readInput(displayID: displayID) {
            if store.recordRead(current, for: uuid) { saveMacInput() }
        }
        guard let returnInput = knownMac ?? store.inputs[uuid] else { return .failure(.macInputUnknown) }
        guard value != returnInput else { return .success(false) }
        guard await DDCService.shared.writeInput(displayID: displayID, value: value) else {
            return .failure(.writeFailed)
        }
        let toggle = PhysicalDisplayToggleService.shared
        guard toggle.isSupported, !toggle.wouldLeaveNoActiveDisplay(displayID) else {
            Self.log.notice("display \(displayID, privacy: .public) switched to input \(value, privacy: .public), kept connected")
            return .success(false)
        }
        let result = await toggle.disconnect(display, returnInput: returnInput)
        Self.log.notice("display \(displayID, privacy: .public) switched to input \(value, privacy: .public), disconnect: \(String(describing: result), privacy: .public)")
        if case .success = result { return .success(true) }
        return .success(false)
    }

    /// The user's own Reconnect (row, crispctl, Shortcuts); also switches back a monitor that left through an
    /// input switch. The blackout rescue calls PhysicalDisplayToggleService.reconnect directly, so it never takes
    /// a monitor from the other computer.
    @discardableResult
    func reconnect(uuid: String) async -> Result<Void, PhysicalDisplayToggleService.ToggleError> {
        let toggle = PhysicalDisplayToggleService.shared
        let returnInput = toggle.disconnected.first { $0.uuid == uuid }?.returnInput
        let result = await toggle.reconnect(uuid: uuid)
        guard case .success = result, let returnInput else { return result }
        // One write: the monitor re-links to this Mac (a 1.5 s hot plug drop).
        guard let displayID = Self.onlineDisplayID(uuid: uuid) else { return result }
        let written = await DDCService.shared.writeInputAfterReconnect(displayID: displayID, value: returnInput)
        Self.log.notice("display \(uuid, privacy: .public) reconnected, input \(returnInput, privacy: .public) written: \(written, privacy: .public)")
        return result
    }

    // MARK: - Private

    private static func onlineDisplayID(uuid: String) -> CGDirectDisplayID? {
        CGHelpers.onlineDisplays().first { CGHelpers.uuidString(for: $0) == uuid }
    }

    private func saveMacInput() {
        UserDefaults.standard.set(store.inputs.mapValues(Int.init), forKey: macInputKey)
        UserDefaults.standard.set(Array(store.marked), forKey: markedKey)
    }

    private func save(_ values: [String: [UInt16]], forKey key: String) {
        UserDefaults.standard.set(values.mapValues { $0.map(Int.init) }, forKey: key)
    }

    private static func load(_ stored: [String: Any]?) -> [String: [UInt16]] {
        (stored as? [String: [Int]] ?? [:]).mapValues { $0.compactMap(UInt16.init(exactly:)) }
    }
}
