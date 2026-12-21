import SwiftUI
import AppKit

// MARK: - Root

/// Root of each display's panel: the full island on the display it opened on, closed pill elsewhere.
struct IslandSlot: View {
    @ObservedObject var model: AppModel
    let displayID: CGDirectDisplayID

    var body: some View {
        IslandView(model: model, bubblesOnly: model.expandedDisplay != displayID, displayID: displayID)
    }
}

struct IslandView: View {
    @ObservedObject var model: AppModel
    /// Other displays: always the closed state, so only the push bubbles (and mute counter) show.
    var bubblesOnly = false
    var displayID: CGDirectDisplayID?

    /// Bubbles this display shows. The open island shows the full list.
    private var bubbles: [NotifItem] {
        guard bubblesOnly, let displayID else { return model.bubbles }
        return model.bubbles(on: displayID, in: model.bubbles)
    }

    var body: some View {
        let mode: IslandMode = bubblesOnly ? .idle : model.mode
        let bubbles = self.bubbles
        let size = bubblesOnly
            ? model.size(mode: .idle, showAll: model.showAll, bubbleCount: bubbles.count)
            : model.islandSize
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                Glass(radius: mode == .expanded ? 26 : size.height / 2)
                    // Closed with no bubbles: the glass fades out quickly as the island starts to close,
                    // so no empty box lingers while the shrink finishes.
                    .opacity(mode == .idle && bubbles.isEmpty && !model.showsMuteCounter ? 0 : 1)
                    .opacity(model.revealing ? 0 : 1)
                    .animation(.easeOut(duration: IslandController.openRevealDuration), value: model.revealing)
                    // Opening: the glass grows on the island's curve. A nil animation here would also stop the
                    // glass from animating its size, so it snapped to full size (the one-frame blink).
                    // Closing stays quick.
                    .animation(mode == .expanded
                               ? .easeInOut(duration: IslandController.animDuration)
                               : .easeInOut(duration: IslandController.openFadeDuration), value: mode)
                // Content is clipped to the animated height, so the list is revealed as the island grows.
                content
                    .frame(width: size.width, height: size.height, alignment: .top)
                    .clipped()
            }
            .frame(width: size.width, height: size.height)
            .simultaneousGesture(aiSwipe)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Closing: the whole island fades out in one quick step, glass and content together, instead of the
        // glass shrinking while the boxes fade on their own. shownMode still shows the expanded content until
        // the close finishes, which is what keeps it fading in one piece.
        .opacity(mode == .idle && model.shownMode == .expanded && !bubblesOnly ? 0 : 1)
        .animation(.easeInOut(duration: IslandController.openFadeDuration), value: mode)
        .scaleEffect(displayID.map { model.uiScale(for: $0) } ?? 1, anchor: .top)
        .animation(.easeInOut(duration: IslandController.animDuration), value: mode)
        // Idle size changes are bubble pop-ups, which use the faster duration; open/close keep animDuration.
        .animation(.easeInOut(duration: mode == .idle ? AppModel.bubbleDuration : IslandController.animDuration),
                   value: size)
        .animation(.easeInOut(duration: 0.25), value: model.monitorOpen)
    }

    @ViewBuilder private var content: some View {
        // shownMode lags behind mode while closing, so the content shrinks with the island.
        switch bubblesOnly ? .idle : model.shownMode {
        case .idle: IdleView(model: model, bubbles: bubbles)
        case .expanded:
            // Closing: the text fades out quickly while the glass keeps shrinking, so no title is left behind.
            ExpandedView(model: model)
                .opacity(model.mode == .expanded && !model.revealing ? 1 : 0)
                // Opening: the background grows first and the content fades in after it, so text never leads the glass.
                .animation(model.revealing ? nil : .easeIn(duration: 0.18).delay(0.10), value: model.revealing)
                // Opening: the content uses the same duration and curve as the glass, with no delay, so the
                // boxes arrive together with the background. Closing stays quick (no leftover text).
                .animation(model.mode == .expanded ? nil : .easeInOut(duration: IslandController.openFadeDuration), value: model.mode)
        }
    }

    /// Swipe right to open the AI column, swipe left to close it.
    private var aiSwipe: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                guard model.mode == .expanded, model.aiPlacement == .rightPanel else { return }
                if value.translation.width > 40 { model.setAIOpen(true) }
                if value.translation.width < -40 { model.setAIOpen(false) }
            }
    }
}

