import CoreGraphics
import Foundation

final class MirrorService: @unchecked Sendable {
    static let shared = MirrorService()
    private init() {}

    // MARK: - Query

    func mirrorSource(for displayID: CGDirectDisplayID) -> CGDirectDisplayID? {
        let source = CGDisplayMirrorsDisplay(displayID)
        guard source != kCGNullDirectDisplay else { return nil }
        return source
    }

    // MARK: - Enable

    /// Timeout-guarded via `CGHelpers.runWithTimeout` so `CGCompleteDisplayConfiguration` cannot block on
    /// WindowServer IPC forever.
    @discardableResult
    func enableMirror(source: CGDirectDisplayID, target: CGDirectDisplayID) async -> Bool {
        // Mirroring a display onto itself is invalid and causes undefined CG behaviour.
        guard source != target else {
            return false
        }
        return await CGHelpers.runWithTimeout(seconds: 10, fallback: false) {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success,
                  let cfg = config else { return false }
            CGConfigureDisplayMirrorOfDisplay(cfg, target, source)
            let result = CGCompleteDisplayConfiguration(cfg, .forSession)
            if result != .success {
                CGCancelDisplayConfiguration(cfg)
                return false
            }
            return true
        }
    }

    // MARK: - Query (source perspective)

    func mirrorTargets(of sourceID: CGDirectDisplayID) -> CGDirectDisplayID? {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        guard count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        return ids.first { $0 != sourceID && CGDisplayMirrorsDisplay($0) == sourceID }
    }

    // MARK: - Disable

    @discardableResult
    func disableMirror(displayID: CGDirectDisplayID) async -> Bool {
        return await CGHelpers.runWithTimeout(seconds: 10, fallback: false) {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success,
                  let cfg = config else { return false }
            CGConfigureDisplayMirrorOfDisplay(cfg, displayID, kCGNullDirectDisplay)
            let result = CGCompleteDisplayConfiguration(cfg, .forSession)
            if result != .success {
                CGCancelDisplayConfiguration(cfg)
                return false
            }
            return true
        }
    }
}
