import Foundation

/// What the system draws where macOS 27 changed it. Crisp follows the look of the release it
/// runs on: anything fitted against macOS 26 stays there, and the newer fit applies from 27.
enum SystemLook {
    static let isMacOS27OrLater =
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
    /// 27.2 redrew the brightness and volume HUD (one glyph, a segmented bar).
    static let isMacOS27Point2OrLater: Bool = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 2)
    }()
}