/// Dark crystal glass with a warm top reflection and a faint green edge.
struct Glass: View {
    var radius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            // A solid base instead of .ultraThinMaterial: live blur over a playing video is re-computed every frame.
            shape.fill(Color(white: 0.13).opacity(0.92))
            shape.fill(Color.black.opacity(0.5))
            shape.fill(LinearGradient(colors: [Theme.warm.opacity(0.16), Theme.warm.opacity(0)],
                                      startPoint: .topLeading, endPoint: .center))
            shape.fill(LinearGradient(colors: [Theme.accent.opacity(0.07), .clear],
                                      startPoint: .bottomTrailing, endPoint: .center))
            shape.strokeBorder(
                LinearGradient(colors: [.white.opacity(0.38), .white.opacity(0.06), .white.opacity(0.16)],
                               startPoint: .top, endPoint: .bottom),
                lineWidth: 1)
        }
        // No drop shadow: it is re-blurred on every frame of the open/close animation, and the window has no
        // system shadow to fall back on, so this is the heaviest part of the animation.
    }
}

// MARK: - Idle

struct IdleView: View {
    @ObservedObject var model: AppModel
    /// The bubbles this display shows (see AppModel.bubbles(on:in:)).
    var bubbles: [NotifItem]

    var body: some View {
        if !bubbles.isEmpty {
            BubbleStack(model: model, items: bubbles)
        } else if model.showsMuteCounter {
            muteCounter
        } else {
            // The closed pill is hidden; the island opens when the pointer reaches the top edge.
            pill.opacity(0)
        }
    }

    /// Mute mode: a small line showing how many notifications came in.
    private var muteCounter: some View {
        Text("\(model.mutedCount) new notifications")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white.opacity(0.8))
            .lineLimit(1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var pill: some View {
        HStack(spacing: 8) {
            PulseDot(color: model.busyCount > 0 ? Theme.accent : .white.opacity(0.4),
                     active: model.busyCount > 0)
            Text("\(model.unreadTotal)")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
            if model.busyCount > 0 {
                Text("\(model.busyCount) AI")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { model.pin() }
    }
}

/// Status dot. Pulses while `active`; driven by TimelineView so it needs no @State.
/// Recent notifications stacked downward under the closed pill (newest on top, max 5).
struct BubbleStack: View {
    @ObservedObject var model: AppModel
    let items: [NotifItem]

    var body: some View {
        VStack(spacing: 6) {
            ForEach(items) { item in
                HStack(alignment: .center, spacing: 8) {
                    BubbleView(item: item)
                    // Push notifications are plain: no close button, no Mark as read. Just the time.
                    Text(NotifTime.label(item))
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.45))
                        .lineLimit(1)
                        .fixedSize()
                }
                .padding(.trailing, 10)
                .frame(height: 62)
                .background(NotifBox())
                .contentShape(Rectangle())
                .onTapGesture { model.openBubble(item) }
                // Hovering pauses this bubble's timer; leaving restarts it.
                .onHover { model.setBubbleHover(item.id, $0) }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// One-line preview of a new notification.
struct BubbleView: View {
    let item: NotifItem

    /// Same layout as the notification card in the open list: avatar, sender, time, text.
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            ItemAvatar(item: item, size: 30)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.sender)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Spacer(minLength: 0)
                }
                if let group = item.group {
                    Text(group)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                if let status = item.aiStatusLabel {
                    Text(status.text)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(status.color)
                        .lineLimit(1)
                } else {
                    Text(item.text)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct PulseDot: View {
    var color: Color
    var active: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !active)) { context in
            let phase = active
                ? (sin(context.date.timeIntervalSinceReferenceDate * .pi / 0.9) + 1) / 2   // 0...1, ~0.9 s cycle
                : 0
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .scaleEffect(1 + 0.35 * phase)
                .opacity(active ? 0.6 + 0.4 * phase : 0.7)
        }
    }
}

// MARK: - Expanded

struct ExpandedView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                if model.media != nil {
                    PlayerRow(model: model)
                }
                Header(model: model)
                if model.monitorOpen {
                    MonitorRow(stats: model.stats)
                }
                // The list is always laid out at full height. Only the island's clipped height changes,
                // so it is revealed or hidden without any reflow or jump.
                NotificationList(model: model)
                    .opacity(model.showAll ? 1 : 0)
                    .animation(.easeInOut(duration: IslandController.animDuration), value: model.showAll)
            }
            .padding(.bottom, AppModel.bottomPad)
            .frame(width: AppModel.leftColumnW)

            if model.rightAIVisible {
                AIPanel(model: model)
                    .frame(width: AppModel.aiColumnW)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        // Leaving the open island collapses it (unless pinned).
        .onHover { model.setHover($0) }
    }
}

struct Header: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Text("Notifications")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
            Text("\(model.unreadTotal)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
            Spacer()
            IconButton(symbol: "gauge.with.needle", active: model.monitorOpen) { model.monitorOpen.toggle() }
            NotifModeMenu(model: model)
            GlassButton(title: "Clear all") { model.clearAll() }
            HStack(spacing: 6) {
                Text("Show all")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.7))
                PillSwitch(isOn: $model.showAll)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: AppModel.headerH)
    }
}

