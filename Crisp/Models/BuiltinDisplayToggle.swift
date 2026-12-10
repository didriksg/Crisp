/// Chooses a built-in display by its stable UUID. Connection changes stay serialized with
/// the service's other changes, and state is read only once the toggle reaches that queue.
@MainActor
enum BuiltinDisplayToggle {
    struct Display {
        let uuid: String
        let isBuiltin: Bool?
    }

    struct State {
        let isSupported: Bool
        let connected: [Display]
        let disconnected: [Display]
    }

    enum Action: Equatable {
        case unsupported
        case notFound
        case disconnect(String)
        case reconnect(String)
    }

    /// Keep the shortcut available on a laptop while its panel is absent from enumeration.
    /// The recorder and Carbon registration must agree about which Macs support it.
    static func isAvailable(in state: State, hasBattery: Bool) -> Bool {
        state.isSupported && (hasBattery || action(for: state) != .notFound)
    }

    static func action(for state: State) -> Action {
        guard state.isSupported else { return .unsupported }
        if let record = state.disconnected.first(where: { $0.isBuiltin == true }) {
            return .reconnect(record.uuid)
        }
        guard let display = state.connected.first(where: { $0.isBuiltin == true }) else { return .notFound }
        return .disconnect(display.uuid)
    }

    static func run<Output: Sendable>(
        in queue: DisplayConnectionQueue,
        state: @escaping @MainActor () -> State,
        perform: @escaping @MainActor (Action) async -> Output
    ) async -> Output {
        await queue.run { await perform(action(for: state())) }
    }
}
