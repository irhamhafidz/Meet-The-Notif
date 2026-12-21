import AppKit
import SwiftUI
import Combine

/// Borderless, non-activating panel: it never steals focus from the window you're typing in.
final class IslandPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: false)
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false               // the SwiftUI glass draws its own shadow
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        // No system window animation: macOS would fade or move a copy of the window on its own, on top of the
        // SwiftUI animation, which showed up as a ghost panel offset from the island when it closed.
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Hosts the SwiftUI island and sets the cursor itself. SwiftUI's cursor changes are dropped while the
/// panel isn't key, so the cursor fell back to whatever app was underneath (e.g. the magnifier).
final class IslandHostingView: NSHostingView<IslandSlot> {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.cursorUpdate, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func cursorUpdate(with event: NSEvent) { cursor(for: event).set() }
    override func mouseMoved(with event: NSEvent) { cursor(for: event).set() }

    /// Pointing hand over the island itself, arrow over the transparent margin around it.
    private func cursor(for event: NSEvent) -> NSCursor {
        let p = convert(event.locationInWindow, from: nil)
        let padX: CGFloat = 16      // matches sidePad
        let padBottom: CGFloat = 24 // matches bottomPad
        let island = NSRect(x: padX, y: padBottom, width: bounds.width - padX * 2, height: bounds.height - padBottom)
        return island.contains(p) ? .pointingHand : .arrow
    }
}

/// Places an island panel at the top-center of every display. The full island opens on one display;
/// the other displays keep showing push bubbles.
@MainActor
final class IslandController {
    /// One panel per display.
    private final class Slot {
        let displayID: CGDirectDisplayID
        var screen: NSScreen
        let panel = IslandPanel()
        /// A pending shrink or hide, run once the SwiftUI animation has finished.
        var pending: DispatchWorkItem?

        init(displayID: CGDirectDisplayID, screen: NSScreen, model: AppModel) {
            self.displayID = displayID
            self.screen = screen
            // The window size is driven here (refresh), not by SwiftUI's intrinsic size. Otherwise the
            // hosting view can lag behind the window while the island opens, and the island starts off-centre.
            let hosting = IslandHostingView(rootView: IslandSlot(model: model, displayID: displayID))
            hosting.sizingOptions = []
            hosting.autoresizingMask = [.width, .height]
            panel.contentView = hosting
        }
    }

    private let model: AppModel
    private var slots: [CGDirectDisplayID: Slot] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var pollTimer: Timer?
    private var edgeTimer: Timer?
    /// The display whose top edge opened the island, while it is still open that way.
    private var edgeDisplay: CGDirectDisplayID?
    /// After an edge close, the top edge can't reopen the island until this time, so a pointer that is
    /// still near the top doesn't flash it back open while it is closing.
    private var reopenBlockedUntil = Date.distantPast

    /// Shared with the SwiftUI island so the window and the content move together.
    static let animDuration: Double = 0.3
    /// Opening fade for the glass and its content: shorter than the size animation, so the panel is readable early.
    static let openFadeDuration: Double = 0.36
    /// Opening only: how fast the glass fades in and when the content follows.
    static let openRevealDuration: Double = 0.26

    private let sidePad: CGFloat = 16       // room for the shadow
    private let bottomPad: CGFloat = 24
    private let topGap: CGFloat = 6         // distance below the menu bar

    init(model: AppModel) {
        self.model = model
        syncSlots()

        // Re-layout whenever the model changes (runs after the change is applied).
        model.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshAll() }
            .store(in: &cancellables)

        // Show all and hover open / close are handled before their change lands: the window grows first,
        // so SwiftUI's animation runs inside an already-large window instead of being cut off by a resize.
        model.$showAll
            .sink { [weak self] newValue in self?.refreshAll(showAll: newValue) }
            .store(in: &cancellables)

        model.$mode
            .sink { [weak self] newValue in self?.refreshAll(mode: newValue) }
            .store(in: &cancellables)