/// Dropdown for the notification mode: On (bubbles), Off (no bubbles), Mute (no bubbles, counter only).
struct NotifModeMenu: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Menu {
            ForEach(AppModel.NotifMode.allCases) { option in
                Button {
                    model.setNotifMode(option)
                } label: {
                    if option == model.notifMode {
                        Label(option.rawValue, systemImage: "checkmark")
                    } else {
                        Text(option.rawValue)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(model.notifMode.rawValue)
                    .font(.system(size: 11, weight: .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Capsule().fill(.white.opacity(0.10)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

struct NotificationList: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 8) {
                if model.groups.isEmpty {
                    Text("All caught up")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.5))
                        .padding(.vertical, 24)
                }
                ForEach(model.groups) { group in
                    if group.items.count == 1 {
                        NotifCard(model: model, item: group.items[0])
                    } else {
                        GroupCard(model: model, group: group)
                        if model.openGroups.contains(group.id) {
                            ForEach(group.items) { item in
                                NotifCard(model: model, item: item, indented: true)
                            }
                        }
                    }
                }
                if model.aiPlacement == .inline {
                    InlineAISection(model: model)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            // Natural height of the list, measured before the scroll frame clamps it.
            .background(
                GeometryReader { geo in
                    Color.clear.onChange(of: geo.size.height, initial: true) { _, h in
                        model.listNatural = h
                    }
                }
            )
        }
        .frame(height: model.listMax)
    }
}

struct GroupCard: View {
    @ObservedObject var model: AppModel
    let group: NotifGroup

    private var isOpen: Bool { model.openGroups.contains(group.id) }
    private var fading: Bool { group.items.allSatisfy { model.fadingOut.contains($0.id) } }

    var body: some View {
        HStack(spacing: 10) {
            ItemAvatar(item: group.latest, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(group.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text("\(group.items.count)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Theme.accent))
                }
                // Group chats need the sender's name here; a direct chat already shows it in the title.
                Text(group.latest.group == nil ? group.latest.text : "\(group.latest.sender): \(group.latest.text)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            GlassButton(title: "Mark all as read") { model.markGroupRead(group.id) }
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.5))
                .rotationEffect(.degrees(isOpen ? 90 : 0))
        }
        .padding(14)
        .background(NotifBox())
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) { model.toggleGroup(group.id) }
        }
        .opacity(fading ? 0 : 1)
        .animation(.easeOut(duration: 0.2), value: fading)
    }
}

struct NotifCard: View {
    @ObservedObject var model: AppModel
    let item: NotifItem
    var indented = false

    private var fading: Bool { model.fadingOut.contains(item.id) }
    private var showingRead: Bool { model.readBadge.contains(item.id) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ItemAvatar(item: item, size: indented ? 24 : 30)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.sender)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Spacer(minLength: 0)
                }
                if let group = item.group {
                    Text(group)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                if let status = item.aiStatusLabel {
                    Text(status.text)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(status.color)
                        .lineLimit(1)
                } else {
                    Text(item.text)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(2)
                }
            }
            VStack(alignment: .trailing, spacing: 6) {
                // Cards inside a group don't get their own X: the group's Clear and Mark as read cover them.
                Text(NotifTime.label(item))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
                    .fixedSize()
                // Only cards with no other way out get an X: Mark as read covers WhatsApp, and grouped cards are cleared with the group.
                if !indented && !item.supportsMarkRead {
                    IconButton(symbol: "xmark") { model.clear(item.id) }
                }
                if item.supportsMarkRead {
                    if showingRead {
                        Text("Read")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Theme.accent))
                    } else {
                        GlassButton(title: "Mark as read") { model.markRead(item.id) }
                    }
                }
            }
        }
        .padding(14)
        .padding(.leading, indented ? 14 : 0)
        .background(NotifBox())
        .contentShape(Rectangle())
        .onTapGesture { AppLauncher.open(bundleID: item.bundleID, name: item.app) }
        .opacity(fading ? 0 : (item.isRead ? 0.5 : 1))
        .animation(.easeOut(duration: 0.2), value: fading)
    }
}

