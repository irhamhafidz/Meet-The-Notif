import SwiftUI
import AppKit

enum Theme {
    static let accent = Color(red: 0.36, green: 0.92, blue: 0.67)
    static let warm = Color(red: 1.0, green: 0.80, blue: 0.62)

    static func avatarColor(for name: String) -> Color {
        let palette: [Color] = [.teal, .indigo, .pink, .orange, .purple, .mint, .blue]
        let hash = name.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }
}

enum AIState: String {
    case idle, thinking, running, done, error
    case needsAction = "needs_action"

    var label: String {
        switch self {
        case .idle: return "Idle"
        case .thinking: return "Thinking"
        case .running: return "Running"
        case .done: return "Done"
        case .error: return "Error"
        case .needsAction: return "Needs action"
        }
    }

    var color: Color {
        switch self {
        case .idle: return .white.opacity(0.35)
        case .thinking: return .orange
        case .running, .done: return Theme.accent
        case .error: return .red
        case .needsAction: return .yellow
        }
    }

    var isBusy: Bool { self == .thinking || self == .running }
}

struct AITool: Identifiable, Equatable {
    let id: String          // "codex", "claude", "t3"
    let name: String
    let symbol: String
    var state: AIState
    var detail: String
    var updated: Date
    /// The task being worked on, taken from the prompt when it starts. Used as the text of finish notifications.
    var task: String = ""
    /// The room (project folder) the task runs in. Used as the conversation name of finish notifications.
    var room: String = ""
    /// The app's bundle id, so its own icon is shown.
    var bundleID: String? = nil
    /// How many sessions of this tool are thinking or running. Shown as a count when there are more than two.
    var count: Int = 0
}

/// One task (one Claude or Codex session) of an AI tool.
struct AISession: Equatable {
    var state: AIState
    var task: String
    var room: String
    var updated: Date
}

struct MediaState: Equatable {
    var title: String
    var artist: String
    var app: String
    var playing: Bool
    var elapsed: Double = 0          // seconds, as of `updated`
    var duration: Double = 0         // seconds, 0 when unknown
    var artworkPath: String? = nil   // image file path or http(s) URL (e.g. a video thumbnail)
    var isTrack = false              // a song or music video: previous/next buttons instead of ±10 s
    var muted = false
    var updated = Date()

    /// Music apps and music-video titles count as tracks. Podcast apps and plain videos don't.
    static func looksLikeTrack(bundleID: String?, app: String, title: String) -> Bool {
        let bundle = bundleID ?? ""
        if ["com.apple.podcasts", "com.apple.TV"].contains(bundle) { return false }
        if ["com.apple.Music", "com.apple.iTunes", "com.spotify.client", "com.tidal.desktop"].contains(bundle) {
            return true
        }
        if ["music", "apple music", "spotify", "tidal"].contains(app.lowercased()) { return true }
        let lower = title.lowercased()
        return ["official music video", "official video", "official audio", "official live",
                "official mv", "lyric"].contains { lower.contains($0) }
    }
}

struct NotifItem: Identifiable, Equatable {
    enum Kind: Equatable { case message, system, ai }

    let id = UUID()
    var app: String
    var bundleID: String? = nil
    var conversation: String
    var sender: String
    var text: String
    var date: Date = Date()
    var kind: Kind = .message
    /// SF Symbol shown instead of the app icon (used by the battery alerts).
    var symbol: String? = nil
    /// Group chat name, when the message came from a group. `sender` is then the person who wrote it.
    var group: String? = nil
    var isRead = false
    /// For AI notifications: finished or waiting for action. The line under the title shows it instead of the text.
    var aiState: AIState? = nil

    /// The status line shown instead of the text: "Task Complete" in green, "Needs action" in orange.
    var aiStatusLabel: (text: String, color: Color)? {
        switch aiState {
        case .done: return ("Task Complete", Theme.accent)
        case .needsAction: return ("Needs action", .orange)
        default: return nil
        }
    }

    /// Only messaging apps get a "Mark as read" action.
    var supportsMarkRead: Bool { app == "WhatsApp" }

    var groupKey: String { "\(app)|\(conversation)" }

    var initials: String {
        let parts = conversation.split(separator: " ").prefix(2)
        let s = parts.compactMap { $0.first }.map { String($0) }.joined()
        return s.isEmpty ? "?" : s.uppercased()
    }
}

struct NotifGroup: Identifiable {
    let id: String
    let app: String
    let bundleID: String?
    let title: String
    let items: [NotifItem]          // newest first

    var latest: NotifItem { items[0] }
}

/// The time label on a notification: "now" for push-style alerts and for messages under a minute old,
/// "x minutes ago" / "x hours ago" within a day, and the full date and time after that.
enum NotifTime {
    static func label(_ item: NotifItem, now: Date = Date()) -> String {
        if item.kind != .message { return "now" }
        let age = now.timeIntervalSince(item.date)
        if age < 86_400 {
            if age < 60 { return "now" }
            let minutes = Int(age / 60)
            if minutes < 60 { return "\(minutes) minute\(minutes == 1 ? "" : "s") ago" }
            let hours = minutes / 60
            return "\(hours) hour\(hours == 1 ? "" : "s") ago"
        }
        return item.date.formatted(date: .abbreviated, time: .shortened)
    }
}
