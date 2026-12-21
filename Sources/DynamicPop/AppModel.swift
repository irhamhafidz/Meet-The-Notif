import SwiftUI
import CoreGraphics

enum IslandMode: Equatable { case idle, expanded }

enum EmptyLayout: String, CaseIterable, Identifiable {
    case aiInMain, notifOnly, aiRight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .aiInMain: return "AI in main panel"
        case .notifOnly: return "Notifications only"
        case .aiRight: return "AI stays on the right"
        }
    }
}

enum AIPlacement { case inline, rightPanel, hidden }

@MainActor
final class AppModel: ObservableObject {
    // Layout constants (points)
    static let headerH: CGFloat = 44
    static let playerH: CGFloat = 116     // card 100 + 8 padding top and bottom
    static let playerCardH: CGFloat = 100
    static let monitorH: CGFloat = 96
    static let bottomPad: CGFloat = 12
    static let leftColumnW: CGFloat = 580
    static let aiColumnW: CGFloat = 240

    // Published state
    @Published var items: [NotifItem] = []
    @Published var showAll = true
    @Published var openGroups: Set<String> = []
    @Published private(set) var mode: IslandMode = .idle
    /// The display the full island is open on. Other displays only show push bubbles.
    @Published var expandedDisplay: CGDirectDisplayID?
    /// The display the user is working on right now. Set by the island controller.
    var activeDisplay: CGDirectDisplayID?
    /// Which content is drawn. Lags behind `mode` while closing, so the expanded content shrinks
    /// with the island (the reverse of opening) and is only swapped once the shrink has finished.
    @Published private(set) var shownMode: IslandMode = .idle
    /// True for the first frame of opening, so the whole island can fade in as one piece (mirror of closing).
    @Published private(set) var revealing = false
    private var contentWork: DispatchWorkItem?
    /// When the island last opened. Scrolling titles start again from the beginning on every open.
    var openedAt = Date()
    @Published private(set) var pinned = false
    @Published var fadingOut: Set<UUID> = []
    @Published var readBadge: Set<UUID> = []
    @Published var ai: [AITool] = []
    @Published var aiOpen = false
    @Published var monitorOpen = false
    @Published var media: MediaState?
    @Published var emptyLayout: EmptyLayout = .aiInMain
    @Published var stats = SystemStats.Snapshot()
    @Published var listNatural: CGFloat = 0

    /// Sample thumbnail cropped from the reference screenshot (project Resources folder).

    // Not published on purpose: the controller writes it while laying out the panel.
    var maxHeight: CGFloat = 300

    private let sampler = SystemStats()
    private var hovering = false
    private var hideWork: DispatchWorkItem?
    private var bubbleTimers: [UUID: DispatchWorkItem] = [:]
    /// Newest first. Recent notifications stacked under the closed pill, at most `maxBubbles`.
    @Published var bubbles: [NotifItem] = []
    static let maxBubbles = 5
    private var statsTimer: Timer?
    private var dndWatcher: DNDWatcher?
    private var ncReader: NotificationCenterReader?
    private var bannerWatcher: BannerWatcher?
    /// Recently shown system notifications. The banner and the database both report the same one.
    private var recentSystemKeys: [String: Date] = [:]
    private static let systemDedupeWindow: TimeInterval = 15
    /// Every system notification seen in the last week, keyed by app, conversation and text.
    /// Notification Center's panel lists old notifications again when it opens; banners for those are not new.
    private var seenSystemKeys: [String: Date] = [:]
    private static let seenMemory: TimeInterval = 7 * 86400
    private var controlHoldUntil = Date.distantPast
    private var lastOnAC: Bool?
    private var lastCameraInUse: Bool?
    private var lastMicInUse: Bool?
    /// 0 = above 10%, 1 = at or below 10% alert sent, 2 = at or below 5% alert sent. Resets on charger.
    private var lowStage = 0
    private var browserTimer: Timer?
    private var browserTick = 0

