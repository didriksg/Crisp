import SwiftUI

@main
struct CrispApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // The menu bar UI is a custom NSStatusItem + NSPanel owned by AppDelegate
        // (MenuBarExtra's window carries a WindowServer zoom-in animation we can't
        // disable). The App body needs a scene, so the empty Settings scene stays;
        // its Cmd-, item opens Advanced Settings (also handled on the panel itself,
        // which is nonactivating and would not reach this menu).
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
