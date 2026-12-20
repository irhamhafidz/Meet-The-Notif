import AppKit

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
            NSLog("RevTif: could not bind 127.0.0.1:47831 (already running?)")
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
            let app = q["app"] ?? "App"
            let item = NotifItem(app: app,
                                 bundleID: q["bundle"],
                                 conversation: q["group"] ?? app,
                                 sender: q["sender"] ?? app,
                                 text: q["text"] ?? "",
                                 kind: .message)
            model.addNotification(item)
            return (200, "ok")

        case "/ai":
            guard let tool = q["tool"], let raw = q["state"], let state = AIState(rawValue: raw) else {
                return (400, "need tool and state")
            }
            return model.updateAI(id: tool, state: state, detail: q["detail"])
                ? (200, "ok") : (404, "unknown tool")

        case "/media":
            if q["clear"] != nil || q["title"] == nil {
                model.setMedia(nil)
            } else {
                model.setMedia(MediaState(title: q["title"] ?? "",
                                          artist: q["artist"] ?? "",
                                          app: q["app"] ?? "",
                                          playing: q["playing"] != "0",
                                          elapsed: Double(q["elapsed"] ?? "") ?? 0,
                                          duration: Double(q["duration"] ?? "") ?? 0,
                                          artworkPath: q["artwork"]))
            }
            return (200, "ok")

        default:
            return (404, "not found")
        }
    }

    // MARK: - Menu bar

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "capsule.fill", accessibilityDescription: "RevTif")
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
        add(menu, "Clear all notifications") { [weak self] in self?.model.clearAll() }

        let quit = NSMenuItem(title: "Quit RevTif", action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        menu.addItem(quit)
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