    init() {
        // Starts empty: no sample notifications, no sample media, AI tools idle until a hook reports.
        let now = Date()
        ai = [
            AITool(id: "codex", name: "Codex", symbol: "terminal", state: .idle,
                   detail: "Ready", updated: now, bundleID: "com.openai.codex"),
            AITool(id: "claude", name: "Claude", symbol: "sparkles", state: .idle,
                   detail: "Ready", updated: now, bundleID: "com.anthropic.claudefordesktop"),
            AITool(id: "t3", name: "T3 Code", symbol: "square.stack.3d.up", state: .idle,
                   detail: "Ready", updated: now, bundleID: "com.t3tools.t3code"),
        ]
        startStats()
    }

    // MARK: - Derived layout

    var aiPlacement: AIPlacement {
        // No media: the player row goes away and the AI activity list sits in the notifications.
        if media == nil { return emptyLayout == .notifOnly ? .hidden : .inline }
        return .rightPanel
    }

    /// The player row only takes space while something is playing.
    var playerRowH: CGFloat { media == nil ? 0 : AppModel.playerH }

    /// Which display a push bubble goes to. Messaging bubbles only show on extended displays.
    /// Other pop-ups show on the main display only while it is the active one; extended displays always get them.
    func showsBubble(_ item: NotifItem, on display: CGDirectDisplayID) -> Bool {
        let isMain = display == CGMainDisplayID()
        if item.supportsMarkRead { return !isMain }
        return !isMain || display == activeDisplay
    }

    func bubbles(on display: CGDirectDisplayID, in list: [NotifItem]) -> [NotifItem] {
        list.filter { showsBubble($0, on: display) }
    }

    var rightAIVisible: Bool { mode == .expanded && aiPlacement == .rightPanel && aiOpen }

    /// Island size factor for a display. A 1920-point-wide display is 1.0; wider ones get a bigger island, within limits.
    static let scaleBaseWidth: CGFloat = 1920

    func uiScale(for display: CGDirectDisplayID) -> CGFloat {
        let width = CGDisplayBounds(display).width
        guard width > 0 else { return 1 }
        return min(max(width / AppModel.scaleBaseWidth, 0.8), 1.4)
    }

    /// Opens or closes the AI column with the same animation as the island's size, so both move together.
    func setAIOpen(_ open: Bool) {
        withAnimation(.easeInOut(duration: IslandController.animDuration)) { aiOpen = open }
    }

    var monitorRowH: CGFloat { monitorOpen ? AppModel.monitorH : 0 }

    /// Max height of the scrollable notification list so the whole island stays within 25% of the display.
    var listMax: CGFloat {
        max(80, maxHeight - AppModel.headerH - playerRowH - monitorRowH - AppModel.bottomPad)
    }

    /// The list always fills the space under the player, so the open island runs down to its cap
    /// and the notifications scroll inside it.
    /// Height the list takes when open. Its layout never changes; only the island's height does.
    var listDisplay: CGFloat { listMax }

    /// Show all off = the island shrinks to header + player (+ monitor) and the list is clipped away.
    func expandedHeight(showAll: Bool) -> CGFloat {
        AppModel.headerH + playerRowH + monitorRowH + AppModel.bottomPad + (showAll ? listDisplay : 0)
    }

    var islandSize: CGSize { size(mode: mode, showAll: showAll, bubbleCount: bubbles.count) }

    /// Size for a given mode, Show all and bubble count. The window resizes to this before SwiftUI animates.
    func size(mode: IslandMode, showAll: Bool, bubbleCount: Int) -> CGSize {
        switch mode {
        case .idle:
            if bubbleCount == 0 { return CGSize(width: 170, height: 34) }
            let n = CGFloat(min(bubbleCount, AppModel.maxBubbles))
            return CGSize(width: 420, height: n * 62 + (n - 1) * 6)
        case .expanded:
            let aiVisible = aiPlacement == .rightPanel && aiOpen
            let w = AppModel.leftColumnW + (aiVisible ? AppModel.aiColumnW : 0)
            return CGSize(width: w, height: max(120, expandedHeight(showAll: showAll)))
        }
    }

