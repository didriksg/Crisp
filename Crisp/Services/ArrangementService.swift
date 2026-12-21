import Foundation
import CoreGraphics

/// Reads and sets display positions in the global coordinate space; the display whose bounds contain (0, 0)
/// is the main one.
@MainActor
class ArrangementService {
    static let shared = ArrangementService()
    private init() {}

    /// Used by preset restore, which writes each display's saved absolute origin.
    @discardableResult
    func setPosition(x: Int, y: Int, for displayID: CGDirectDisplayID) async -> Bool {
        PresetService.shared.noteManualChange()
        return await applyOrigins([(displayID, x, y)])
    }

    /// Moves `displayID` to (x, y) for a drag, keeping the main display pinned at (0, 0): macOS
    /// renormalizes any config that leaves it off origin, so this sets every origin in one transaction and
    /// subtracts the main's proposed origin, as the native Arrange Displays sheet does.
    @discardableResult
    func setPosition(x: Int, y: Int, for displayID: CGDirectDisplayID,
                     among displays: [DisplayInfo]) async -> Bool {
        PresetService.shared.noteManualChange()

        var origins: [(id: CGDirectDisplayID, x: Int, y: Int)] = displays.map { d in
            d.displayID == displayID
                ? (d.displayID, x, y)
                : (d.displayID, Int(d.bounds.origin.x), Int(d.bounds.origin.y))
        }
        // Renormalize so the main sits at (0, 0); when it is the dragged display, its offset goes onto the
        // others.
        if let mainID = displays.first(where: { $0.isMain })?.displayID,
           let main = origins.first(where: { $0.id == mainID }),
           main.x != 0 || main.y != 0 {
            let dx = main.x, dy = main.y
            origins = origins.map { ($0.id, $0.x - dx, $0.y - dy) }
        }
        return await applyOrigins(origins)
    }

    /// Makes the target the main display by translating every display by the same vector, keeping the
    /// arrangement; swapping only the two origins could overlap a wider display.
    @discardableResult
    func setAsMainDisplay(_ targetID: CGDirectDisplayID, among displays: [DisplayInfo]) async -> Bool {
        guard let target = displays.first(where: { $0.displayID == targetID }),
              !target.isMain else {
            return false
        }
        PresetService.shared.noteManualChange()

        let dx = Int(target.bounds.origin.x)
        let dy = Int(target.bounds.origin.y)
        let origins: [(id: CGDirectDisplayID, x: Int, y: Int)] = displays.map {
            ($0.displayID, Int($0.bounds.origin.x) - dx, Int($0.bounds.origin.y) - dy)
        }
        return await applyOrigins(origins)
    }

    /// One atomic transaction inside `CGHelpers.runWithTimeout`. Every caller is a user action, so it
    /// commits `.permanently`: with `.forSession` macOS put its stored arrangement back at the next login
    /// (#193).
    private func applyOrigins(_ origins: [(id: CGDirectDisplayID, x: Int, y: Int)]) async -> Bool {
        await CGHelpers.runWithTimeout(seconds: 10, fallback: false) {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success,
                  let cfg = config else { return false }
            for o in origins {
                // A stored origin can be any number (a hand-edited preset); Int32() traps outside its range.
                guard let x = Int32(exactly: o.x), let y = Int32(exactly: o.y) else {
                    CGCancelDisplayConfiguration(cfg)
                    return false
                }
                CGConfigureDisplayOrigin(cfg, o.id, x, y)
            }
            let result = CGCompleteDisplayConfiguration(cfg, .permanently)
            if result != .success {
                CGCancelDisplayConfiguration(cfg)
                return false
            }
            return true
        }
    }
}