struct InlineAISection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("AI activity")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.6))
            ForEach(model.ai) { tool in
                AIRow(tool: tool)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CardBackground())
    }
}

/// Now-playing row: media card on the left, square AI button on the right edge.
struct PlayerRow: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            if model.media == nil {
                // Nothing playing: the AI button fills the row.
                if model.aiPlacement == .rightPanel { AIButton(model: model, fullWidth: true) }
            } else {
                PlayerCard(model: model)
                if model.aiPlacement == .rightPanel { AIButton(model: model) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(height: AppModel.playerH)
    }
}

/// Modeled on the macOS Now Playing widget: artwork, title/artist, transport, progress.
struct PlayerCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        // Ticks twice a second so the progress bar and times move while playing.
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let media = model.media
            let duration = media?.duration ?? 0
            let elapsed = model.elapsed(at: context.date)
            let progress = duration > 0 ? min(1, elapsed / duration) : 0

            HStack(spacing: 14) {
                Artwork(path: media?.artworkPath, symbol: media == nil ? "play.rectangle" : "play.rectangle.fill")
                    .frame(width: 124, height: 70)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top, spacing: 6) {
                        VStack(alignment: .leading, spacing: 1) {
                            MarqueeText(text: media?.title ?? "Nothing playing",
                                        size: 11, weight: .semibold, color: .white,
                                        since: model.openedAt)
                            Text(media?.artist ?? "Play a video or track to see it here")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.55))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "waveform")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.accent)
                            .opacity(media?.playing == true ? 1 : 0.35)
                    }

                    ZStack {
                        HStack(spacing: 26) {
                            if media?.isTrack == true {
                                Button { model.skipTrack(forward: false) } label: { Image(systemName: "backward.fill") }
                                Button { model.togglePlay() } label: {
                                    Image(systemName: media?.playing == true ? "pause.fill" : "play.fill")
                                }
                                Button { model.skipTrack(forward: true) } label: { Image(systemName: "forward.fill") }
                            } else {
                                Button { model.seek(by: -10) } label: { Image(systemName: "gobackward.10") }
                                Button { model.togglePlay() } label: {
                                    Image(systemName: media?.playing == true ? "pause.fill" : "play.fill")
                                }
                                Button { model.seek(by: 10) } label: { Image(systemName: "goforward.10") }
                            }
                        }
                        // One size for all three so the ±10 s buttons match play/pause.
                        .font(.system(size: 15, weight: .medium))

                        HStack {
                            Spacer()
                            Button { model.toggleMute() } label: {
                                Image(systemName: media?.muted == true ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                    .font(.system(size: 11))
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .disabled(media == nil)

                    ProgressLine(progress: progress)

                    HStack {
                        Text(clock(elapsed))
                        Spacer()
                        Text("-" + clock(max(0, duration - elapsed)))
                    }
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
                }
            }
            .padding(10)
            .frame(height: AppModel.playerCardH)
            .background(CardBackground())
        }
    }

    /// Minutes.seconds, e.g. 28.40 — same style as the Now Playing widget.
    private func clock(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        return String(format: "%d.%02d", total / 60, total % 60)
    }
}

struct ProgressLine: View {
    let progress: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.15))
                Capsule().fill(.white.opacity(0.85))
                    .frame(width: geo.size.width * CGFloat(progress))
            }
        }
        .frame(height: 3)
    }
}

