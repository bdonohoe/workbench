import BenchKit
import Foundation
import GRDB

/// The app's copy of every paired Mac, on disk. Screens never read this
/// directly: `AppModel` loads what they show and writes changes back here
/// through `write`, which runs in order off the main thread.
nonisolated final class AppDatabase: Sendable {
    let queue: DatabaseQueue
    private let writer = DispatchQueue(label: "workbench.next.database", qos: .utility)

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    /// The database in the app's support folder, or in memory for previews
    /// and tests.
    static func open(inMemory: Bool = false) -> AppDatabase {
        do {
            if inMemory { return try AppDatabase(queue: DatabaseQueue()) }
            let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            var url = folder.appending(path: "workbench.sqlite")
            var configuration = Configuration()
            configuration.prepareDatabase { db in
                // Conversations are worth protecting, but notifications and
                // background refresh write while the phone is locked.
                try db.execute(sql: "PRAGMA journal_mode = WAL")
            }
            do {
                return try AppDatabase(queue: DatabaseQueue(path: url.path, configuration: configuration))
            } catch {
                // A copy that can't be read is set aside: everything in it
                // comes back from the Mac on the next connection.
                try? FileManager.default.moveItem(at: url, to: folder.appending(path: "workbench-broken-\(Int(Date.now.timeIntervalSince1970)).sqlite"))
                url = folder.appending(path: "workbench.sqlite")
                return try AppDatabase(queue: DatabaseQueue(path: url.path, configuration: configuration))
            }
        } catch {
            // Last resort: keep working in memory.
            return try! AppDatabase(queue: DatabaseQueue())
        }
    }

    init(queue: DatabaseQueue) throws {
        self.queue = queue
        try Self.migrator.migrate(queue)
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            // One row per paired Mac: how to reach it, and its project list
            // as of the last position the app has.
            try db.create(table: "mac") { t in
                t.primaryKey("id", .text)
                t.column("pairing", .blob).notNull()
                t.column("epoch", .text)
                t.column("seq", .integer)
                t.column("snapshot", .blob)
                t.column("updated", .double)
                t.column("ord", .integer).notNull().defaults(to: 0)
            }
            // A conversation's saved messages, in order.
            try db.create(table: "message") { t in
                t.column("chat", .text).notNull()
                t.column("id", .text).notNull()
                t.column("ord", .integer).notNull()
                t.column("json", .blob).notNull()
                t.primaryKey(["chat", "id"])
            }
            try db.create(index: "message_by_order", on: "message", columns: ["chat", "ord"])
            try db.create(table: "chat") { t in
                t.primaryKey("id", .text)
                t.column("mac", .text).notNull()
                t.column("hasMore", .boolean).notNull().defaults(to: false)
                t.column("updated", .double).notNull()
                // The message the screen was showing, to open there again.
                t.column("anchor", .text)
            }
            // What the person asked for, kept until the Mac sends a receipt.
            try db.create(table: "command") { t in
                t.primaryKey("id", .text)
                t.column("mac", .text).notNull()
                t.column("chat", .text)
                t.column("json", .blob).notNull()
                t.column("created", .double).notNull()
                t.column("receipt", .blob)
            }
            try db.create(table: "draft") { t in
                t.primaryKey("chat", .text)
                t.column("text", .text).notNull()
                t.column("updated", .double).notNull()
            }
            // Small things: the theme, plan usage, the last day read.
            try db.create(table: "value") { t in
                t.primaryKey("key", .text)
                t.column("data", .blob).notNull()
            }
            // Search inside saved conversations.
            try db.create(virtualTable: "message_text", using: FTS5()) { t in
                t.tokenizer = .unicode61()
                t.column("chat").notIndexed()
                t.column("id").notIndexed()
                t.column("text")
            }
        }
        return migrator
    }

    /// Runs a change in the background, after every change asked for
    /// before it.
    func write(_ change: @escaping @Sendable (Database) throws -> Void) {
        writer.async { [queue] in
            do { try queue.write(change) } catch { print("database write failed: \(error)") }
        }
    }

    /// Waits for every change asked for so far (tests, and before the app
    /// is suspended).
    func flush() {
        writer.sync {}
    }

    // MARK: Macs

    struct StoredMac: Sendable {
        var pairing: MacPairing
        var position: SyncPosition?
        var snapshot: ProjectsSnapshot?
        var updated: Date?
    }

    func macs() -> [StoredMac] {
        (try? queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM mac ORDER BY ord, rowid").compactMap { row -> StoredMac? in
                guard let pairing = try? Self.decoder.decode(MacPairing.self, from: row["pairing"] as Data) else { return nil }
                let epoch: String? = row["epoch"]
                let seq: Int? = row["seq"]
                let snapshot = (row["snapshot"] as Data?).flatMap { try? Self.decoder.decode(ProjectsSnapshot.self, from: $0) }
                let updated = (row["updated"] as Double?).map(Date.init(timeIntervalSince1970:))
                return StoredMac(pairing: pairing, position: epoch.flatMap { e in seq.map { SyncPosition(epoch: e, seq: $0) } },
                                 snapshot: snapshot, updated: updated)
            }
        }) ?? []
    }

    func save(pairing: MacPairing) {
        guard let data = try? Self.encoder.encode(pairing) else { return }
        write { db in
            try db.execute(sql: """
                INSERT INTO mac (id, pairing, ord) VALUES (?, ?, (SELECT COALESCE(MAX(ord), 0) + 1 FROM mac))
                ON CONFLICT(id) DO UPDATE SET pairing = excluded.pairing
                """, arguments: [pairing.id, data])
        }
    }

    /// A Mac's key was learned (moving over from an old pairing): its row
    /// moves to the new id.
    func rename(mac old: String, to new: String) {
        write { db in
            try db.execute(sql: "UPDATE mac SET id = ? WHERE id = ?", arguments: [new, old])
            try db.execute(sql: "UPDATE chat SET mac = ? WHERE mac = ?", arguments: [new, old])
            try db.execute(sql: "UPDATE command SET mac = ? WHERE mac = ?", arguments: [new, old])
        }
    }

    func save(snapshot: ProjectsSnapshot, at position: SyncPosition, mac: String) {
        guard let data = try? Self.encoder.encode(snapshot) else { return }
        let now = Date.now.timeIntervalSince1970
        write { db in
            try db.execute(sql: "UPDATE mac SET epoch = ?, seq = ?, snapshot = ?, updated = ? WHERE id = ?",
                           arguments: [position.epoch, position.seq, data, now, mac])
        }
    }

    func forget(mac: String) {
        write { db in
            let chats = try String.fetchAll(db, sql: "SELECT id FROM chat WHERE mac = ?", arguments: [mac])
            for chat in chats {
                try db.execute(sql: "DELETE FROM message WHERE chat = ?", arguments: [chat])
                try db.execute(sql: "DELETE FROM message_text WHERE chat = ?", arguments: [chat])
                try db.execute(sql: "DELETE FROM draft WHERE chat = ?", arguments: [chat])
            }
            try db.execute(sql: "DELETE FROM chat WHERE mac = ?", arguments: [mac])
            try db.execute(sql: "DELETE FROM command WHERE mac = ?", arguments: [mac])
            try db.execute(sql: "DELETE FROM mac WHERE id = ?", arguments: [mac])
        }
    }

    // MARK: Conversations

    struct StoredChat: Sendable {
        var messages: [TranscriptMessage]
        var hasMore: Bool
        var anchor: String?
    }

    /// The newest `limit` messages of a conversation. `hasMore` is true when
    /// there are older ones, on the phone or on the Mac.
    func chat(_ id: UUID, limit: Int = 400) -> StoredChat? {
        try? queue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM chat WHERE id = ?", arguments: [id.uuidString]) else { return nil }
            let rows = try Row.fetchAll(db, sql: "SELECT json FROM message WHERE chat = ? ORDER BY ord DESC LIMIT ?",
                                        arguments: [id.uuidString, limit + 1])
            let messages = rows.prefix(limit).reversed().compactMap { try? Self.decoder.decode(TranscriptMessage.self, from: $0["json"] as Data) }
            return StoredChat(messages: messages, hasMore: rows.count > limit || (row["hasMore"] as Bool), anchor: row["anchor"])
        }
    }

    /// Saved messages before `id`, for scrolling back without the Mac.
    func messages(in chat: UUID, before id: String, limit: Int = 200) -> [TranscriptMessage] {
        (try? queue.read { db in
            guard let ord = try Int.fetchOne(db, sql: "SELECT ord FROM message WHERE chat = ? AND id = ?", arguments: [chat.uuidString, id]) else {
                return []
            }
            return try Row.fetchAll(db, sql: "SELECT json FROM message WHERE chat = ? AND ord < ? ORDER BY ord DESC LIMIT ?",
                                    arguments: [chat.uuidString, ord, limit])
                .reversed().compactMap { try? Self.decoder.decode(TranscriptMessage.self, from: $0["json"] as Data) }
        }) ?? []
    }

    func lastMessageID(in chat: UUID) -> String? {
        try? queue.read { db in
            try String.fetchOne(db, sql: "SELECT id FROM message WHERE chat = ? ORDER BY ord DESC LIMIT 1", arguments: [chat.uuidString])
        }
    }

    enum ChatChange: Sendable { case reset, append, prepend }

    func save(_ messages: [TranscriptMessage], in chat: UUID, mac: String, change: ChatChange, hasMore: Bool?) {
        let encoded = messages.compactMap { message in (try? Self.encoder.encode(message)).map { (message, $0) } }
        let now = Date.now.timeIntervalSince1970
        write { db in
            let id = chat.uuidString
            try db.execute(sql: """
                INSERT INTO chat (id, mac, hasMore, updated) VALUES (?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET mac = excluded.mac, updated = excluded.updated
                """, arguments: [id, mac, hasMore ?? false, now])
            if let hasMore, change != .append {
                try db.execute(sql: "UPDATE chat SET hasMore = ? WHERE id = ?", arguments: [hasMore, id])
            }
            var ord: Int
            switch change {
            case .reset:
                try db.execute(sql: "DELETE FROM message WHERE chat = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM message_text WHERE chat = ?", arguments: [id])
                ord = 0
            case .append:
                ord = (try Int.fetchOne(db, sql: "SELECT MAX(ord) FROM message WHERE chat = ?", arguments: [id]) ?? -1) + 1
            case .prepend:
                ord = (try Int.fetchOne(db, sql: "SELECT MIN(ord) FROM message WHERE chat = ?", arguments: [id]) ?? 0) - encoded.count
            }
            for (message, json) in encoded {
                let exists = try Bool.fetchOne(db, sql: "SELECT 1 FROM message WHERE chat = ? AND id = ?", arguments: [id, message.id]) ?? false
                if exists {
                    // The same message again: keep its place, take its new text.
                    try db.execute(sql: "UPDATE message SET json = ? WHERE chat = ? AND id = ?", arguments: [json, id, message.id])
                } else {
                    try db.execute(sql: "INSERT INTO message (chat, id, ord, json) VALUES (?, ?, ?, ?)",
                                   arguments: [id, message.id, ord, json])
                    if message.role == .user || message.role == .assistant, !message.text.isEmpty {
                        try db.execute(sql: "INSERT INTO message_text (chat, id, text) VALUES (?, ?, ?)",
                                       arguments: [id, message.id, message.text])
                    }
                }
                ord += 1
            }
        }
    }

    func save(anchor: String?, in chat: UUID) {
        write { db in
            try db.execute(sql: "UPDATE chat SET anchor = ? WHERE id = ?", arguments: [anchor, chat.uuidString])
        }
    }

    /// Drops conversations nobody opened in `days`.
    func trim(olderThan days: Int) {
        let cutoff = Date.now.addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
        write { db in
            let old = try String.fetchAll(db, sql: "SELECT id FROM chat WHERE updated < ?", arguments: [cutoff])
            for chat in old {
                try db.execute(sql: "DELETE FROM message WHERE chat = ?", arguments: [chat])
                try db.execute(sql: "DELETE FROM message_text WHERE chat = ?", arguments: [chat])
                try db.execute(sql: "DELETE FROM chat WHERE id = ?", arguments: [chat])
            }
            try db.execute(sql: "DELETE FROM command WHERE receipt IS NOT NULL AND created < ?", arguments: [cutoff])
        }
    }

    struct Hit: Sendable, Identifiable {
        var chat: UUID
        var message: String
        var snippet: String
        var id: String { "\(chat.uuidString)/\(message)" }
    }

    /// Text inside saved conversations.
    func search(_ text: String, limit: Int = 50) -> [Hit] {
        guard let pattern = FTS5Pattern(matchingAllPrefixesIn: text) else { return [] }
        return (try? queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT chat, id, snippet(message_text, 2, '', '', '…', 12) AS snippet FROM message_text
                WHERE message_text MATCH ? ORDER BY rank LIMIT ?
                """, arguments: [pattern, limit]).compactMap { row in
                guard let chat = UUID(uuidString: row["chat"]) else { return nil }
                return Hit(chat: chat, message: row["id"], snippet: row["snippet"])
            }
        }) ?? []
    }

    // MARK: Commands

    func save(_ command: SyncCommand, mac: String, chat: UUID?) {
        guard let json = try? Self.encoder.encode(command) else { return }
        let now = Date.now.timeIntervalSince1970
        write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO command (id, mac, chat, json, created) VALUES (?, ?, ?, ?, ?)",
                           arguments: [command.id, mac, chat?.uuidString, json, now])
        }
    }

    func save(_ receipt: SyncReceipt) {
        guard let json = try? Self.encoder.encode(receipt) else { return }
        write { db in
            try db.execute(sql: "UPDATE command SET receipt = ? WHERE id = ?", arguments: [json, receipt.id])
        }
    }

    struct StoredCommand: Sendable {
        var command: SyncCommand
        var mac: String
        var chat: UUID?
        var created: Date
        var receipt: SyncReceipt?
    }

    func commands(since: Date) -> [StoredCommand] {
        (try? queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM command WHERE created >= ? OR receipt IS NULL ORDER BY created",
                             arguments: [since.timeIntervalSince1970]).compactMap { row in
                guard let command = try? Self.decoder.decode(SyncCommand.self, from: row["json"] as Data) else { return nil }
                return StoredCommand(command: command, mac: row["mac"], chat: (row["chat"] as String?).flatMap(UUID.init(uuidString:)),
                                     created: Date(timeIntervalSince1970: row["created"]),
                                     receipt: (row["receipt"] as Data?).flatMap { try? Self.decoder.decode(SyncReceipt.self, from: $0) })
            }
        }) ?? []
    }

    // MARK: Drafts and values

    func draft(for chat: UUID) -> String? {
        try? queue.read { db in try String.fetchOne(db, sql: "SELECT text FROM draft WHERE chat = ?", arguments: [chat.uuidString]) }
    }

    func save(draft text: String, for chat: UUID) {
        let now = Date.now.timeIntervalSince1970
        write { db in
            if text.isEmpty {
                try db.execute(sql: "DELETE FROM draft WHERE chat = ?", arguments: [chat.uuidString])
            } else {
                try db.execute(sql: "INSERT OR REPLACE INTO draft (chat, text, updated) VALUES (?, ?, ?)",
                               arguments: [chat.uuidString, text, now])
            }
        }
    }

    func value<T: Decodable>(_ key: String, as type: T.Type) -> T? {
        try? queue.read { db in
            try (Data.fetchOne(db, sql: "SELECT data FROM value WHERE key = ?", arguments: [key])).flatMap { try? Self.decoder.decode(T.self, from: $0) }
        }
    }

    func save<T: Encodable>(_ value: T?, as key: String) {
        let data = value.flatMap { try? Self.encoder.encode($0) }
        write { db in
            if let data {
                try db.execute(sql: "INSERT OR REPLACE INTO value (key, data) VALUES (?, ?)", arguments: [key, data])
            } else {
                try db.execute(sql: "DELETE FROM value WHERE key = ?", arguments: [key])
            }
        }
    }
}
