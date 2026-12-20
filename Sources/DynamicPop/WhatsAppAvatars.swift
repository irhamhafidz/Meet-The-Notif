import AppKit
import SQLite3

/// Profile pictures WhatsApp has already cached on this Mac, matched to a notification by name.
/// Read-only. The name table is rebuilt at most once a minute, so new contacts show up soon after.
enum WhatsAppAvatars {
    private static let folder = NSHomeDirectory() + "/Library/Group Containers/group.net.whatsapp.WhatsApp.shared"
    /// Normalized contact or group name -> cached thumbnail file.
    private static var files: [String: String] = [:]
    private static var loadedAt = Date.distantPast
    private static let images = NSCache<NSString, NSImage>()

    /// The picture for a WhatsApp notification: the group's picture for group messages, the contact's otherwise.
    static func image(for item: NotifItem) -> NSImage? {
        guard item.app == "WhatsApp" else { return nil }
        reloadIfStale()
        guard let file = files[key(item.conversation)] else { return nil }
        if let cached = images.object(forKey: file as NSString) { return cached }
        guard let image = NSImage(contentsOfFile: file) else { return nil }
        images.setObject(image, forKey: file as NSString)
        return image
    }

    private static func reloadIfStale() {
        guard Date().timeIntervalSince(loadedAt) > 60 else { return }
        loadedAt = Date()
        files = load()
    }

    private static func load() -> [String: String] {
        // Picture file per WhatsApp id (JID).
        var pictureByJID: [String: String] = [:]
        for row in rows("ChatStorage.sqlite", "SELECT ZJID, ZPATH FROM ZWAPROFILEPICTUREITEM ORDER BY Z_PK") {
            guard let jid = row[0], let path = row[1] else { continue }
            // Only files inside WhatsApp's own folder are read, whatever the database says.
            let file = URL(fileURLWithPath: folder + "/" + path + ".thumb").standardizedFileURL.path
            guard file.hasPrefix(folder + "/") else { continue }
            if FileManager.default.fileExists(atPath: file) { pictureByJID[jid] = file }
        }

        // Candidate ids per name: chat sessions (people and groups) and the address book.
        var jidsByName: [String: [String]] = [:]
        for row in rows("ChatStorage.sqlite",
                        "SELECT ZPARTNERNAME, ZCONTACTJID FROM ZWACHATSESSION WHERE ZPARTNERNAME IS NOT NULL") {
            guard let name = row[0], let jid = row[1] else { continue }
            jidsByName[key(name), default: []].append(jid)
        }
        for row in rows("ContactsV2.sqlite",
                        "SELECT ZFULLNAME, ZLID FROM ZWAADDRESSBOOKCONTACT WHERE ZFULLNAME IS NOT NULL AND ZLID IS NOT NULL") {
            guard let name = row[0], let lid = row[1] else { continue }
            jidsByName[key(name), default: []].append(lid)
        }

        // People who aren't saved contacts only have a push name.
        for row in rows("ChatStorage.sqlite", "SELECT ZPUSHNAME, ZJID FROM ZWAPROFILEPUSHNAME WHERE ZPUSHNAME IS NOT NULL") {
            guard let name = row[0], let jid = row[1] else { continue }
            jidsByName[key(name), default: []].append(jid)
        }

        var result: [String: String] = [:]
        for (name, jids) in jidsByName {
            if let file = jids.lazy.compactMap({ pictureByJID[$0] }).first { result[name] = file }
        }
        return result
    }

    /// Lowercased and trimmed, without the invisible marks WhatsApp puts in names, the emoji
    /// variation selector, and the "~" it adds in front of people who aren't saved contacts.
    private static func key(_ name: String) -> String {
        var k = name
        for mark in ["\u{200E}", "\u{200F}", "\u{FE0F}"] { k = k.replacingOccurrences(of: mark, with: "") }
        k = k.trimmingCharacters(in: .whitespacesAndNewlines)
        if k.hasPrefix("~") { k.removeFirst() }
        return k.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// Runs a read-only query against one of WhatsApp's databases. Empty on any error.
    private static func rows(_ file: String, _ sql: String) -> [[String?]] {
        var db: OpaquePointer?
        let url = "file:" + folder + "/" + file + "?mode=ro"
        let rc = sqlite3_open_v2(url, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        guard rc == SQLITE_OK, let db else {
            sqlite3_close(db)
            return []
        }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        var out: [[String?]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let columns = sqlite3_column_count(stmt)
            out.append((0..<columns).map { i in sqlite3_column_text(stmt, i).map { String(cString: $0) } })
        }
        return out
    }
}