/// One line of text that scrolls when it is wider than the space. It starts from the beginning
/// each time `since` changes (the island opens again), after a short pause.
struct MarqueeText: View {
    let text: String
    let size: CGFloat
    let weight: Font.Weight
    let color: Color
    let since: Date

    private let speed: CGFloat = 28        // points per second
    private let gap: CGFloat = 36          // space between repeats
    private let startPause: Double = 1.2   // seconds before scrolling begins

    var body: some View {
        let nsFont = NSFont.systemFont(ofSize: size, weight: weight == .semibold ? .semibold : .regular)
        let textWidth = ceil((text as NSString).size(withAttributes: [.font: nsFont]).width)
        GeometryReader { geo in
            if textWidth > geo.size.width {
                // Only a title that doesn't fit needs the 30 fps clock; short titles stay static.
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let cycle = textWidth + gap
                    let moving = max(0, context.date.timeIntervalSince(since) - startPause)
                    HStack(spacing: gap) {
                        label
                        label
                    }
                    .offset(x: -(CGFloat(moving) * speed).truncatingRemainder(dividingBy: cycle))
                    .frame(width: geo.size.width, alignment: .leading)
                    .clipped()
                }
            } else {
                label
                    .frame(width: geo.size.width, alignment: .leading)
            }
        }
        .frame(height: size + 4)
    }

    private var label: some View {
        Text(text)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(color)
            .fixedSize()
    }
}

/// Artwork image from a file path, or a gradient placeholder with a symbol.
struct Artwork: View {
    let path: String?
    let symbol: String

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 8, style: .continuous) }

    private var placeholder: some View {
        shape
            .fill(LinearGradient(colors: [Theme.warm.opacity(0.9), Theme.accent.opacity(0.7)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(Image(systemName: symbol).font(.system(size: 20)).foregroundStyle(.white))
    }

    var body: some View {
        // Color.clear takes the frame the parent gives, and the image is cropped inside it,
        // so a large source image can't push the layout around.
        Color.clear
            .overlay {
                if let path, path.hasPrefix("http"), let url = URL(string: path) {
                    AsyncImage(url: url) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else {
                            placeholder
                        }
                    }
                } else if let path, let image = ArtworkCache.image(at: path) {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    placeholder
                }
            }
            .clipShape(shape)
    }
}

enum ArtworkCache {
    private static var cache: [String: NSImage] = [:]

    static func image(at path: String) -> NSImage? {
        if let cached = cache[path] { return cached }
        guard let image = NSImage(contentsOfFile: path) else { return nil }
        cache[path] = image
        return image
    }
}

/// Square button at the far right of the player row: opens and closes the AI column.
struct AIButton: View {
    @ObservedObject var model: AppModel
    /// Fills the whole player row (used when nothing is playing) instead of a square.
    var fullWidth = false

    var body: some View {
        Button {
            model.setAIOpen(!model.aiOpen)
        } label: {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            Group {
                if fullWidth {
                    HStack(spacing: 12) {
                        icon
                        Text("AI")
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(.white)
                        busyBadge
                        Spacer(minLength: 0)
                        chevron
                    }
                    .padding(.horizontal, 18)
                    .frame(maxWidth: .infinity, minHeight: AppModel.playerCardH, maxHeight: AppModel.playerCardH)
                } else {
                    VStack(spacing: 6) {
                        icon
                        Text("AI")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(.white)
                        HStack(spacing: 4) {
                            busyBadge
                            chevron
                        }
                    }
                    .frame(width: AppModel.playerCardH, height: AppModel.playerCardH)
                }
            }
            .background(
                shape.fill(LinearGradient(
                    colors: [.white.opacity(model.aiOpen ? 0.22 : 0.13), .white.opacity(0.04)],
                    startPoint: .top, endPoint: .bottom))
            )
            .overlay(
                shape.strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.06)],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.8)
            )
            .clipShape(shape)
            .shadow(color: Theme.accent.opacity(model.busyCount > 0 ? 0.25 : 0), radius: 10)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: fullWidth ? .infinity : nil)
    }

    private var icon: some View {
        Image(systemName: "sparkles")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(
                LinearGradient(colors: [Theme.warm, Theme.accent], startPoint: .top, endPoint: .bottom)
            )
    }

    private var busyBadge: some View {
        Text("\(model.busyCount)")
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .foregroundStyle(.black)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Theme.accent))
    }

    private var chevron: some View {
        Image(systemName: model.aiOpen ? "chevron.left" : "chevron.right")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(.white.opacity(0.6))
    }
}

