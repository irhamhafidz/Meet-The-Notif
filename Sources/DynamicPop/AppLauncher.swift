import AppKit

/// Brings an app to the front when a notification is clicked.
enum AppLauncher {
    static func open(bundleID: String?, name: String) {
        let workspace = NSWorkspace.shared
        if let bundleID, let url = workspace.urlForApplication(withBundleIdentifier: bundleID) {
            workspace.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        } else if let path = workspace.fullPath(forApplication: name) {
            workspace.open(URL(fileURLWithPath: path))
        }
    }
}
