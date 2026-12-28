import Foundation
import SQLite3

struct ChatMessage {
    let rowID: Int64
    let text: String
    let isFromMe: Bool
    let date: Date
    let sender: String      // phone number or email of the other person
    let chatID: Int64
    let chatName: String    // group name, or the other person's handle
    var hasFile = false     // a photo or file came along
}

/// Reads Apple Messages' local database (read-only). Needs Full Disk Access.
final class MessagesStore {
    let path = NSHomeDirectory() + "/Library/Messages/chat.db"

    var canRead: Bool { (try? withDB { db in try query(db, "SELECT ROWID FROM message LIMIT 1") { _ in } }) != nil }

    func maxRowID() -> Int64? {
        var result: Int64?
        _ = try? withDB { db in try query(db, "SELECT IFNULL(MAX(ROWID),0) FROM message") { result = sqlite3_column_int64($0, 0) } }
        return result
    }

    /// The next messages, and how far that got: some rows have nothing to read, and those count as read too.
    func page(after rowID: Int64, limit: Int = 400) -> (messages: [ChatMessage], last: Int64) {
        var last = rowID
        let found = fetch(where: "m.ROWID > \(rowID)", order: "ASC", limit: limit) { last = max(last, $0) }
        return (found, last)
    }

    /// The last message from before that day; 0 if there is none.
    func lastRowID(before date: Date) -> Int64 {
        let s = Int64(date.timeIntervalSinceReferenceDate)
        var result: Int64 = 0
        _ = try? withDB { db in
            try query(db, "SELECT IFNULL(MIN(ROWID),0) FROM message WHERE date >= CASE WHEN date > 1000000000000 THEN \(s)000000000 ELSE \(s) END") { result = sqlite3_column_int64($0, 0) }
        }
        return result == 0 ? (maxRowID() ?? 0) : result - 1
    }

    /// Part of one chat, oldest first, with some of what came before and after it.
    func chat(_ chatID: Int64, from first: Int64, to last: Int64, before: Int, after: Int = 0) -> [ChatMessage] {
        let chat = "cmj.chat_id = \(chatID) AND "
        return fetch(where: chat + "m.ROWID < \(first)", order: "DESC", limit: before).reversed()
            + fetch(where: chat + "m.ROWID BETWEEN \(first) AND \(last)", order: "ASC", limit: 2000)
            + (after > 0 ? fetch(where: chat + "m.ROWID > \(last)", order: "ASC", limit: after) : [])
    }

    func recent(chatID: Int64, limit: Int = 14) -> [ChatMessage] {
        fetch(where: "cmj.chat_id = \(chatID)", order: "DESC", limit: limit).reversed()
    }

    private func fetch(where clause: String, order: String, limit: Int, row: (Int64) -> Void = { _ in }) -> [ChatMessage] {
        let sql = """
            SELECT m.ROWID, m.text, m.attributedBody, m.is_from_me, m.date,
                   IFNULL(h.id, ''), IFNULL(cmj.chat_id, 0), IFNULL(c.display_name, ''), IFNULL(c.chat_identifier, ''),
                   IFNULL(m.cache_has_attachments, 0)
            FROM message m
            LEFT JOIN handle h ON h.ROWID = m.handle_id
            LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            LEFT JOIN chat c ON c.ROWID = cmj.chat_id
            WHERE \(clause) AND IFNULL(m.associated_message_type, 0) = 0
            ORDER BY m.ROWID \(order) LIMIT \(limit)
            """
        var out: [ChatMessage] = []
        _ = try? withDB { db in
            try query(db, sql) { stmt in
                row(sqlite3_column_int64(stmt, 0))
                var text = Self.string(stmt, 1) ?? ""
                if text.isEmpty, let blob = Self.blob(stmt, 2) { text = Self.decodeAttributedBody(blob) ?? "" }
                text = text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                let file = sqlite3_column_int(stmt, 9) == 1
                if text.isEmpty, file { text = "[photo or file]" }
                guard !text.isEmpty else { return }
                let raw = sqlite3_column_int64(stmt, 4)
                // Messages stores nanoseconds since 2001-01-01 (older databases: seconds).
                let seconds = raw > 1_000_000_000_000 ? Double(raw) / 1e9 : Double(raw)
                let displayName = Self.string(stmt, 7) ?? ""
                let identifier = Self.string(stmt, 8) ?? ""
                out.append(ChatMessage(
                    rowID: sqlite3_column_int64(stmt, 0),
                    text: text,
                    isFromMe: sqlite3_column_int(stmt, 3) == 1,
                    date: Date(timeIntervalSinceReferenceDate: seconds),
                    sender: Self.string(stmt, 5) ?? "",
                    chatID: sqlite3_column_int64(stmt, 6),
                    chatName: displayName.isEmpty ? identifier : displayName,
                    hasFile: file
                ))
            }
        }
        return out
    }

    // MARK: SQLite plumbing

    private struct SQLiteError: Error { let message: String }

    private func withDB<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw SQLiteError(message: "open failed")
        }
        defer { sqlite3_close(db) }
        return try body(db)
    }

    private func query(_ db: OpaquePointer, _ sql: String, row: (OpaquePointer) -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SQLiteError(message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW { row(stmt) }
    }

    private static func string(_ stmt: OpaquePointer, _ col: Int32) -> String? {
        guard let c = sqlite3_column_text(stmt, col) else { return nil }
        return String(cString: c)
    }

    private static func blob(_ stmt: OpaquePointer, _ col: Int32) -> Data? {
        guard let p = sqlite3_column_blob(stmt, col) else { return nil }
        return Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, col)))
    }

    /// Newer macOS versions leave `text` empty and keep the message in a typedstream
    /// NSAttributedString. The string follows the "NSString" class marker.
    static func decodeAttributedBody(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        let marker = Array("NSString".utf8)
        guard let start = bytes.indices.first(where: { i in
            i + marker.count <= bytes.count && Array(bytes[i..<(i + marker.count)]) == marker
        }) else { return nil }
        var i = start + marker.count + 5  // skip class version + '+' type tag
        guard i < bytes.count else { return nil }
        var length = Int(bytes[i])
        i += 1
        if length == 0x81 {        // 2-byte little-endian length
            guard i + 2 <= bytes.count else { return nil }
            length = Int(bytes[i]) | Int(bytes[i + 1]) << 8
            i += 2
        } else if length == 0x82 { // 4-byte little-endian length
            guard i + 4 <= bytes.count else { return nil }
            length = Int(bytes[i]) | Int(bytes[i + 1]) << 8 | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24
            i += 4
        }
        guard length > 0, i + length <= bytes.count else { return nil }
        return String(decoding: bytes[i..<(i + length)], as: UTF8.self)
    }
}