    /// Read notifications are removed for good, so only unread ones are ever listed.
    var visibleItems: [NotifItem] {
        items.filter { !$0.isRead }
    }

    var groups: [NotifGroup] {
        var order: [String] = []
        var buckets: [String: [NotifItem]] = [:]
        for item in visibleItems.sorted(by: { $0.date > $1.date }) {
            let key = item.groupKey
            if buckets[key] == nil { order.append(key); buckets[key] = [] }
            buckets[key]?.append(item)
        }
        return order.compactMap { key in
            guard let arr = buckets[key], let first = arr.first else { return nil }
            return NotifGroup(id: key, app: first.app, bundleID: first.bundleID,
                              title: first.conversation, items: arr)
        }
    }

    var unreadTotal: Int { items.lazy.filter { !$0.isRead }.count }
    var busyCount: Int { ai.filter { $0.state.isBusy }.count }

    // MARK: - Hover / pin

    func setHover(_ on: Bool, display: CGDirectDisplayID? = nil) {
        hovering = on
        if on {
            hideWork?.cancel()
            clearBubbles()
            open(display: display)
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.pinned, !self.hovering else { return }
                self.close()
            }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
    }

    func pin() {
        pinned = true
        hideWork?.cancel()
        clearBubbles()
        open()
    }

    func collapse() {
        pinned = false
        close()
    }

    /// Opening: content and size switch together; the window grows first (see IslandController).
    private func open(display: CGDirectDisplayID? = nil) {
        contentWork?.cancel()
        openedAt = Date()
        if let display {
            expandedDisplay = display
        } else if expandedDisplay == nil {
            expandedDisplay = activeDisplay ?? CGMainDisplayID()
        }
        // Start hidden before anything else changes. mode is observed synchronously (the window is shown from
        // that change), so revealing must already be true then, or the first frame shows the full island (the blink).
        revealing = true
        mode = .expanded
        shownMode = .expanded
        DispatchQueue.main.async { [weak self] in
            withAnimation(.easeInOut(duration: IslandController.openFadeDuration)) { self?.revealing = false }
        }
    }

