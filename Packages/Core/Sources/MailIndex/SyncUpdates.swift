import Foundation
import GRDB
import MailModel

// Index and source API for the sync engine (decision 0005): the incremental cursor, flag updates,
// removals, and the Envelope Index reads they need. Nothing here writes to Mail's files.

/// The state the Envelope Index holds for one message row that the index mirrors after first ingest.
public struct SourceFlagState: Sendable, Hashable {
    public var rowID: Int64
    public var read: Bool
    public var flagged: Bool
    /// Only meaningful while `flagged` is true; the adapter reports nil otherwise.
    public var flagColor: Int?
    public var junk: Bool
    public var replied: Bool
    public var forwarded: Bool
    public var urgent: Bool
    /// Mail's category and important mark, which its classifier may set after the message arrives (decision 0024).
    public var category: SourceCategory
    public var mailImportant: Bool
    public var deleted: Bool

    public init(
        rowID: Int64, read: Bool, flagged: Bool, flagColor: Int?, junk: Bool = false, replied: Bool = false,
        forwarded: Bool = false, urgent: Bool = false, category: SourceCategory = .none, mailImportant: Bool = false,
        deleted: Bool = false
    ) {
        self.rowID = rowID
        self.read = read
        self.flagged = flagged
        self.flagColor = flagColor
        self.junk = junk
        self.replied = replied
        self.forwarded = forwarded
        self.urgent = urgent
        self.category = category
        self.mailImportant = mailImportant
        self.deleted = deleted
    }
}

/// Which source rows a set of `SourceFlagState` values is authoritative for. An indexed copy inside the
/// scope that has no state, or whose state is deleted, is removed.
public enum SourceScope: Sendable, Hashable {
    /// Rows with `lower < ROWID <= upper`.
    case range(after: Int64, through: Int64)
    /// Exactly these rows.
    case rowIDs([Int64])
}

/// What one ``MailIndexStore/applySourceStates(_:scope:)`` call changed.
public struct SyncUpdateReport: Sendable, Hashable {
    /// Messages whose read, flagged, flag colour or junk value changed.
    public var updated: Int
    /// Mailbox copies removed because the source row is gone or deleted.
    public var removedCopies: Int
    /// Messages removed because their last copy went.
    public var removedMessages: Int
    /// Source row IDs of the messages updated, for the engine's hot set.
    public var updatedRowIDs: [Int64]

    public init(updated: Int = 0, removedCopies: Int = 0, removedMessages: Int = 0, updatedRowIDs: [Int64] = []) {
        self.updated = updated
        self.removedCopies = removedCopies
        self.removedMessages = removedMessages
        self.updatedRowIDs = updatedRowIDs
    }
}

/// Row counts the engine reports in its status.
public struct IndexCounts: Sendable, Hashable {
    public var indexed: Int
    public var quarantined: Int
    /// Indexed messages built without a complete message file (metadata only or a partial file).
    public var partialContent: Int

    public init(indexed: Int, quarantined: Int, partialContent: Int) {
        self.indexed = indexed
        self.quarantined = quarantined
        self.partialContent = partialContent
    }
}

/// An indexed mailbox copy whose content is incomplete.
public struct PartialCopy: Sendable, Hashable {
    public var sourceRowID: Int64
    public var mailboxURL: String
}

extension MailIndexStore {
    static let cursorKey = "source_high_water_rowid"

