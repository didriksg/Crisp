import Foundation
import ServiceManagement

@MainActor
final class LaunchService: @unchecked Sendable {
    static let shared = LaunchService()
    private init() {}

    var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    @discardableResult
    func enable() -> Bool { (try? SMAppService.mainApp.register()) != nil }

    @discardableResult
    func disable() -> Bool { (try? SMAppService.mainApp.unregister()) != nil }
}
