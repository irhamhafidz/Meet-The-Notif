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
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Hosts the SwiftUI island and sets the cursor itself. SwiftUI's cursor changes are dropped while the
/// panel isn't key, so the cursor fell back to whatever app was underneath (e.g. the magnifier).
final class IslandHostingView: NSHostingView<IslandView> {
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

/// Places the island at the top-center of the display you're working on and keeps it there.
@MainActor
final class IslandController {
    private let model: AppModel
    private let panel = IslandPanel()
    private var screen: NSScreen?
    private var cancellables = Set<AnyCancellable>()
    private var pollTimer: Timer?
    private var edgeTimer: Timer?
    private var edgeOpened = false
    /// After an edge close, the top edge can't reopen the island until this time, so a pointer that is
    /// still near the top doesn't flash it back open while it is closing.
    private var reopenBlockedUntil = Date.distantPast

    /// Shared with the SwiftUI island so the window and the content move together.
    static let animDuration: Double = 0.3
    private var shrinkWork: DispatchWorkItem?

    private let sidePad: CGFloat = 16       // room for the shadow
    private let bottomPad: CGFloat = 24
    private let topGap: CGFloat = 6         // distance below the menu bar

    init(model: AppModel) {
        self.model = model
        // The window size is driven here (refreshFrame), not by SwiftUI's intrinsic size. Otherwise the
        // hosting view can lag behind the window while the island opens, and the island starts off-centre.
        let hosting = IslandHostingView(rootView: IslandView(model: model))
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        // Re-layout whenever the model changes (runs after the change is applied).
        model.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshFrame() }
            .store(in: &cancellables)

        // Show all is handled before its change lands: the window grows first, so SwiftUI's
        // animation runs inside an already-large window instead of being cut off by a resize.
        model.$showAll
            .sink { [weak self] newValue in self?.refreshFrame(showAll: newValue) }
            .store(in: &cancellables)

        // Hover open / close gets the same treatment: the window grows before the island animates.
        model.$mode
            .sink { [weak self] newValue in self?.refreshFrame(mode: newValue) }
            .store(in: &cancellables)

        model.$bubbles
            .sink { [weak self] newValue in self?.refreshFrame(bubbleCount: newValue.count) }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.followActiveScreen(force: true) }
        }

        // Active-display lookup goes through Accessibility (IPC), so it runs once a second, not twice.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.followActiveScreen() }
        }
        edgeTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkTopEdge() }
        }
    }

    func show() {
        followActiveScreen(force: true)
        panel.orderFrontRegardless()
    }

    /// Opens the island when the pointer touches the top edge of the active display, over the island's
    /// width. It closes again once the pointer is away from both the top edge and the island.
    private func checkTopEdge() {
        guard let screen else { return }
        let p = NSEvent.mouseLocation
        // Trigger zone: the menu bar and the first few points below it, across the island's width.
        // Trigger width is half the expanded island's width (so the zone is half as wide as the pop-up).
        let expandedWidth = model.size(mode: .expanded, showAll: model.showAll, bubbleCount: 0).width
        let halfZone = expandedWidth / 4
        let inStrip = p.y >= screen.visibleFrame.maxY - 8 && abs(p.x - screen.frame.midX) < halfZone

        if model.mode == .idle {
            edgeOpened = false
            if inStrip && Date() >= reopenBlockedUntil {
                edgeOpened = true
                model.setHover(true)
            }
        } else if edgeOpened && !inStrip && !panel.frame.insetBy(dx: -24, dy: -24).contains(p) {
            edgeOpened = false
            reopenBlockedUntil = Date().addingTimeInterval(1.0)
            model.setHover(false)
        }
    }

    private func followActiveScreen(force: Bool = false) {
        guard let target = ActiveScreen.current() ?? NSScreen.main ?? NSScreen.screens.first else { return }
        if force || target != screen {
            screen = target
            refreshFrame(animated: !force)
        }
    }

    private func refreshFrame(animated: Bool = true, mode: IslandMode? = nil,
                              showAll: Bool? = nil, bubbleCount: Int? = nil) {
        guard let screen else { return }
        model.maxHeight = screen.frame.height * 0.5

        let size = model.size(mode: mode ?? model.mode,
                              showAll: showAll ?? model.showAll,
                              bubbleCount: bubbleCount ?? model.bubbles.count)
        // Always centred on the display. The AI column widens the island on both sides.
        let anchorWidth = size.width
        let islandX = screen.frame.midX - anchorWidth / 2
        let top = screen.visibleFrame.maxY - topGap

        let frame = NSRect(
            x: islandX - sidePad,
            y: top - size.height - bottomPad,
            width: size.width + sidePad * 2,
            height: size.height + bottomPad
        )
        guard !panel.frame.equalTo(frame) else { return }

        // The SwiftUI island animates its own height over animDuration. The window must not lag behind it:
        // grow immediately, shrink only after the animation has finished.
        shrinkWork?.cancel()
        let growing = frame.height > panel.frame.height || frame.width > panel.frame.width
        if !animated || growing || !panel.isVisible {
            panel.setFrame(frame, display: true)
        } else {
            let work = DispatchWorkItem { [weak self] in self?.panel.setFrame(frame, display: true) }
            shrinkWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + IslandController.animDuration + 0.02, execute: work)
        }
    }
}