    /// The highest source `ROWID` the incremental pass has covered, or nil before the first pass.
    public func syncCursor() async throws(MailServiceError) -> Int64? {
        try await mapServiceErrors {
            try await pool.read { db in
                try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [Self.cursorKey])
                    .flatMap(Int64.init)
            }
        }
    }

    public func setSyncCursor(_ rowID: Int64) async throws(MailServiceError) {
        try await mapServiceErrors {
            try await pool.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO sync_state(key, value) VALUES (?, ?)
                        ON CONFLICT(key) DO UPDATE SET value = excluded.value
                        """,
                    arguments: [Self.cursorKey, String(rowID)])
            }
        }
    }

    public func indexCounts() async throws(MailServiceError) -> IndexCounts {
        try await mapServiceErrors {
            try await pool.read { db in
                IndexCounts(
                    indexed: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages") ?? 0,
                    quarantined: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM quarantine") ?? 0,
                    partialContent: try Int.fetchOne(
                        db, sql: "SELECT COUNT(*) FROM messages WHERE partial_content = 1") ?? 0)
            }
        }
    }

    /// Source row IDs of indexed copies with `ROWID > afterRowID` whose message content is incomplete,
    /// in `ROWID` order.
    public func partialCopies(afterRowID: Int64, limit: Int) async throws(MailServiceError) -> [PartialCopy] {
        try await mapServiceErrors {
            try await pool.read { db in
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT mm.source_rowid AS rowid, mb.url AS url
                        FROM message_mailboxes mm
                        JOIN messages m ON m.rid = mm.message_rid
                        JOIN mailboxes mb ON mb.id = mm.mailbox_id
                        WHERE m.partial_content = 1 AND mm.source_rowid > ?
                        ORDER BY mm.source_rowid LIMIT ?
                        """,
                    arguments: [afterRowID, max(0, limit)]
                ).map { PartialCopy(sourceRowID: $0["rowid"], mailboxURL: $0["url"]) }
            }
        }
    }

    /// Removes quarantine entries (the source row they describe is gone).
    public func clearQuarantine(sourceKeys: [String]) async throws(MailServiceError) {
        guard !sourceKeys.isEmpty else { return }
        try await mapServiceErrors {
            try await pool.write { db in
                for key in sourceKeys {
                    try db.execute(sql: "DELETE FROM quarantine WHERE source_key = ?", arguments: [key])
                }
            }
        }
    }

    /// Mirrors the source's current state into the index for the rows in `scope`, in one transaction.
    ///
    /// - A copy in scope with no state, or a deleted state, is removed. A message left with no copies is
    ///   removed with its addresses and attachments.
    /// - A live copy updates its message's read, flagged, flag colour and junk values when they differ. A
    ///   message filed in several mailboxes takes the state of its highest source `ROWID`, the same rule
    ///   ingest follows, so copies that disagree do not flip the index back and forth.
    ///
    /// Only differences are written; an unchanged message is not touched.
    /// Source rows of every indexed copy of these messages, in ROWID order.
    public func sourceRowIDs(messageIDs: [String]) async throws(MailServiceError) -> [Int64] {
        guard !messageIDs.isEmpty else { return [] }
        return try await mapServiceErrors {
            try await pool.read { db in
                var rows: [Int64] = []
                for start in stride(from: 0, to: messageIDs.count, by: 500) {
                    let chunk = Array(messageIDs[start..<min(start + 500, messageIDs.count)])
                    rows += try Int64.fetchAll(
                        db,
                        sql: """
                            SELECT mm.source_rowid FROM message_mailboxes mm JOIN messages m ON m.rid = mm.message_rid
                            WHERE m.id IN (\(databaseQuestionMarks(count: chunk.count)))
                            """,
                        arguments: StatementArguments(chunk))
                }
                return rows.sorted()
            }
        }
    }

    /// Drops removals older than `maxAge` and raises the floor below which `list_changes` cursors expire
    /// (decision 0019: 30 days).
    public func pruneRemovals(maxAge: TimeInterval = 30 * 86_400) async throws(MailServiceError) {
        let cutoff = epochSeconds(now()) - Int64(maxAge)
        try await mapServiceErrors {
            try await pool.write { db in
                guard
                    let top = try Int64.fetchOne(
                        db, sql: "SELECT MAX(seq) FROM removals WHERE removed_at < ?", arguments: [cutoff])
                else { return }
                try db.execute(sql: "DELETE FROM removals WHERE removed_at < ?", arguments: [cutoff])
                try db.execute(
                    sql: """
                        INSERT INTO sync_state(key, value) VALUES ('removals_floor', ?)
                        ON CONFLICT(key) DO UPDATE SET value = excluded.value
                        """,
                    arguments: [String(top)])
            }
        }
    }

    public func applySourceStates(
        _ states: [SourceFlagState], scope: SourceScope
    ) async throws(MailServiceError) -> SyncUpdateReport {
        var byRow: [Int64: SourceFlagState] = [:]
        for state in states { byRow[state.rowID] = state }
        let live = byRow
        return try await mapServiceErrors {
            try await pool.write { db in
                var copies: [(rid: Int64, mailbox: String, rowID: Int64)] = []
                func collect(_ rows: [Row]) {
                    copies += rows.map { ($0["message_rid"], $0["mailbox_id"], $0["source_rowid"]) }
                }
                switch scope {
                case .range(let lower, let upper):
                    collect(
                        try Row.fetchAll(
                            db,
                            sql: """
                                SELECT message_rid, mailbox_id, source_rowid FROM message_mailboxes
                                WHERE source_rowid > ? AND source_rowid <= ?
                                """,
                            arguments: [lower, upper]))
                case .rowIDs(let ids):
                    for start in stride(from: 0, to: ids.count, by: 500) {
                        let chunk = Array(ids[start..<min(start + 500, ids.count)])
                        collect(
                            try Row.fetchAll(
                                db,
                                sql: """
                                    SELECT message_rid, mailbox_id, source_rowid FROM message_mailboxes
                                    WHERE source_rowid IN (\(databaseQuestionMarks(count: chunk.count)))
                                    """,
                                arguments: StatementArguments(chunk)))
                    }
                }

                var report = SyncUpdateReport()
                var touched: Set<Int64> = []
                for copy in copies {
                    touched.insert(copy.rid)
                    if live[copy.rowID]?.deleted ?? true {
                        try db.execute(
                            sql: "DELETE FROM message_mailboxes WHERE message_rid = ? AND mailbox_id = ?",
                            arguments: [copy.rid, copy.mailbox])
                        report.removedCopies += 1
                    }
                }

                for rid in touched.sorted() {
                    let remaining = try Row.fetchAll(
                        db, sql: "SELECT source_rowid FROM message_mailboxes WHERE message_rid = ?",
                        arguments: [rid])
                    guard let top = remaining.map({ $0["source_rowid"] as Int64 }).max() else {
                        try db.execute(sql: "DELETE FROM messages WHERE rid = ?", arguments: [rid])
                        report.removedMessages += 1
                        continue
                    }
                    guard let state = live[top], !state.deleted,
                        let row = try Row.fetchOne(
                            db,
                            sql:
                                """
                                SELECT read, flagged, flag_color, junk, replied, forwarded, urgent, category,
                                mail_important FROM messages WHERE rid = ?
                                """,
                            arguments: [rid])
                    else { continue }
                    let color: Int? = state.flagged ? state.flagColor : nil
                    let changed =
                        (row["read"] as Bool) != state.read || (row["flagged"] as Bool) != state.flagged
                        || (row["flag_color"] as Int?) != color || (row["junk"] as Bool) != state.junk
                        || (row["replied"] as Bool) != state.replied || (row["forwarded"] as Bool) != state.forwarded
                        || (row["urgent"] as Bool) != state.urgent
                        || (row["category"] as String?) != state.category.stored
                        || (row["mail_important"] as Bool) != state.mailImportant
                    guard changed else { continue }
                    try db.execute(
                        sql: """
                            UPDATE messages SET read = ?, flagged = ?, flag_color = ?, junk = ?, replied = ?,
                            forwarded = ?, urgent = ?, category = ?, mail_important = ? WHERE rid = ?
                            """,
                        arguments: [
                            state.read, state.flagged, color, state.junk, state.replied, state.forwarded,
                            state.urgent, state.category.stored, state.mailImportant, rid,
                        ])
                    report.updated += 1
                    report.updatedRowIDs.append(top)
                }

                if report.updated + report.removedCopies > 0 {
                    try db.execute(
                        sql: """
                            INSERT INTO sync_state(key, value) VALUES ('index_as_of', ?)
                            ON CONFLICT(key) DO UPDATE SET value = excluded.value
                            """,
                        arguments: [String(epochSeconds(now()))])
                }
                return report
            }
        }
    }
}