        model.$bubbles
            .sink { [weak self] newValue in self?.refreshAll(bubbles: newValue) }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncSlots() }
        }

        // Active-display lookup goes through Accessibility (IPC), so it runs once a second, not twice.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateActive() }
        }
        edgeTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkTopEdges() }
        }
    }

    func show() {
        updateActive()
    }

    static func displayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }

    /// Keeps one panel per connected display, in step with the display setup.
    private func syncSlots() {
        var live: Set<CGDirectDisplayID> = []
        for screen in NSScreen.screens {
            guard let id = Self.displayID(screen) else { continue }
            live.insert(id)
            if let slot = slots[id] {
                slot.screen = screen
            } else {
                slots[id] = Slot(displayID: id, screen: screen, model: model)
            }
        }
        for id in slots.keys.filter({ !live.contains($0) }) {
            slots[id]?.panel.orderOut(nil)
            slots[id] = nil
        }
        if let id = model.expandedDisplay, !live.contains(id) {
            // The display the island was open on is gone: close it.
            model.expandedDisplay = nil
            if model.mode == .expanded { model.collapse() }
        }
        refreshAll(animated: false)
    }

    private func updateActive() {
        let screen = ActiveScreen.current() ?? NSScreen.main ?? NSScreen.screens.first
        let id = screen.flatMap { Self.displayID($0) }
        guard id != model.activeDisplay else { return }
        model.activeDisplay = id
        refreshAll()
    }

    /// Opens the island when the pointer touches the top edge of any display, over the island's width.
    /// It closes again once the pointer is away from both the top edge and the island.
    private func checkTopEdges() {
        let p = NSEvent.mouseLocation
        // Trigger zone: the menu bar and the first few points below it, across the island's width.
        // Trigger width is half the expanded island's width (so the zone is half as wide as the pop-up).
        let expandedWidth = model.size(mode: .expanded, showAll: model.showAll, bubbleCount: 0).width
        let halfZone = expandedWidth / 4
        func inStrip(_ slot: Slot) -> Bool {
            p.y >= slot.screen.visibleFrame.maxY - 8 && abs(p.x - slot.screen.frame.midX) < halfZone
        }

        if model.mode == .idle {
            edgeDisplay = nil
            guard Date() >= reopenBlockedUntil else { return }
            if let slot = slots.values.first(where: inStrip) {
                edgeDisplay = slot.displayID
                model.setHover(true, display: slot.displayID)
            }
        } else if let id = edgeDisplay, let slot = slots[id] {
            if !inStrip(slot) && !slot.panel.frame.insetBy(dx: -24, dy: -24).contains(p) {
                edgeDisplay = nil
                reopenBlockedUntil = Date().addingTimeInterval(1.0)
                model.setHover(false)
            }
        }
    }

    private func refreshAll(animated: Bool = true, mode: IslandMode? = nil,
                            showAll: Bool? = nil, bubbles: [NotifItem]? = nil) {
        for slot in slots.values {
            refresh(slot, animated: animated, mode: mode, showAll: showAll, bubbles: bubbles)
        }
    }

    private func refresh(_ slot: Slot, animated: Bool, mode: IslandMode?,
                         showAll: Bool?, bubbles: [NotifItem]?) {
        let expanded = model.expandedDisplay == slot.displayID
        // The bubbles this display shows. The mute counter goes to the display in use.
        let slotBubbles = model.bubbles(on: slot.displayID, in: bubbles ?? model.bubbles)
        let count = slotBubbles.count
        let visible = expanded || count > 0 || (model.showsMuteCounter && slot.displayID == model.activeDisplay)

        slot.pending?.cancel()
        slot.pending = nil
        let panel = slot.panel

        guard visible else {
            // Keep the window on screen but click-through instead of ordering it out. A window that is shown
            // again after being hidden draws its first frames with a stale layout (visible on bright pages
            // like Grafana). Its content is empty while idle, so nothing shows and clicks pass through.
            panel.ignoresMouseEvents = true
            return
        }
        panel.ignoresMouseEvents = false

        let screen = slot.screen
        if expanded { model.maxHeight = screen.frame.height * 0.5 }
        let base = model.size(mode: expanded ? (mode ?? model.mode) : .idle,
                              showAll: showAll ?? model.showAll,
                              bubbleCount: count)
        // The island is drawn at this display's scale, so the window is scaled the same way.
        let scale = model.uiScale(for: slot.displayID)
        let size = CGSize(width: base.width * scale, height: base.height * scale)
        // Always centred on the display. The AI column widens the island on both sides.
        let islandX = screen.frame.midX - size.width / 2
        let top = screen.visibleFrame.maxY - topGap

        let frame = NSRect(
            x: islandX - sidePad,
            y: top - size.height - bottomPad,
            width: size.width + sidePad * 2,
            height: size.height + bottomPad
        )
        if !panel.frame.equalTo(frame) {
            // The SwiftUI island animates its own height over animDuration. The window must not lag behind it:
            // grow immediately, shrink only after the animation has finished.
            let growing = frame.height > panel.frame.height || frame.width > panel.frame.width
            if !animated || growing || !panel.isVisible {
                panel.setFrame(frame, display: false)
            } else {
                let work = DispatchWorkItem { [weak panel] in panel?.setFrame(frame, display: false) }
                slot.pending = work
                DispatchQueue.main.asyncAfter(deadline: .now() + IslandController.animDuration + 0.02, execute: work)
            }
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}
