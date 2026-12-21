import Foundation

/// How far the brightness and volume keys can work. macOS 27.3 split Accessibility: the key tap
/// needs System & App Protection Override with full control. "Choose Apps" makes
/// AXIsProcessTrusted() true and lets the tap be created, but no event reaches it. Measured
/// states: docs/brightness-notes.md (macOS 27.3 permissions).
enum KeyAccess: Equatable {
    case none
    /// Granted this session, no event at the tap yet; the steps stay until one arrives.
    case pending
    case limited
    case full

    /// - Parameters:
    ///   - splitPermissions: macOS 27.3 or later.
    ///   - postAccess: CGPreflightPostEventAccess(), true only with full control, but it keeps its
    ///     launch answer, so a later grant reads false.
    ///   - heardEvent: the tap has received an event since it was armed (a deaf tap never does).
    ///   - trustedSinceLaunch: AXIsProcessTrusted() was true at launch and has not dropped, so a
    ///     false postAccess is current, not stale.
    static func resolve(
        splitPermissions: Bool, axTrusted: Bool, postAccess: Bool,
        heardEvent: Bool, trustedSinceLaunch: Bool
    ) -> KeyAccess {
        guard axTrusted else { return .none }
        if !splitPermissions || postAccess || heardEvent { return .full }
        return trustedSinceLaunch ? .limited : .pending
    }
}