    /// Closing: the island shrinks first while the expanded content stays visible, then the content is
    /// swapped to the closed pill. Mirrors opening in reverse.
    private func close() {
        mode = .idle
        contentWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.mode == .idle else { return }
            self.shownMode = .idle
            self.expandedDisplay = nil
        }
        contentWork = work
        // The content swap waits for the whole fade (same length as opening), so the content and the glass
        // leave together. Swapping earlier cut the content while the glass was still on screen.
        DispatchQueue.main.asyncAfter(deadline: .now() + IslandController.openFadeDuration + 0.02, execute: work)
    }

    // MARK: - Notifications

    /// Adds the item and shows it as a one-line bubble on the closed pill. The full list still opens on hover.
    /// Notification mode: On shows pop-up bubbles, Off shows none, Mute shows none but counts what arrives.
    enum NotifMode: String, CaseIterable, Identifiable {
        case on = "On", off = "Off", mute = "Mute"
        var id: String { rawValue }
    }

    @Published private(set) var notifMode: NotifMode = .on
    /// Notifications received while in Mute mode.
    @Published private(set) var mutedCount = 0

    /// Closed island in Mute mode with something to count: shows the small counter line.
    var showsMuteCounter: Bool { notifMode == .mute && mutedCount > 0 && mode == .idle }

    func setNotifMode(_ new: NotifMode) {
        guard new != notifMode else { return }
        notifMode = new
        if new == .mute { mutedCount = 0 }
        if new != .on { clearBubbles() }
    }

    /// Shows a system notification once, whether it came from the banner or from the database.
    private func ingestSystemNotification(_ item: NotifItem, fromBanner: Bool = false) {
        // Codex sends its own system notification (thread name as title, reply as body). Its status
        // already comes from the hooks, so skip it here to avoid a duplicate card.
        if item.bundleID == "com.openai.codex" || item.app == "Codex" { return }
        let now = Date()
        recentSystemKeys = recentSystemKeys.filter { now.timeIntervalSince($0.value) < Self.systemDedupeWindow }
        seenSystemKeys = seenSystemKeys.filter { now.timeIntervalSince($0.value) < Self.seenMemory }
        // A banner for something already known is dropped. The database still reports a genuinely new
        // message a few seconds later, so a repeated message is delayed at most, never lost.
        // Banners can end with a bare clock time ("Ryan anjing 0.46") that the database text does not have.
        // Check again without it, so that banner is still recognised as one already seen.
        if fromBanner && (seenSystemKeys[Self.seenKey(item)] != nil || seenWithoutClock(item)) { return }
        // Key on app and message text only: the database gives the group name where the banner gives the sender.
        let key = "\(item.app)\u{1}\(item.text)"
        guard recentSystemKeys[key] == nil else { return }
        recentSystemKeys[key] = now
        rememberSystem(item)
        addNotification(item)
    }

    private func seenWithoutClock(_ item: NotifItem) -> Bool {
        let stripped = item.text.replacingOccurrences(of: #"\s+\d{1,2}[.:]\d{2}\s*$"#, with: "", options: .regularExpression)
        guard stripped != item.text, !stripped.isEmpty else { return false }
        var copy = item
        copy.text = stripped
        return seenSystemKeys[Self.seenKey(copy)] != nil
    }

    private func rememberSystem(_ item: NotifItem) {
        seenSystemKeys[Self.seenKey(item)] = item.date
    }

    private static func seenKey(_ item: NotifItem) -> String {
        "\(item.app)\u{1}\(item.conversation)\u{1}\(item.text)"
    }

    /// Bubble pop-ups animate in faster than open/close, so they land when the macOS banner does.
    static let bubbleDuration: Double = 0.15

    /// `popupOnly` items show as a pop-up bubble only and are not kept in the notification history.
    func addNotification(_ item: NotifItem, popupOnly: Bool = false, quiet: Bool = false) {
        if !popupOnly { items.insert(item, at: 0) }
        if quiet { return }   // restored at launch: list only
        if notifMode == .mute { mutedCount += 1 }
        guard notifMode == .on, mode == .idle else { return }

        // New bubble drops in on top; the stack pushes down. Beyond maxBubbles the oldest goes at once.
        withAnimation(.easeInOut(duration: AppModel.bubbleDuration)) {
            bubbles.insert(item, at: 0)
            while bubbles.count > AppModel.maxBubbles {
                let dropped = bubbles.removeLast()
                bubbleTimers[dropped.id]?.cancel()
                bubbleTimers[dropped.id] = nil
            }
        }

        // Each bubble leaves on its own after 4 seconds, unless it is being hovered.
        scheduleBubbleRemoval(item.id, after: 4)
    }

    private func scheduleBubbleRemoval(_ id: UUID, after seconds: Double) {
        bubbleTimers[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.removeBubble(id)
        }
        bubbleTimers[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func removeBubble(_ id: UUID) {
        bubbleTimers[id]?.cancel()
        bubbleTimers[id] = nil
        withAnimation(.easeInOut(duration: IslandController.animDuration)) {
            bubbles.removeAll { $0.id == id }
        }
    }

    /// Hover pauses a bubble's timer; leaving gives it 2 more seconds.
    func setBubbleHover(_ id: UUID, _ on: Bool) {
        if on {
            bubbleTimers[id]?.cancel()
            bubbleTimers[id] = nil
        } else if bubbles.contains(where: { $0.id == id }) {
            scheduleBubbleRemoval(id, after: 2)
        }
    }

    /// Clear on a bubble: dismiss it and clear the notification from the list.
    func clearBubble(_ item: NotifItem) {
        removeBubble(item.id)
        clear(item.id)
    }

    /// Mark as read on a bubble: dismiss it and mark the message read.
    func markBubbleRead(_ item: NotifItem) {
        removeBubble(item.id)
        markRead(item.id)
    }

    /// Click on a bubble: open its app and dismiss that bubble.
    func openBubble(_ item: NotifItem) {
        AppLauncher.open(bundleID: item.bundleID, name: item.app)
        removeBubble(item.id)
    }

    /// Removes every bubble, e.g. when the island opens.
    func clearBubbles() {
        bubbleTimers.values.forEach { $0.cancel() }
        bubbleTimers.removeAll()
        bubbles.removeAll()
    }

    private func fadeOut(_ ids: [UUID], then action: @escaping () -> Void) {
        ids.forEach { fadingOut.insert($0) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            action()
            ids.forEach { self?.fadingOut.remove($0) }
        }
    }

    func clear(_ id: UUID) {
        fadeOut([id]) { [weak self] in
            self?.items.removeAll { $0.id == id }
        }
    }

    func clear(group key: String) {
        let ids = items.filter { $0.groupKey == key }.map(\.id)
        fadeOut(ids) { [weak self] in
            self?.items.removeAll { ids.contains($0.id) }
        }
    }

    /// "Mark as read all" on a group card: marks every message in that group read and closes them.
    func markGroupRead(_ key: String) {
        let ids = items.filter { $0.groupKey == key && !$0.isRead }.map(\.id)
        guard !ids.isEmpty else { return }
        ids.forEach { removeBubble($0) }
        fadeOut(ids) { [weak self] in
            self?.items.removeAll { ids.contains($0.id) }
        }
    }

    func clearAll() {
        let ids = visibleItems.map(\.id)
        fadeOut(ids) { [weak self] in
            self?.items.removeAll { ids.contains($0.id) }
        }
    }

    /// "Mark as read": shows a "Read" badge for 2 s, then fades the card out and marks it read.
    func markRead(_ id: UUID) {
        guard !readBadge.contains(id),
              let item = items.first(where: { $0.id == id }),
              item.supportsMarkRead else { return }
        readBadge.insert(id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            self.fadeOut([id]) { [weak self] in
                guard let self else { return }
                self.items.removeAll { $0.id == id }
                self.readBadge.remove(id)
            }
        }
    }

    func toggleGroup(_ key: String) {
        if openGroups.contains(key) { openGroups.remove(key) } else { openGroups.insert(key) }
    }

    // MARK: - AI status

    /// Status per tool and per session. The card shows one summary; each finished task notifies with its own room.
    private var aiSessions: [String: [String: AISession]] = [:]
    private static let aiSessionMemory: TimeInterval = 2 * 3600

    @discardableResult
    func updateAI(id: String, state: AIState, detail: String?, room: String? = nil, session: String? = nil) -> Bool {
        guard let idx = ai.firstIndex(where: { $0.id == id }) else { return false }
        let now = Date()
        let key = (session?.isEmpty == false) ? session! : "default"
        var sessions = aiSessions[id] ?? [:]
        let previous = sessions[key]?.state ?? .idle
        var record = sessions[key] ?? AISession(state: .idle, task: "", room: "", updated: now)
        record.state = state
        record.updated = now
        if state == .thinking {
            // A new prompt starts a new task in this session.
            record.task = detail ?? ""
        }
        // The room comes with every event, so a finish still has it after the app was restarted mid-task.
        if let room, !room.isEmpty { record.room = room }
        sessions[key] = record
        // Forget finished sessions after a while, so the list stays small.
        sessions = sessions.filter { $0.value.state.isBusy || $0.value.state == .needsAction
            || now.timeIntervalSince($0.value.updated) < Self.aiSessionMemory }
        aiSessions[id] = sessions
        refreshAI(idx)
        scheduleAIIdle(id, after: state)

        // Completion and "needs action" both notify once per session, on the transition into that state.
        if (state == .done || state == .needsAction) && previous != state {
            let fallback = state == .done ? "Task finished" : "Needs your action"
            let text = [detail, record.task].compactMap { $0 }.first { !$0.isEmpty } ?? fallback
            let toolName = ai[idx].name
            let room = record.room.isEmpty ? toolName : record.room
            let title = room == toolName ? toolName : "\(toolName) · \(room)"
            let item = NotifItem(app: toolName, bundleID: ai[idx].bundleID, conversation: room,
                                 sender: title, text: text, kind: .ai, aiState: state)
            addNotification(item, popupOnly: true)
        }
        return true
    }

    /// After 5 minutes without a new event, finished sessions are forgotten and the card goes back to idle.
    private var aiIdleWork: [String: DispatchWorkItem] = [:]
    private static let aiIdleDelay: TimeInterval = 5 * 60

    private func scheduleAIIdle(_ id: String, after state: AIState) {
        aiIdleWork[id]?.cancel()
        aiIdleWork[id] = nil
        guard state == .done || state == .error else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.idleAI(id)
        }
        aiIdleWork[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.aiIdleDelay, execute: work)
    }

    private func idleAI(_ id: String) {
        aiIdleWork[id] = nil
        guard var sessions = aiSessions[id], let idx = ai.firstIndex(where: { $0.id == id }) else { return }
        sessions = sessions.filter { $0.value.state.isBusy || $0.value.state == .needsAction }
        aiSessions[id] = sessions
        refreshAI(idx)
    }

    /// The card shows the most urgent session: needs action, then a running one, then the latest finished one.
    private func refreshAI(_ idx: Int) {
        let sessions = Array((aiSessions[ai[idx].id] ?? [:]).values)
        let attention = sessions.filter { $0.state == .needsAction }
        let busy = sessions.filter { $0.state.isBusy }
        let latest = { (list: [AISession]) in list.max { $0.updated < $1.updated } }
        let pick = latest(attention) ?? latest(busy) ?? latest(sessions)
        ai[idx].state = pick?.state ?? .idle
        ai[idx].task = pick?.task ?? ""
        ai[idx].room = pick?.room ?? ""
        ai[idx].count = busy.count
        ai[idx].updated = Date()
    }

    // MARK: - Media (demo state; wire to a real source later)

    func setMedia(_ newValue: MediaState?) { media = newValue }

    /// Current playback position, extrapolated from the last update while playing.
    func elapsed(at date: Date) -> Double {
        guard let m = media else { return 0 }
        guard m.playing else { return m.elapsed }
        let now = m.elapsed + date.timeIntervalSince(m.updated)
        return m.duration > 0 ? min(m.duration, now) : now
    }

    /// Play/pause the video in the browser; the island updates optimistically, then re-reads the real state.
    func togglePlay() {
        guard var m = media else { return }
        let now = Date()
        m.elapsed = elapsed(at: now)
        m.updated = now
        m.playing.toggle()
        media = m
        holdSync()
        NowPlaying.send(["togglePlayPause"])
        scheduleBrowserSync()
    }

    func seek(by delta: Double) {
        guard var m = media else { return }
        let now = Date()
        let target = elapsed(at: now) + delta
        m.elapsed = max(0, m.duration > 0 ? min(m.duration, target) : target)
        m.updated = now
        media = m
        holdSync()
        NowPlaying.send(["seek", String(format: "%.2f", m.elapsed)])
        scheduleBrowserSync()
    }

    /// Previous or next track, for songs. Videos and podcasts use seek(by:) instead.
    func skipTrack(forward: Bool) {
        guard media != nil else { return }
        NowPlaying.send([forward ? "next" : "previous"])
        scheduleBrowserSync()
    }

    // MARK: - Browser sync

    private var browserBusy = false
    private var idleReads = 0
    private var lastBrowserError: String?

    /// Reads what macOS reports as Now Playing (title, position, length, play state, artwork) into the player.
    /// Nothing reported keeps the last item on screen.
    func syncFromBrowser() {
        guard !browserBusy else { return }
        browserBusy = true
        NowPlaying.read { [weak self] state in
            guard let self else { return }
            self.browserBusy = false
            self.media?.muted = SystemAudio.isMuted()   // the system can change mute outside the island
            if let state {
                self.idleReads = 0
                self.applyMedia(state)
            } else {
                // Nothing reported. Wait a few reads (about 1.5 s) so a tab switch doesn't flicker the card.
                self.idleReads += 1
                if self.idleReads >= 3, self.media != nil, Date() >= self.controlHoldUntil {
                    self.media = nil
                }
            }
        }
    }

    /// Writes new Now Playing data only when something changed, so an unchanged poll doesn't re-render.
    /// Right after a control, the optimistic state stays on screen; a read that is still catching up
    /// would otherwise flip play/pause and the artwork back for a moment.
    private func holdSync() {
        controlHoldUntil = Date().addingTimeInterval(1.5)
    }

    private func applyMedia(_ next: MediaState) {
        guard Date() >= controlHoldUntil else { return }
        var next = next
        next.muted = SystemAudio.isMuted()
        // Keep the artwork on screen if this read came back without one.
        if next.artworkPath == nil { next.artworkPath = media?.artworkPath }
        if let current = media, current.title == next.title, current.artist == next.artist,
           current.playing == next.playing, current.elapsed == next.elapsed,
           current.duration == next.duration, current.artworkPath == next.artworkPath {
            return
        }
        media = next
    }

    private func scheduleBrowserSync() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.syncFromBrowser()
        }
    }

    private func handleBrowserResult(_ result: String) {
        // Active tab has no video: keep the last video shown, so the player doesn't go blank
        // when you switch to another tab.
        if result == "none" { return }
        if result.hasPrefix("error") {
            if result != lastBrowserError {
                NSLog("PeekDown browser control: %@", result)
                lastBrowserError = result
            }
            return
        }
        // "playing|paused|<cur>|<duration>|<artwork>|<muted>|<title>" with title last, since it may contain "|".
        let parts = result.split(separator: "|", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 6, parts[0] == "playing" || parts[0] == "paused" else { return }

        var title = parts[5].replacingOccurrences(of: " - YouTube", with: "")
        if title.isEmpty { title = "Browser video" }
        let next = MediaState(title: title,
                              artist: "Browser video",
                              app: "Browser",
                              playing: parts[0] == "playing",
                              elapsed: Double(parts[1]) ?? 0,
                              duration: Double(parts[2]) ?? 0,
                              artworkPath: parts[3].isEmpty ? nil : parts[3],
                              isTrack: MediaState.looksLikeTrack(bundleID: nil, app: "Browser", title: title),
                              muted: parts[4] == "1")
        // Skip the write when nothing changed (a paused video, for example), so the island doesn't re-render.
        if let current = media, current.title == next.title, current.playing == next.playing,
           current.elapsed == next.elapsed, current.duration == next.duration,
           current.artworkPath == next.artworkPath, current.muted == next.muted {
            return
        }
        media = next
    }

    /// Mute is applied in the browser; the icon flips right away.
    /// Mutes the Mac's own output (speakers), not the browser. The icon shows the real system state.
    func toggleMute() {
        let wanted = !SystemAudio.isMuted()
        SystemAudio.setMuted(wanted)
        media?.muted = SystemAudio.isMuted()
    }

    /// Polls Now Playing twice a second while the island is open, and once a second while it is closed,
    /// so a track change shows up at once when the island opens.
    func pollBrowser() {
        browserTick += 1
        if mode != .expanded && browserTick % 2 != 0 { return }
        syncFromBrowser()
    }

    // MARK: - Monitoring

    private func startStats() {
        // Do Not Disturb on -> notifications Off, Do Not Disturb off -> On.
        dndWatcher = DNDWatcher { [weak self] enabled in self?.setNotifMode(enabled ? .off : .on) }
        dndWatcher?.start()

        // WhatsApp and other apps' notifications, read from the Notification Center database.
        // Banners come first (about half a second after delivery); the database follows a few seconds later.
        bannerWatcher = BannerWatcher { [weak self] item in self?.ingestSystemNotification(item, fromBanner: true) }
        bannerWatcher?.start()
        ncReader = NotificationCenterReader { [weak self] item, delivery in
            guard let self else { return }
            switch delivery {
            case .new: self.ingestSystemNotification(item)
            case .restored:
                self.rememberSystem(item)
                self.addNotification(item, quiet: true)
            case .remembered: self.rememberSystem(item)
            }
        }
        ncReader?.start()

        stats = sampler.sample()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            // Timers scheduled on the main run loop fire on the main actor.
            MainActor.assumeIsolated { self?.refreshStats() }
        }
        // Each poll starts a helper process (about 150 ms). Ticks every 0.5 s; pollBrowser decides the rate.
        browserTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollBrowser() }
        }
    }

    private func refreshStats() {
        // Only publish real changes: every @Published write re-renders the whole island.
        let fresh = sampler.sample()
        if fresh != stats { stats = fresh }
        checkBattery(fresh)
        checkPrivacy(fresh)
    }

    /// Alerts when the camera or microphone starts being used. The first reading is only a baseline.
    private func checkPrivacy(_ s: SystemStats.Snapshot) {
        defer { lastCameraInUse = s.cameraInUse; lastMicInUse = s.micInUse }
        guard lastCameraInUse != nil, lastMicInUse != nil else { return }

        if s.cameraInUse && lastCameraInUse == false {
            addSystemAlert("Camera in use", "An app started using your camera.", symbol: "camera.fill", popupOnly: true)
        }
        if s.micInUse && lastMicInUse == false {
            addSystemAlert("Microphone in use", "An app started using your microphone.", symbol: "mic.fill", popupOnly: true)
        }
        if !s.cameraInUse && lastCameraInUse == true {
            addSystemAlert("Camera stopped", "No app is using your camera anymore.", symbol: "camera", popupOnly: true)
        }
        if !s.micInUse && lastMicInUse == true {
            addSystemAlert("Microphone stopped", "No app is using your microphone anymore.", symbol: "mic", popupOnly: true)
        }
    }

    /// Battery alerts: low at 10% and 5% while on battery, and when the charger is connected or removed.
    /// The first reading only sets the baseline, so launching the app never fires an alert.
    private func checkBattery(_ s: SystemStats.Snapshot) {
        guard let level = s.battery else { return }
        guard let wasOnAC = lastOnAC else {
            lastOnAC = s.onAC
            lowStage = level <= 0.05 ? 2 : (level <= 0.10 ? 1 : 0)
            return
        }

        if wasOnAC != s.onAC {
            addBatteryAlert(s.onAC ? "Charger connected" : "Charger disconnected",
                            s.onAC ? "Charging from the power adapter." : "Running on battery now.",
                            symbol: s.onAC ? "battery.100.bolt" : "battery.100")
        }
        lastOnAC = s.onAC

        if s.onAC {
            lowStage = 0               // charging again: the next drop below 10% alerts again
        } else {
            if level <= 0.10 && lowStage < 1 {
                lowStage = 1
                addBatteryAlert("Battery at 10%", "Battery is low. Connect the charger soon.",
                                symbol: "battery.25")
            }
            if level <= 0.05 && lowStage < 2 {
                lowStage = 2
                addBatteryAlert("Battery at 5%", "Battery is almost empty. Connect the charger now.",
                                symbol: "battery.0")
            }
            if level > 0.10 { lowStage = 0 }
        }
    }

    private func addBatteryAlert(_ title: String, _ text: String, symbol: String) {
        addSystemAlert(title, text, symbol: symbol, app: "Battery", popupOnly: true)
    }

    private func addSystemAlert(_ title: String, _ text: String, symbol: String, app: String = "Privacy",
                                popupOnly: Bool = false) {
        var item = NotifItem(app: app, bundleID: nil, conversation: title,
                             sender: title, text: text, kind: .system)
        item.symbol = symbol
        addNotification(item, popupOnly: popupOnly)
    }

}
