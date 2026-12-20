import AppKit

// Menu-bar style app: no Dock icon, no main window.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()   // kept alive for the whole run loop below
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
