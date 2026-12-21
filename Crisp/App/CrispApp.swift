import SwiftUI

@main
struct CrispApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // The menu bar UI is a custom NSStatusItem + NSPanel owned by AppDelegate (MenuBarExtra's
        // window has a WindowServer zoom-in animation that can't be disabled). The body needs a scene,
        // so the empty Settings scene stays; its Cmd-, opens Advanced Settings (also handled on the
        // panel, which is nonactivating and doesn't reach this menu).
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Advanced Settings…") {
                        appDelegate.openAdvancedSettings()
                    }
                    .keyboardShortcut(",", modifiers: .command)
                }
            }
    }
}