struct AIPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("AI activity")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
            ForEach(model.ai) { tool in
                AIRow(tool: tool)
            }
            Spacer(minLength: 0)
            Text("Swipe left to close")
                .font(.system(size: 9.5))
                .foregroundStyle(.white.opacity(0.4))
        }
        .padding(12)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.white.opacity(0.03))
        .overlay(alignment: .leading) {
            Rectangle().fill(.white.opacity(0.1)).frame(width: 0.5)
        }
    }
}

struct AIRow: View {
    let tool: AITool

    var body: some View {
        HStack(spacing: 10) {
            AppIconView(bundleID: tool.bundleID, symbol: tool.symbol, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(tool.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(tool.state.isBusy && tool.count > 2 ? "\(tool.count) running" : tool.state.label)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(tool.state.color)
                }
            }
            Spacer(minLength: 0)
            PulseDot(color: tool.state.color, active: tool.state.isBusy)
        }
        .padding(8)
        .background(CardBackground())
    }
}

struct MonitorRow: View {
    let stats: SystemStats.Snapshot

    var body: some View {
        // Each ring gets a fixed column, so the titles under them have room and do not run into each other.
        HStack(spacing: 12) {
            Ring(title: "CPU", value: stats.cpu, label: "\(Int(stats.cpu * 100))%")
                .frame(width: 60)
            Ring(title: "Memory", value: stats.memory, label: "\(Int(stats.memory * 100))%")
                .frame(width: 60)
            Ring(title: stats.charging ? "Charging" : "Battery",
                 value: stats.battery ?? 0,
                 label: stats.battery.map { "\(Int($0 * 100))%" } ?? "—")
                .frame(width: 60)
            KeyboardBacklightButton()
                .frame(width: 60)
            PrivacyStatus(stats: stats)
            BatteryCard(stats: stats)
        }
        .padding(.horizontal, 16)
        .frame(height: AppModel.monitorH)
    }
}

/// Camera and microphone status. Grey and "Not In Use" when idle; highlighted while another app uses them.
struct PrivacyStatus: View {
    let stats: SystemStats.Snapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PrivacyRow(symbol: "camera.fill", title: "Camera", inUse: stats.cameraInUse)
            PrivacyRow(symbol: "mic.fill", title: "Mic", inUse: stats.micInUse)
        }
    }
}

struct PrivacyRow: View {
    let symbol: String
    let title: String
    let inUse: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(inUse ? Theme.warm : .white.opacity(0.3))
                .frame(width: 22, height: 22)
                .background(Circle().fill(.white.opacity(inUse ? 0.14 : 0.06)))
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(inUse ? 0.95 : 0.55))
                Text(inUse ? "In Use" : "Not In Use")
                    .font(.system(size: 9))
                    .foregroundStyle(inUse ? Theme.warm : .white.opacity(0.4))
            }
            .lineLimit(1)
            .fixedSize()
        }
    }
}

/// Battery details next to the battery ring: power source, charging state, and time to full or time left.
struct BatteryCard: View {
    let stats: SystemStats.Snapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Battery")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
            if stats.battery == nil {
                Text("No battery detected")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
            } else {
                Text("Power Source: \(stats.onAC ? "Power Adapter" : "Battery")")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
                // Green when fully charged, orange while it is still charging or on battery.
                Text(statusLine)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isFullyCharged ? Theme.accent : .orange)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CardBackground())
    }

    private var isFullyCharged: Bool {
        stats.fullyCharged || (stats.onAC && (stats.battery ?? 0) >= 1)
    }

    private var statusLine: String {
        if isFullyCharged { return "Fully Charged" }
        if stats.charging {
            return stats.minutesToFull.map { "\(duration($0)) until full" } ?? "Charging, estimating time to full"
        }
        if stats.onAC { return "Plugged in, not charging" }
        return stats.minutesToEmpty.map { "\(duration($0)) remaining" } ?? "On battery, estimating time left"
    }

    private func duration(_ minutes: Int) -> String {
        minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min" : "\(minutes) min"
    }
}

