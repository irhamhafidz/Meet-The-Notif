import AppKit
import ServiceManagement

/// Menu bar item + wiring between the local API, the model and the island.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let model = AppModel()
    private var island: IslandController?
    private var statusItem: NSStatusItem?
    private var api: LocalAPI?
    private var menuActions: [MenuAction] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        ActiveScreen.requestAccessibilityPrompt()

        island = IslandController(model: model)
        island?.show()

        buildStatusItem()

        api = LocalAPI(port: 47831) { [weak self] path, query in
            guard let self else { return (500, "app gone") }
            return self.route(path, query)
        }
        if api == nil {
            NSLog("PeekDown: could not bind 127.0.0.1:47831 (already running?)")
        }
    }

    // MARK: - Local API routing

    private func route(_ path: String, _ q: [String: String]) -> (status: Int, body: String) {
        switch path {
        case "/health":
            return (200, "ok")

        case "/state":
            // Debug: what the island currently holds.
            let mode = model.mode == .expanded ? "expanded" : "idle"
            return (200, "items=\(model.items.count) unread=\(model.unreadTotal) groups=\(model.groups.count) "
                       + "mode=\(mode) showAll=\(model.showAll) pinned=\(model.pinned)")

        case "/notify":
            // Input from local tools is length-limited, and the bundle ID must look like one.
            let app = Self.clip(q["app"] ?? "App", 40)
            let bundle = q["bundle"].flatMap { Self.isBundleID($0) ? $0 : nil }
            let item = NotifItem(app: app,
                                 bundleID: bundle,
                                 conversation: Self.clip(q["group"] ?? app, 80),
                                 sender: Self.clip(q["sender"] ?? app, 80),
                                 text: Self.clip(q["text"] ?? "", 500),
                                 kind: .message)
            model.addNotification(item)
            return (200, "ok")

        case "/ai":
            guard let tool = q["tool"], let raw = q["state"], let state = AIState(rawValue: raw) else {
                return (400, "need tool and state")
            }
            return model.updateAI(id: tool, state: state, detail: q["detail"].map { Self.clip($0, 120) },
                                  room: q["room"].map { Self.clip($0, 80) },
                                  session: q["session"].map { Self.clip($0, 80) })
                ? (200, "ok") : (404, "unknown tool")

        case "/media":
            if q["clear"] != nil || q["title"] == nil {
                model.setMedia(nil)
            } else {
                let title = Self.clip(q["title"] ?? "", 200)
                let app = Self.clip(q["app"] ?? "", 40)
                // kind=track or kind=video overrides the guess from the app name and title.
                let isTrack = q["kind"].map { $0 == "track" } ?? MediaState.looksLikeTrack(bundleID: nil, app: app, title: title)
                model.setMedia(MediaState(title: title,
                                          artist: Self.clip(q["artist"] ?? "", 200),
                                          app: app,
                                          playing: q["playing"] != "0",
                                          elapsed: Double(q["elapsed"] ?? "") ?? 0,
                                          duration: Double(q["duration"] ?? "") ?? 0,
                                          artworkPath: Self.artworkInCache(q["artwork"]),
                                          isTrack: isTrack))
            }
            return (200, "ok")

        default:
            return (404, "not found")
        }
    }

    // MARK: - Input checks for the local API

    private static func clip(_ value: String, _ limit: Int) -> String {
        String(value.prefix(limit))
    }

    private static func isBundleID(_ value: String) -> Bool {
        value.count <= 200 && value.range(of: #"^[A-Za-z0-9.\-]+$"#, options: .regularExpression) != nil
    }

    /// Artwork from the API may only point into PeekDown's own cache folder, so a caller can't make
    /// the island open arbitrary files on disk.
    private static func artworkInCache(_ path: String?) -> String? {
        guard let path, let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let folder = caches.appendingPathComponent("PeekDown", isDirectory: true).standardizedFileURL.path + "/"
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.path
        return resolved.hasPrefix(folder) ? resolved : nil
    }

    // MARK: - Menu bar

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = MenuBarIcon.image()
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        statusItem = item
        populate(menu)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        populate(menu)
    }

    private func populate(_ menu: NSMenu) {
        menu.removeAllItems()
        menuActions.removeAll()

        add(menu, "Open island") { [weak self] in self?.model.pin() }
        add(menu, "Simulate WhatsApp message") { [weak self] in
            self?.model.addNotification(NotifItem(app: "WhatsApp", bundleID: "net.whatsapp.WhatsApp",
                                                  conversation: "Project Team", sender: "Rina",
                                                  text: "Bisa cek draft ini?", kind: .message))
        }
        add(menu, "Simulate Codex finished") { [weak self] in
            self?.model.updateAI(id: "codex", state: .done, detail: "Build passed")
        }
        add(menu, "Simulate Claude thinking") { [weak self] in
            self?.model.updateAI(id: "claude", state: .thinking, detail: "Reading the repo")
        }
        menu.addItem(.separator())

        let layoutMenu = NSMenu(title: "Empty player layout")
        for layout in EmptyLayout.allCases {
            add(layoutMenu, layout.title, checked: model.emptyLayout == layout) { [weak self] in
                self?.model.emptyLayout = layout
            }
        }
        let layoutItem = NSMenuItem(title: "Empty player layout", action: nil, keyEquivalent: "")
        layoutItem.submenu = layoutMenu
        menu.addItem(layoutItem)

        menu.addItem(.separator())
        add(menu, "Launch at Login", checked: Self.launchAtLoginEnabled) { Self.toggleLaunchAtLogin() }
        add(menu, "Clear all notifications") { [weak self] in self?.model.clearAll() }

        let quit = NSMenuItem(title: "Quit PeekDown", action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        menu.addItem(quit)
    }

    private static var launchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Registers or unregisters PeekDown as a login item (macOS 13+). The user can also change it
    /// in System Settings → General → Login Items.
    private static func toggleLaunchAtLogin() {
        do {
            if launchAtLoginEnabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("PeekDown: launch at login change failed: %@", error.localizedDescription)
        }
    }

    private func add(_ menu: NSMenu, _ title: String, checked: Bool = false,
                     _ run: @escaping () -> Void) {
        let action = MenuAction(run)
        menuActions.append(action)
        let item = NSMenuItem(title: title, action: #selector(MenuAction.fire), keyEquivalent: "")
        item.target = action
        item.state = checked ? .on : .off
        menu.addItem(item)
    }
}

/// Lets a plain closure sit behind an NSMenuItem action.
final class MenuAction: NSObject {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}
