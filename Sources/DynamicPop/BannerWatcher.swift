import AppKit
import ApplicationServices

/// Reads Notification Center banners from the Accessibility tree as soon as they appear.
/// Much faster than the notification database, which is written a few seconds after delivery.
///
/// Needs Accessibility permission for PeekDown. The layout is private: a banner is a group inside the
/// "Notification Center" window whose description reads "App, Title, Body", with the title and body as
/// static text children. If macOS changes that layout, this watcher stops finding banners.
@MainActor
final class BannerWatcher {
    private static let ncBundleID = "com.apple.notificationcenterui"
    private static let maxDepth = 6

    private let onNew: (NotifItem) -> Void
    private var timer: Timer?
    private var pid: pid_t?
    /// Banner key -> how many copies were on screen at the last poll.
    private var previous: [String: Int] = [:]
    /// Accessibility events from Notification Center wake a scan straight away (no waiting for a timer tick).
    private var observer: AXObserver?
    private var observedPID: pid_t?
    private var pendingPoll: DispatchWorkItem?
    private var primed = false

    init(onNew: @escaping (NotifItem) -> Void) {
        self.onNew = onNew
    }

    func start() {
        // Asks the user once; shows the system prompt that points to the Accessibility settings.
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            NSLog("PeekDown: Accessibility permission is off, so banners are read from the database only.")
        }
        // Fallback tick in case an event is missed; the observer does most of the work.
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        observer = nil
    }

    // MARK: - Observer

    private func observe(_ pid: pid_t) {
        guard observedPID != pid else { return }
        observer = nil

        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let watcher = Unmanaged<BannerWatcher>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { watcher.schedulePoll() }
        }
        var created: AXObserver?
        guard AXObserverCreate(pid, callback, &created) == .success, let obs = created else { return }

        let app = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let events = [kAXWindowCreatedNotification, kAXLayoutChangedNotification,
                      kAXFocusedWindowChangedNotification] as [CFString]
        for event in events {
            AXObserverAddNotification(obs, app, event, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
        observedPID = pid
    }

    /// Layout events can arrive in bursts while a banner animates, so scans are merged within 10 ms.
    private func schedulePoll() {
        guard pendingPoll == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pendingPoll = nil
                self?.poll()
            }
        }
        pendingPoll = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: work)
    }

    // MARK: - Polling

    private func poll() {
        guard AXIsProcessTrusted() else { return }
        guard let pid = notificationCenterPID() else { return }
        observe(pid)

        let app = AXUIElementCreateApplication(pid)
        var current: [String: (count: Int, item: NotifItem)] = [:]
        for window in children(app, kAXWindowsAttribute as String) where stringAttr(window, kAXTitleAttribute as String) == "Notification Center" {
            collectBanners(window, depth: 0) { item in
                let key = Self.key(for: item)
                current[key] = ((current[key]?.count ?? 0) + 1, item)
            }
        }

        // The first poll only records what is already on screen, so old banners don't pop up at launch.
        if !primed {
            primed = true
            previous = current.mapValues { $0.count }
            return
        }

        // Emit only copies that were not on screen at the last poll.
        for (key, entry) in current {
            let before = previous[key] ?? 0
            if entry.count > before {
                for _ in 0..<(entry.count - before) {
                    onNew(entry.item)
                }
            }
        }
        previous = current.mapValues { $0.count }
    }

    private func notificationCenterPID() -> pid_t? {
        if let pid, NSRunningApplication(processIdentifier: pid) != nil { return pid }
        let found = NSRunningApplication.runningApplications(withBundleIdentifier: Self.ncBundleID).first?.processIdentifier
        pid = found
        return found
    }

    // MARK: - Tree walking

    private func collectBanners(_ element: AXUIElement, depth: Int, found: (NotifItem) -> Void) {
        if depth > Self.maxDepth { return }
        if stringAttr(element, kAXRoleAttribute as String) == "AXGroup",
           let description = stringAttr(element, kAXDescriptionAttribute as String),
           let item = Self.parse(description: description, texts: staticTexts(element)) {
            found(item)
            return
        }
        for child in children(element, kAXChildrenAttribute as String) {
            collectBanners(child, depth: depth + 1, found: found)
        }
    }

    private func staticTexts(_ element: AXUIElement) -> [String] {
        children(element, kAXChildrenAttribute as String).compactMap { child in
            stringAttr(child, kAXRoleAttribute as String) == "AXStaticText" ? stringAttr(child, kAXValueAttribute as String) : nil
        }
    }

    /// "WhatsApp, Me-selaw, Hello" -> app "WhatsApp". Title and body come from the static texts.
    static func parse(description: String, texts: [String]) -> NotifItem? {
        let parts = description.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let app = clean(String(parts[0]))
        guard !app.isEmpty else { return nil }

        let cleaned = texts.map(clean).filter { !$0.isEmpty }
        guard let first = cleaned.first else { return nil }

        // Group message: sender, group name, then the text. Direct message: sender, then the text.
        if cleaned.count >= 3 {
            let group = cleaned[1]
            let body = cleaned.dropFirst(2).joined(separator: " ")
            return NotifItem(app: app, bundleID: nil, conversation: group, sender: first, text: body,
                             date: Date(), kind: .message, group: group)
        }
        let body = cleaned.dropFirst().joined(separator: " ")
        return NotifItem(app: app, bundleID: nil, conversation: first, sender: first, text: body,
                         date: Date(), kind: .message)
    }

    static func key(for item: NotifItem) -> String {
        "\(item.app)\u{1}\(item.conversation)\u{1}\(item.text)"
    }

    // MARK: - AX helpers

    private func children(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return [] }
        return (value as? [AXUIElement]) ?? []
    }

    private func stringAttr(_ element: AXUIElement, _ attribute: String?) -> String? {
        guard let attribute else { return nil }
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    /// Removes the left-to-right/right-to-left marks WhatsApp puts in front of names.
    private static func clean(_ value: String) -> String {
        // U+202F is the narrow no-break space WhatsApp puts after the "~" of unsaved contacts. The database
        // reader turns it into a plain space, so it must match here too or the same message looks different.
        let scalars = value.unicodeScalars
            .filter { $0 != "\u{200E}" && $0 != "\u{200F}" }
            .map { $0 == "\u{202F}" ? " " as Unicode.Scalar : $0 }
        var text = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        // The Notification Center panel appends when the message arrived: "12m ago", "2 minutes ago", "just now",
        // or an absolute "Yesterday, 22.14" / "Mon, 22:14". That label is not part of the message, and the
        // database text does not have it, so it must go before the message is compared with the database.
        text = text.replacingOccurrences(
            of: #"\s*(\d+\s*(s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days|w|wk|wks|week|weeks)\s+ago|just now)\s*$"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(
            of: #"\s*\b(yesterday|today|kemarin|hari ini|mon|tue|wed|thu|fri|sat|sun|monday|tuesday|wednesday|thursday|friday|saturday|sunday|senin|selasa|rabu|kamis|jumat|sabtu|minggu)\b\s*,?\s*\d{1,2}[.:]\d{2}\s*$"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
