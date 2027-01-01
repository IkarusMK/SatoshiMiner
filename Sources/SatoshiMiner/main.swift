import AppKit

// Deliberately without a SwiftUI App: its mandatory scene opened an empty
// window next to the popover.
MainActor.assumeIsolated {
    let delegate = AppDelegate()
    let app = NSApplication.shared
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.mainMenu = MainMenu.make()
    withExtendedLifetime(delegate) { app.run() }
}
