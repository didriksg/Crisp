import Foundation

/// How far the brightness and volume keys can work, from the permission checks.
/// macOS 27.3 split Accessibility: Crisp's key tap needs System & App Protection
/// Override with full control. A "Choose Apps" grant makes AXIsProcessTrusted()
/// true and lets the tap be created, but no event reaches it. Measured states and
/// why each input is needed: docs/brightness-notes.md (macOS 27.3 permissions).
enum KeyAccess: Equatable {
    /// No grant: the panel asks.
    case none
    /// Granted during this session and no event has reached the tap yet; the
    /// steps stay on screen until one does.
    case pending
    /// "Choose Apps" only: the tap is created but deaf.
    case limited
    /// The keys work.
    case full

    /// - Parameters:
    ///   - splitPermissions: macOS 27.3 or later.
    ///   - postAccess: CGPreflightPostEventAccess(), true only with full control,
    ///     but it keeps its launch answer, so a grant made later reads false.
    ///   - heardEvent: the key tap has received an event since it was armed. A
    ///     deaf tap never does; a working one does within seconds of any typing.
    ///   - trustedSinceLaunch: AXIsProcessTrusted() was true at launch and has not
    ///     dropped since, so a false postAccess is current and not a stale answer.
    static func resolve(
        splitPermissions: Bool, axTrusted: Bool, postAccess: Bool,
        heardEvent: Bool, trustedSinceLaunch: Bool
    ) -> KeyAccess {
        guard axTrusted else { return .none }
        if !splitPermissions || postAccess || heardEvent { return .full }
        return trustedSinceLaunch ? .limited : .pending
    }
}