struct Ring: View {
    let title: String
    let value: Double
    let label: String

    var body: some View {
        // Title sits small under the ring, so each ring stays narrow.
        VStack(spacing: 4) {
            ZStack {
                Circle().stroke(.white.opacity(0.12), lineWidth: 5)
                Circle()
                    .trim(from: 0, to: CGFloat(min(max(value, 0), 1)))
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(label)
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
            .frame(width: 46, height: 46)
            Text(title)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(1)
                .fixedSize()
        }
    }
}

// MARK: - Shared pieces

struct CardBackground: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(LinearGradient(colors: [.white.opacity(0.10), .white.opacity(0.04)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.white.opacity(0.10), lineWidth: 0.5)
            )
    }
}

/// Square-cornered notification card in the same dark crystal glass as the island:
/// blurred material, dark tint, warm top reflection, bright top edge.
struct NotifBox: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        shape
            .fill(Color(white: 0.13).opacity(0.92))   // solid, not live blur (see Glass)
            .overlay(shape.fill(Color.black.opacity(0.35)))
            .overlay(
                shape.fill(LinearGradient(colors: [Theme.warm.opacity(0.14), Theme.warm.opacity(0)],
                                          startPoint: .topLeading, endPoint: .center))
            )
            .overlay(
                shape.strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.06)],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.7)
            )
            // No drop shadow here: a blurred shadow on every box is redrawn each frame while the list animates,
            // and that is what made the boxes lag behind the glass over a busy window.
    }
}

/// Small switch: green track when on, knob on the far right when on.
struct PillSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) { isOn.toggle() }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? Theme.accent : .white.opacity(0.18))
                Circle()
                    .fill(.white)
                    .frame(width: 12, height: 12)
                    .padding(2)
            }
            .frame(width: 28, height: 16)
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.18), value: isOn)
    }
}

struct GlassButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(.white.opacity(0.10)))
                .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }
}

struct IconButton: View {
    let symbol: String
    var active = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(active ? Theme.accent : .white.opacity(0.8))
                .frame(width: 24, height: 24)
                .background(Circle().fill(.white.opacity(active ? 0.16 : 0.08)))
        }
        .buttonStyle(.plain)
    }
}

/// Chat messages show the conversation avatar with the app badge; other apps show their own icon.
struct ItemAvatar: View {
    let item: NotifItem
    var size: CGFloat = 30

    var body: some View {
        if item.kind == .message && item.conversation != item.app {
            ZStack(alignment: .bottomTrailing) {
                if let photo = WhatsAppAvatars.image(for: item) {
                    Image(nsImage: photo)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(Circle())
                } else {
                    Circle()
                        .fill(Theme.avatarColor(for: item.conversation))
                        .frame(width: size, height: size)
                        .overlay(
                            Text(item.initials)
                                .font(.system(size: size * 0.38, weight: .semibold))
                                .foregroundStyle(.white)
                        )
                }
                AppIconView(bundleID: item.bundleID, symbol: "bubble.left.fill", size: size * 0.44)
                    .offset(x: 3, y: 3)
            }
        } else {
            // AI notifications show the app's own icon; the sparkle is only the fallback when the app is not installed.
            AppIconView(bundleID: item.bundleID, symbol: item.symbol ?? (item.kind == .ai ? "sparkles" : "app.fill"),
                        size: size)
        }
    }
}

struct AppIconView: View {
    let bundleID: String?
    let symbol: String
    let size: CGFloat

    var body: some View {
        let radius = size * 0.22
        if let image = AppIcons.image(for: bundleID) {
            Image(nsImage: image)
                .resizable()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(.white.opacity(0.14))
                .frame(width: size, height: size)
                .overlay(
                    Image(systemName: symbol)
                        .font(.system(size: size * 0.5))
                        .foregroundStyle(.white)
                )
        }
    }
}

enum AppIcons {
    private static var cache: [String: NSImage] = [:]

    static func image(for bundleID: String?) -> NSImage? {
        guard let id = bundleID else { return nil }
        if let cached = cache[id] { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        cache[id] = image
        return image
    }
}
