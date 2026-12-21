import Foundation
import CoreGraphics

/// Key construction and migration for GammaService's persisted per-display adjustments (#32:
/// a displayID-only key can apply a color temperature to the wrong display after macOS
/// reassigns the id). Mirrors `DisplayInfo.displayUUID`; no UserDefaults access.
enum GammaPersistenceKey {
    private static let base = "crisp.GammaService.savedAdjustment"

    static func uuidKey(for uuid: String) -> String {
        "\(base).uuid.\(uuid)"
    }

    /// Keyed by the volatile `CGDirectDisplayID`, from before #32; read only at migration.
    static func legacyKey(for displayID: CGDirectDisplayID) -> String {
        "\(base).\(displayID)"
    }

    struct MigrationTarget: Hashable {
        let legacyKey: String
        let uuidKey: String
    }

    /// Online displays with a legacy displayID-keyed adjustment to move to the UUID key. Only when
    /// the *current* id matches; a legacy id with no live display is never guessed at (#32).
    static func migrationTargets(
        liveDisplays: [(id: CGDirectDisplayID, uuid: String)],
        legacyDisplayIDsWithSavedState: Set<CGDirectDisplayID>
    ) -> [MigrationTarget] {
        liveDisplays
            .filter { legacyDisplayIDsWithSavedState.contains($0.id) }
            .map { MigrationTarget(legacyKey: legacyKey(for: $0.id), uuidKey: uuidKey(for: $0.uuid)) }
    }
}