extension EnvelopeIndexAdapter {
    /// Flag state of up to `limit` rows with `ROWID > afterRowID`, in `ROWID` order, deleted rows included
    /// (marked `deleted`). Page with the last returned `rowID`.
    public func flagStates(afterRowID: Int64, limit: Int) async throws(MailServiceError) -> [SourceFlagState] {
        guard (1...50_000).contains(limit) else {
            throw .invalidArgument(field: "limit", reason: "must be between 1 and 50000")
        }
        return try await readSupported { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT m.ROWID AS id, m.read AS read, m.flagged AS flagged, m.flag_color AS flag_color,
                           (m.flags >> 24) & 1 AS junk, (m.flags >> 2) & 1 AS replied, (m.flags >> 8) & 1 AS forwarded,
                           m.is_urgent AS urgent, m.deleted AS deleted, \(Self.categoryColumns)
                    FROM messages m LEFT JOIN message_global_data g ON g.ROWID = m.global_message_id
                    WHERE m.ROWID > ? ORDER BY m.ROWID LIMIT ?
                    """,
                arguments: [afterRowID, limit]
            ).map(Self.flagState)
        }
    }

    /// Flag state of the listed rows that still exist in the source (deleted rows included).
    public func flagStates(rowIDs: [Int64]) async throws(MailServiceError) -> [SourceFlagState] {
        guard !rowIDs.isEmpty else { return [] }
        return try await readSupported { db in
            var states: [SourceFlagState] = []
            for start in stride(from: 0, to: rowIDs.count, by: 500) {
                let chunk = Array(rowIDs[start..<min(start + 500, rowIDs.count)])
                states += try Row.fetchAll(
                    db,
                    sql: """
                        SELECT m.ROWID AS id, m.read AS read, m.flagged AS flagged, m.flag_color AS flag_color,
                           (m.flags >> 24) & 1 AS junk, (m.flags >> 2) & 1 AS replied, (m.flags >> 8) & 1 AS forwarded,
                           m.is_urgent AS urgent, m.deleted AS deleted, \(Self.categoryColumns)
                        FROM messages m LEFT JOIN message_global_data g ON g.ROWID = m.global_message_id
                        WHERE m.ROWID IN (\(databaseQuestionMarks(count: chunk.count)))
                        ORDER BY m.ROWID
                        """,
                    arguments: StatementArguments(chunk)
                ).map(Self.flagState)
            }
            return states
        }
    }

    private static func flagState(_ row: Row) -> SourceFlagState {
        let flagged: Bool = row["flagged"] ?? false
        let color: Int? = row["flag_color"]
        return SourceFlagState(
            rowID: row["id"], read: row["read"] ?? false, flagged: flagged, flagColor: flagged ? color : nil,
            junk: row["junk"] ?? false, replied: row["replied"] ?? false, forwarded: row["forwarded"] ?? false,
            urgent: row["urgent"] ?? false, category: categoryValue(row), mailImportant: importantValue(row),
            deleted: row["deleted"] ?? false)
    }

    /// The `message_global_data` columns behind Mail's category (decision 0024), aliased for `categoryValue`.
    static let categoryColumns =
        "g.model_category AS model_category, g.category_model_version AS category_version, g.model_high_impact AS high_impact"

    static func categoryValue(_ row: Row) -> SourceCategory {
        SourceCategory.from(code: row["model_category"], version: row["category_version"])
    }

    static func importantValue(_ row: Row) -> Bool {
        SourceCategory.important(row["high_impact"], version: row["category_version"])
    }
}
