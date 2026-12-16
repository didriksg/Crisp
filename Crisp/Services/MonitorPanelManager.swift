import Foundation

/// The one MPDisplayMgr (private MonitorPanel.framework) the services share: building
/// it takes about 0.6 s on the main thread. nil when MonitorPanel is unavailable.
@MainActor
enum MonitorPanelManager {
    static let shared: NSObject? = {
        guard dlopen("/System/Library/PrivateFrameworks/MonitorPanel.framework/MonitorPanel", RTLD_LAZY) != nil,
              let cls = NSClassFromString("MPDisplayMgr") as? NSObject.Type else { return nil }
        // First built in AppDelegate.init, before the run loop drains any pool. Its mode
        // trimming autoreleases ~450k strings (29 MB) that would otherwise stay for the run.
        return autoreleasepool { cls.init() }
    }()
}
