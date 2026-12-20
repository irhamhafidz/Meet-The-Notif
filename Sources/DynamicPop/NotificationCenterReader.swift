import Foundation
import AppKit
import SQLite3

/// Reads new notifications from the Notification Center database (usernoted), so WhatsApp and other
/// apps show up in PeekDown. Needs Full Disk Access for PeekDown.
///
/// The schema is private and not documented by Apple. On each row, `data` is a binary plist whose
/// `req` dict holds `titl` (sender/title), `body` (text) and optionally `subt`.
@MainActor
final class NotificationCenterReader {
    private static let dbPath = NSHomeDirectory() + "/Library/Group Containers/group.com.apple.usernoted/db2/db"
    /// Core Data timestamps count from 2001-01-01.
    private static let coreDataEpoch: TimeInterval = 978_307_200
    private static let ownBundleID = "local.peekdown"
    private static let batchLimit = 100

    /// `quiet` items are the recent history restored at launch: they go to the list only, no pop-up.
    private let onNew: (NotifItem, Delivery) -> Void
    /// How far back to restore notifications into the list at launch.
    private static let restoreWindow: Double = 600
    private var timer: Timer?
    /// `rec_id` is not reliable: usernoted renumbers rows, so a newer notification can get a lower id.
    /// Track the newest `delivered_date` seen, plus the uuids handled near it. -1 until the first baseline.
    private var lastDelivered: Double = -1
    private var seen: [Data: Double] = [:]          // uuid -> delivered_date
    private static let overlap: Double = 120        // seconds re-checked behind the high-water mark
    private var warnedNoAccess = false
    private var appNameCache: [String: String] = [:]
    /// How far back the launch baseline remembers notifications, so they don't come back as new.
    private static let rememberWindow: Double = 7 * 86400
    private static let rememberLimit = 3000

    /// What the model should do with a notification read from the database.
    enum Delivery {
        case new          // arrived now: show as new
        case restored     // from the last few minutes at launch: list only
        case remembered   // older, from before launch: only remember it, never list it again
    }

    init(onNew: @escaping (NotifItem, Delivery) -> Void) {
        self.onNew = onNew
    }

    func start() {
        poll()
        // Short interval: the read is a few rows, and a slow poll adds straight to the delay.
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Polling

    private func poll() {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(Self.dbPath, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            if !warnedNoAccess {
                warnedNoAccess = true
                NSLog("PeekDown: cannot open the Notification Center database. Grant Full Disk Access to PeekDown.")
            }
            return
        }
        defer { sqlite3_close(db) }

        // First successful read: remember where we are, so old notifications are not replayed at launch.
        if lastDelivered < 0 {
            baseline(db)
            return
        }

        let sql = """
        SELECT r.uuid, a.identifier, r.data, r.delivered_date
        FROM record r LEFT JOIN app a ON a.app_id = r.app_id
        WHERE r.delivered_date >= ?1 ORDER BY r.delivered_date ASC LIMIT \(Self.batchLimit)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let statement = stmt else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, lastDelivered - Self.overlap)

        var fresh: [NotifItem] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let delivered = sqlite3_column_double(statement, 3)
            lastDelivered = max(lastDelivered, delivered)

            let uuid = Self.blob(statement, 0) ?? Data()
            if seen[uuid] != nil { continue }
            seen[uuid] = delivered

            let identifier = sqlite3_column_type(statement, 1) == SQLITE_NULL
                ? nil : String(cString: sqlite3_column_text(statement, 1))
            guard let data = Self.blob(statement, 2),
                  let item = makeItem(identifier: identifier, data: data, delivered: delivered) else { continue }
            fresh.append(item)
        }

        // Forget uuids only after a week. Notification Center can touch an old row again (the panel does this
        // when it opens); a short memory would let that row count as new and pop up again.
        let cutoff = Date().timeIntervalSince1970 - Self.rememberWindow - Self.coreDataEpoch
        seen = seen.filter { $0.value >= cutoff }

        // Rows come oldest first; addNotification puts each new one on top, so the newest ends up first.
        for item in fresh { onNew(item, .new) }
    }

    /// Remembers every notification already in the database, so none of them show up as new.
    private func baseline(_ db: OpaquePointer) {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT uuid, delivered_date FROM record", -1, &stmt, nil) == SQLITE_OK else { return }
        var newest: Double = 0
        var rows: [(Data, Double)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let delivered = sqlite3_column_double(stmt, 1)
            newest = max(newest, delivered)
            rows.append((Self.blob(stmt, 0) ?? Data(), delivered))
        }
        lastDelivered = newest
        seen = Dictionary(rows.filter { $0.1 >= newest - Self.overlap }, uniquingKeysWith: { $1 })
        let restoreCutoff = Date().timeIntervalSince1970 - Self.restoreWindow - Self.coreDataEpoch
        restoreRecent(db, since: restoreCutoff)
        rememberRecent(db, since: Date().timeIntervalSince1970 - Self.rememberWindow - Self.coreDataEpoch,
                       before: restoreCutoff)
    }

    /// Notifications older than the restore window: the model remembers them without listing them.
    private func rememberRecent(_ db: OpaquePointer, since start: Double, before end: Double) {
        let sql = """
        SELECT a.identifier, r.data, r.delivered_date
        FROM record r LEFT JOIN app a ON a.app_id = r.app_id
        WHERE r.delivered_date >= ?1 AND r.delivered_date < ?2 ORDER BY r.delivered_date DESC LIMIT \(Self.rememberLimit)
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_double(stmt, 1, start)
        sqlite3_bind_double(stmt, 2, end)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let identifier = sqlite3_column_type(stmt, 0) == SQLITE_NULL
                ? nil : String(cString: sqlite3_column_text(stmt, 0))
            let delivered = sqlite3_column_double(stmt, 2)
            guard let data = Self.blob(stmt, 1),
                  let item = makeItem(identifier: identifier, data: data, delivered: delivered) else { continue }
            onNew(item, .remembered)
        }
    }

    /// Puts the last few minutes of notifications back into the list, oldest first, without pop-ups.
    private func restoreRecent(_ db: OpaquePointer, since cutoff: Double) {
        let sql = """
        SELECT a.identifier, r.data, r.delivered_date
        FROM record r LEFT JOIN app a ON a.app_id = r.app_id
        WHERE r.delivered_date >= ?1 ORDER BY r.delivered_date ASC LIMIT \(Self.batchLimit)
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_double(stmt, 1, cutoff)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let identifier = sqlite3_column_type(stmt, 0) == SQLITE_NULL
                ? nil : String(cString: sqlite3_column_text(stmt, 0))
            let delivered = sqlite3_column_double(stmt, 2)
            guard let data = Self.blob(stmt, 1),
                  let item = makeItem(identifier: identifier, data: data, delivered: delivered) else { continue }
            onNew(item, .restored)
        }
    }

    private static func blob(_ stmt: OpaquePointer?, _ column: Int32) -> Data? {
        let length = Int(sqlite3_column_bytes(stmt, column))
        guard length > 0, let raw = sqlite3_column_blob(stmt, column) else { return nil }
        return Data(bytes: raw, count: length)
    }

    // MARK: - Decoding

    private func makeItem(identifier: String?, data: Data, delivered: Double) -> NotifItem? {
        // Our own notifications never go to Notification Center, but skip them anyway to avoid loops.
        if identifier == Self.ownBundleID { return nil }

        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                as? [String: Any],
              let req = plist["req"] as? [String: Any] else { return nil }

        let title = Self.clean(req["titl"] as? String)
        let subtitle = Self.clean(req["subt"] as? String)
        let body = Self.clean(req["body"] as? String)
        guard !(title.isEmpty && body.isEmpty && subtitle.isEmpty) else { return nil }

        let app = appName(for: identifier)
        let sender = title.isEmpty ? app : title
        // WhatsApp puts the group name in `subt` for group messages; `titl` is then the person who wrote it.
        let group = subtitle.isEmpty ? nil : subtitle
        let conversation = group ?? sender
        let text = group == nil ? (body.isEmpty ? subtitle : body) : body
        let date = delivered > 0 ? Date(timeIntervalSince1970: delivered + Self.coreDataEpoch) : Date()

        return NotifItem(app: app, bundleID: identifier, conversation: conversation,
                         sender: sender, text: text, date: date, kind: .message, group: group)
    }

    private func appName(for identifier: String?) -> String {
        guard let identifier, !identifier.isEmpty else { return "Notification" }
        if let cached = appNameCache[identifier] { return cached }

        var name: String
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
            name = FileManager.default.displayName(atPath: url.path)
            if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
        } else {
            // Not installed under this bundle ID: fall back to the last part of the identifier.
            name = identifier.split(separator: ".").last.map { String($0).capitalized } ?? identifier
        }
        appNameCache[identifier] = name
        return name
    }

    /// Removes the left-to-right/right-to-left marks WhatsApp puts in front of names.
    private static func clean(_ value: String?) -> String {
        guard let value else { return "" }
        // U+202F is the narrow no-break space WhatsApp puts after the "~" of unsaved contacts.
        let scalars = value.unicodeScalars
            .filter { $0 != "\u{200E}" && $0 != "\u{200F}" }
            .map { $0 == "\u{202F}" ? " " as Unicode.Scalar : $0 }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
