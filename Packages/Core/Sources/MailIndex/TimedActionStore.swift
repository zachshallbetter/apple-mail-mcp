import Darwin
import Foundation
import GRDB
import MailModel

/// Follow-ups and snoozes (decision 0022), in a database of their own beside the index, so rebuilding the index keeps
/// them. Rows hold project IDs and dates, never message text: subjects are read from the index when listed.
public final class TimedActionStore: Sendable {
    public struct FollowUpRow: Sendable, Hashable {
        public var id: String
        public var threadID: String
        public var messageID: String
        public var accountID: String
        public var setAt: Date
        public var due: Date
        public var note: String?
        public var reminderID: String?

        public init(
            id: String, threadID: String, messageID: String, accountID: String, setAt: Date, due: Date, note: String?,
            reminderID: String?
        ) {
            self.id = id
            self.threadID = threadID
            self.messageID = messageID
            self.accountID = accountID
            self.setAt = setAt
            self.due = due
            self.note = note
            self.reminderID = reminderID
        }
    }

    public struct SnoozeRow: Sendable, Hashable {
        public var messageID: String
        public var accountID: String
        /// Where the message was snoozed to, and where it returns.
        public var snoozedMailboxID: String
        public var returnMailboxID: String
        public var until: Date
        public var state: SnoozedState
        public var createdAt: Date

        public init(
            messageID: String, accountID: String, snoozedMailboxID: String, returnMailboxID: String, until: Date,
            state: SnoozedState, createdAt: Date
        ) {
            self.messageID = messageID
            self.accountID = accountID
            self.snoozedMailboxID = snoozedMailboxID
            self.returnMailboxID = returnMailboxID
            self.until = until
            self.state = state
            self.createdAt = createdAt
        }
    }

    let queue: DatabaseQueue
    let organizeCommitGate = OrganizeCommitGate()
    let organizeCheckpointObserver: (@Sendable (String, String) async throws(MailServiceError) -> Void)?
    let journalPath: String
    let journalDevice: dev_t
    let journalInode: ino_t

    public init(
        path: String,
        organizeCheckpointObserver: (@Sendable (String, String) async throws(MailServiceError) -> Void)? = nil
    ) throws(MailServiceError) {
        self.organizeCheckpointObserver = organizeCheckpointObserver
        do {
            let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw MailServiceError.internalError(reason: "cannot open actions store") }
            var info = stat()
            let hasInfo = fstat(fd, &info) == 0
            let isRegularFile = (info.st_mode & S_IFMT) == S_IFREG
            let isOwnerOnly = info.st_uid == getuid() && (info.st_mode & 0o077) == 0
            let valid = hasInfo && isRegularFile && isOwnerOnly && info.st_nlink == 1
            close(fd)
            guard valid else { throw MailServiceError.policyDenied(reason: "unsafe actions store") }
            journalPath = path
            journalDevice = info.st_dev
            journalInode = info.st_ino
            var configuration = Configuration()
            configuration.busyMode = .timeout(5)
            configuration.prepareDatabase { db in
                try db.execute(sql: "PRAGMA synchronous = FULL")
            }
            queue = try DatabaseQueue(path: path, configuration: configuration)
            try Self.migrator.migrate(queue)
            try queue.read { db in
                guard
                    try Int.fetchOne(db, sql: "SELECT format_version FROM organize_journal_meta WHERE singleton=1") == 1
                else {
                    throw MailServiceError.schemaUnsupported(fingerprint: "organize-journal")
                }
            }
        } catch let error as MailServiceError {
            throw error
        } catch let error as DatabaseError {
            throw mapDatabaseError(error)
        } catch {
            throw .internalError(reason: "timed action store: \(type(of: error))")
        }
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(
                sql: """
                    CREATE TABLE follow_ups (
                        id TEXT PRIMARY KEY NOT NULL,
                        thread_id TEXT NOT NULL,
                        message_id TEXT NOT NULL,
                        account_id TEXT NOT NULL,
                        set_at INTEGER NOT NULL,
                        due INTEGER NOT NULL,
                        note TEXT,
                        reminder_id TEXT
                    ) STRICT;
                    CREATE TABLE snoozes (
                        message_id TEXT PRIMARY KEY NOT NULL,
                        account_id TEXT NOT NULL,
                        snoozed_mailbox_id TEXT NOT NULL,
                        return_mailbox_id TEXT NOT NULL,
                        until INTEGER NOT NULL,
                        state TEXT NOT NULL CHECK (state IN ('snoozed', 'returned', 'moved_away', 'failed')),
                        created_at INTEGER NOT NULL
                    ) STRICT;
                    CREATE INDEX snoozes_due ON snoozes(state, until);
                    """)
        }
        // Templates and scheduled sends (decision 0023).
        migrator.registerMigration("v2") { db in
            try db.execute(
                sql: """
                    CREATE TABLE templates (
                        name TEXT PRIMARY KEY NOT NULL,
                        subject TEXT NOT NULL,
                        body TEXT NOT NULL,
                        updated_at INTEGER NOT NULL
                    ) STRICT;
                    CREATE TABLE scheduled_sends (
                        id TEXT PRIMARY KEY NOT NULL,
                        draft_id TEXT NOT NULL,
                        account_id TEXT NOT NULL,
                        draft_digest TEXT NOT NULL,
                        at INTEGER NOT NULL,
                        state TEXT NOT NULL CHECK (state IN ('scheduled', 'sent', 'failed', 'missed', 'cancelled')),
                        created_at INTEGER NOT NULL,
                        error_json TEXT
                    ) STRICT;
                    CREATE INDEX scheduled_sends_due ON scheduled_sends(state, at);
                    """)
        }
        // Standing cleanups and their run history (decision 0027). Moves keep IDs only; a review reads subjects from
        // the index.
        migrator.registerMigration("v3") { db in
            try db.execute(
                sql: """
                    CREATE TABLE cleanups (
                        id TEXT PRIMARY KEY NOT NULL,
                        name TEXT NOT NULL UNIQUE,
                        query TEXT NOT NULL,
                        mailbox_id TEXT NOT NULL,
                        account_id TEXT NOT NULL,
                        keep TEXT NOT NULL,
                        action TEXT NOT NULL CHECK (action IN ('archive', 'trash')),
                        state TEXT NOT NULL CHECK (state IN ('active', 'paused_grew')),
                        confirmed_count INTEGER NOT NULL,
                        created_at INTEGER NOT NULL,
                        updated_at INTEGER NOT NULL,
                        last_run_at INTEGER,
                        last_run_moved INTEGER
                    ) STRICT;
                    CREATE TABLE cleanup_runs (
                        id TEXT PRIMARY KEY NOT NULL,
                        cleanup_id TEXT NOT NULL,
                        cleanup_name TEXT NOT NULL,
                        at INTEGER NOT NULL,
                        moved INTEGER NOT NULL
                    ) STRICT;
                    CREATE INDEX cleanup_runs_at ON cleanup_runs(at);
                    CREATE TABLE cleanup_moves (
                        run_id TEXT NOT NULL REFERENCES cleanup_runs(id) ON DELETE CASCADE,
                        message_id TEXT NOT NULL,
                        from_mailbox_id TEXT NOT NULL,
                        to_mailbox_id TEXT NOT NULL,
                        restored INTEGER NOT NULL DEFAULT 0,
                        PRIMARY KEY (run_id, message_id)
                    ) STRICT, WITHOUT ROWID;
                    """)
        }
        migrator.registerMigration("v4-organize-journal") { db in
            try Self.createOrganizeJournal(db)
        }
        migrator.registerMigration("v5-organize-recovery-workflows") { db in
            try db.execute(
                sql: """
                    ALTER TABLE organize_items ADD COLUMN dispatch_boot TEXT;
                    ALTER TABLE cleanups ADD COLUMN last_run_id TEXT;
                    CREATE TABLE organize_cleanup_links (
                        operation_id TEXT PRIMARY KEY NOT NULL REFERENCES organize_operations(id) ON DELETE CASCADE,
                        run_id TEXT NOT NULL REFERENCES cleanup_runs(id), restoring INTEGER NOT NULL CHECK(restoring IN (0,1))
                    ) STRICT;
                    """)
        }
        return migrator
    }

    // MARK: Follow-ups

    public func addFollowUp(_ row: FollowUpRow) async throws(MailServiceError) {
        try await mapServiceErrors {
            try await queue.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO follow_ups (id, thread_id, message_id, account_id, set_at, due, note, reminder_id)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        row.id, row.threadID, row.messageID, row.accountID, Self.seconds(row.setAt),
                        Self.seconds(row.due), row.note, row.reminderID,
                    ])
            }
        }
    }

    /// Every follow-up, soonest due first.
    public func followUps() async throws(MailServiceError) -> [FollowUpRow] {
        try await mapServiceErrors {
            try await queue.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM follow_ups ORDER BY due, id").map(Self.followUp)
            }
        }
    }

    /// Removes a follow-up and returns it; nil when there is none.
    public func removeFollowUp(id: String) async throws(MailServiceError) -> FollowUpRow? {
        try await mapServiceErrors {
            try await queue.write { db in
                guard let row = try Row.fetchOne(db, sql: "SELECT * FROM follow_ups WHERE id = ?", arguments: [id])
                else { return nil }
                try db.execute(sql: "DELETE FROM follow_ups WHERE id = ?", arguments: [id])
                return Self.followUp(row)
            }
        }
    }

    // MARK: Snoozes

    /// Records snoozed messages; a message snoozed again replaces its earlier row.
    public func addSnoozes(_ rows: [SnoozeRow]) async throws(MailServiceError) {
        try await mapServiceErrors {
            try await queue.write { db in
                for row in rows {
                    try db.execute(
                        sql: """
                            INSERT OR REPLACE INTO snoozes
                                (message_id, account_id, snoozed_mailbox_id, return_mailbox_id, until, state, created_at)
                            VALUES (?, ?, ?, ?, ?, ?, ?)
                            """,
                        arguments: [
                            row.messageID, row.accountID, row.snoozedMailboxID, row.returnMailboxID,
                            Self.seconds(row.until), row.state.rawValue, Self.seconds(row.createdAt),
                        ])
                }
            }
        }
    }

    /// Every snooze row, newest first.
    public func snoozes() async throws(MailServiceError) -> [SnoozeRow] {
        try await mapServiceErrors {
            try await queue.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM snoozes ORDER BY created_at DESC, message_id")
                    .map(Self.snooze)
            }
        }
    }

    /// Messages still snoozed whose time has come, soonest first.
    public func dueSnoozes(at now: Date) async throws(MailServiceError) -> [SnoozeRow] {
        try await mapServiceErrors {
            try await queue.read { db in
                try Row.fetchAll(
                    db, sql: "SELECT * FROM snoozes WHERE state = 'snoozed' AND until <= ? ORDER BY until, message_id",
                    arguments: [Self.seconds(now)]
                ).map(Self.snooze)
            }
        }
    }

    /// Drops snooze rows, for messages whose move to Snoozed failed.
    public func removeSnoozes(messageIDs: [String]) async throws(MailServiceError) {
        guard !messageIDs.isEmpty else { return }
        try await mapServiceErrors {
            try await queue.write { db in
                try db.execute(
                    sql: "DELETE FROM snoozes WHERE message_id IN (\(databaseQuestionMarks(count: messageIDs.count)))",
                    arguments: StatementArguments(messageIDs))
            }
        }
    }

    public func settleSnooze(messageID: String, state: SnoozedState) async throws(MailServiceError) {
        try await mapServiceErrors {
            try await queue.write { db in
                try db.execute(
                    sql: "UPDATE snoozes SET state = ? WHERE message_id = ?", arguments: [state.rawValue, messageID])
            }
        }
    }

    // MARK: Templates

    public struct TemplateRow: Sendable, Hashable {
        public var name: String
        public var subject: String
        public var body: String
        public var updatedAt: Date

        public init(name: String, subject: String, body: String, updatedAt: Date) {
            self.name = name
            self.subject = subject
            self.body = body
            self.updatedAt = updatedAt
        }
    }

    public func saveTemplate(_ row: TemplateRow) async throws(MailServiceError) {
        try await mapServiceErrors {
            try await queue.write { db in
                try db.execute(
                    sql: "INSERT OR REPLACE INTO templates (name, subject, body, updated_at) VALUES (?, ?, ?, ?)",
                    arguments: [row.name, row.subject, row.body, Self.seconds(row.updatedAt)])
            }
        }
    }

    public func templates() async throws(MailServiceError) -> [TemplateRow] {
        try await mapServiceErrors {
            try await queue.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM templates ORDER BY name").map {
                    TemplateRow(
                        name: $0["name"], subject: $0["subject"], body: $0["body"],
                        updatedAt: Self.date($0["updated_at"]))
                }
            }
        }
    }

    /// True when a template was removed.
    public func deleteTemplate(name: String) async throws(MailServiceError) -> Bool {
        try await mapServiceErrors {
            try await queue.write { db in
                try db.execute(sql: "DELETE FROM templates WHERE name = ?", arguments: [name])
                return db.changesCount > 0
            }
        }
    }

    // MARK: Scheduled sends

    public struct ScheduledSendRow: Sendable, Hashable {
        public var id: String
        public var draftID: String
        public var accountID: String
        /// The d2 digest the user confirmed.
        public var draftDigest: String
        public var at: Date
        public var state: ScheduledSendState
        public var createdAt: Date
        public var error: MailServiceError?

        public init(
            id: String, draftID: String, accountID: String, draftDigest: String, at: Date, state: ScheduledSendState,
            createdAt: Date, error: MailServiceError? = nil
        ) {
            self.id = id
            self.draftID = draftID
            self.accountID = accountID
            self.draftDigest = draftDigest
            self.at = at
            self.state = state
            self.createdAt = createdAt
            self.error = error
        }
    }

    public func addScheduledSend(_ row: ScheduledSendRow) async throws(MailServiceError) {
        try await mapServiceErrors {
            try await queue.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO scheduled_sends (id, draft_id, account_id, draft_digest, at, state, created_at)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        row.id, row.draftID, row.accountID, row.draftDigest, Self.seconds(row.at), row.state.rawValue,
                        Self.seconds(row.createdAt),
                    ])
            }
        }
    }

    /// Every scheduled send, soonest first.
    public func scheduledSends() async throws(MailServiceError) -> [ScheduledSendRow] {
        try await mapServiceErrors {
            try await queue.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM scheduled_sends ORDER BY at, id").map(Self.scheduledSend)
            }
        }
    }

    /// Sends still scheduled whose time has come, soonest first.
    public func dueScheduledSends(at now: Date) async throws(MailServiceError) -> [ScheduledSendRow] {
        try await mapServiceErrors {
            try await queue.read { db in
                try Row.fetchAll(
                    db, sql: "SELECT * FROM scheduled_sends WHERE state = 'scheduled' AND at <= ? ORDER BY at, id",
                    arguments: [Self.seconds(now)]
                ).map(Self.scheduledSend)
            }
        }
    }

    /// Moves a send out of `scheduled`, once: returns false when it had already left that state (sent, cancelled),
    /// so a send and a cancel racing each other settle it only one way.
    public func settleScheduledSend(id: String, state: ScheduledSendState, error: MailServiceError? = nil)
        async throws(MailServiceError) -> Bool
    {
        let errorJSON = error.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        return try await mapServiceErrors {
            try await queue.write { db in
                try db.execute(
                    sql: "UPDATE scheduled_sends SET state = ?, error_json = ? WHERE id = ? AND state = 'scheduled'",
                    arguments: [state.rawValue, errorJSON, id])
                return db.changesCount > 0
            }
        }
    }

    // MARK: Cleanups (decision 0027)

    /// How long run history is kept: long enough for a month's review and its restores.
    public static let cleanupHistoryDays = 90

    public struct CleanupMoveRow: Sendable, Hashable {
        public var runID: String
        public var cleanupID: String
        public var cleanupName: String
        public var at: Date
        public var messageID: String
        public var fromMailboxID: String
        public var toMailboxID: String
        public var restored: Bool
    }

    public func cleanups() async throws(MailServiceError) -> [Cleanup] {
        try await mapServiceErrors {
            try await queue.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM cleanups ORDER BY name").map(Self.cleanup)
            }
        }
    }

    /// Inserts or replaces a cleanup by ID. A name another cleanup already uses is refused by the UNIQUE constraint.
    public func saveCleanup(_ cleanup: Cleanup) async throws(MailServiceError) {
        try await mapServiceErrors {
            try await queue.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO cleanups (id, name, query, mailbox_id, account_id, keep, action, state,
                            confirmed_count, created_at, updated_at, last_run_at, last_run_moved)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET name = excluded.name, query = excluded.query,
                            mailbox_id = excluded.mailbox_id, account_id = excluded.account_id, keep = excluded.keep,
                            action = excluded.action, state = excluded.state,
                            confirmed_count = excluded.confirmed_count, updated_at = excluded.updated_at,
                            last_run_at = excluded.last_run_at, last_run_moved = excluded.last_run_moved
                        """,
                    arguments: [
                        cleanup.id, cleanup.definition.name, cleanup.definition.query, cleanup.definition.mailboxID,
                        cleanup.accountID, cleanup.definition.keep.text, cleanup.definition.action.rawValue,
                        cleanup.state.rawValue, cleanup.confirmedCount, Self.seconds(cleanup.createdAt),
                        Self.seconds(cleanup.updatedAt), cleanup.lastRunAt.map(Self.seconds), cleanup.lastRunMoved,
                    ])
            }
        }
    }

    public func removeCleanup(id: String) async throws(MailServiceError) -> Bool {
        try await mapServiceErrors {
            try await queue.write { db in
                try db.execute(sql: "DELETE FROM cleanups WHERE id = ?", arguments: [id])
                return db.changesCount > 0
            }
        }
    }

    /// Records a run and what it moved, updates the cleanup's last run, and drops history older than
    /// `cleanupHistoryDays`, in one transaction.
    public func recordCleanupRun(
        runID: String, cleanup: Cleanup, at: Date, moves: [(messageID: String, from: String, to: String)]
    ) async throws(MailServiceError) {
        let horizon = Self.seconds(at) - Int64(Self.cleanupHistoryDays) * 86_400
        try await mapServiceErrors {
            try await queue.write { db in
                try db.execute(
                    sql: "INSERT INTO cleanup_runs (id, cleanup_id, cleanup_name, at, moved) VALUES (?, ?, ?, ?, ?)",
                    arguments: [runID, cleanup.id, cleanup.definition.name, Self.seconds(at), moves.count])
                for move in moves {
                    try db.execute(
                        sql: """
                            INSERT INTO cleanup_moves (run_id, message_id, from_mailbox_id, to_mailbox_id)
                            VALUES (?, ?, ?, ?)
                            """,
                        arguments: [runID, move.messageID, move.from, move.to])
                }
                try db.execute(
                    sql: "UPDATE cleanups SET last_run_at = ?, last_run_moved = ?, last_run_id = ? WHERE id = ?",
                    arguments: [Self.seconds(at), moves.count, runID, cleanup.id])
                // Restored moves outlive the horizon: they keep the cleanup from moving those messages again.
                try db.execute(
                    sql: """
                        DELETE FROM cleanup_moves
                        WHERE restored = 0 AND run_id NOT IN (SELECT run_id FROM organize_cleanup_links) AND run_id IN (SELECT id FROM cleanup_runs WHERE at < ?)
                        """,
                    arguments: [horizon])
                try db.execute(
                    sql:
                        "DELETE FROM cleanup_runs WHERE at < ? AND id NOT IN (SELECT run_id FROM cleanup_moves) AND id NOT IN (SELECT run_id FROM organize_cleanup_links)",
                    arguments: [horizon])
            }
        }
    }

    /// Moves since `since`, newest run first. With `cleanupID`, that cleanup's only.
    public func cleanupMoves(since: Date, cleanupID: String? = nil) async throws(MailServiceError) -> [CleanupMoveRow] {
        try await mapServiceErrors {
            try await queue.read { db in
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT r.id AS run_id, r.cleanup_id, r.cleanup_name, r.at, m.message_id, m.from_mailbox_id,
                               m.to_mailbox_id, m.restored
                        FROM cleanup_moves m JOIN cleanup_runs r ON r.id = m.run_id
                        WHERE r.at >= ? AND (? IS NULL OR r.cleanup_id = ?)
                        ORDER BY r.at DESC, r.id, m.message_id
                        """,
                    arguments: [Self.seconds(since), cleanupID, cleanupID]
                ).map(Self.cleanupMove)
            }
        }
    }

    /// The moves of one run, or of these messages in any run, not yet restored.
    public func unrestoredMoves(runID: String?, messageIDs: [String]) async throws(MailServiceError)
        -> [CleanupMoveRow]
    {
        try await mapServiceErrors {
            try await queue.read { db in
                var rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT r.id AS run_id, r.cleanup_id, r.cleanup_name, r.at, m.message_id, m.from_mailbox_id,
                               m.to_mailbox_id, m.restored
                        FROM cleanup_moves m JOIN cleanup_runs r ON r.id = m.run_id
                        WHERE m.restored = 0 AND (r.id = ? OR m.message_id IN (SELECT value FROM json_each(?)))
                        ORDER BY r.at DESC, m.message_id
                        """,
                    arguments: [runID, String(data: try JSONEncoder().encode(messageIDs), encoding: .utf8)]
                ).map(Self.cleanupMove)
                // A message moved by several runs is restored from its latest move only.
                var seen: Set<String> = []
                rows = rows.filter { seen.insert($0.messageID).inserted }
                return rows
            }
        }
    }

    /// Messages this cleanup moved that were restored. Its runs leave them where they are.
    public func restoredMessageIDs(cleanupID: String) async throws(MailServiceError) -> Set<String> {
        try await mapServiceErrors {
            try await queue.read { db in
                Set(
                    try String.fetchAll(
                        db,
                        sql: """
                            SELECT DISTINCT m.message_id FROM cleanup_moves m JOIN cleanup_runs r ON r.id = m.run_id
                            WHERE r.cleanup_id = ? AND m.restored = 1
                            """,
                        arguments: [cleanupID]))
            }
        }
    }

    public func markRestored(runID: String, messageIDs: [String]) async throws(MailServiceError) {
        guard !messageIDs.isEmpty else { return }
        try await mapServiceErrors {
            try await queue.write { db in
                for id in messageIDs {
                    try db.execute(
                        sql: "UPDATE cleanup_moves SET restored = 1 WHERE run_id = ? AND message_id = ?",
                        arguments: [runID, id])
                }
            }
        }
    }

    // MARK: Rows

    private static func seconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970.rounded(.down)) }

    private static func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }

    private static func followUp(_ row: Row) -> FollowUpRow {
        FollowUpRow(
            id: row["id"], threadID: row["thread_id"], messageID: row["message_id"], accountID: row["account_id"],
            setAt: date(row["set_at"]), due: date(row["due"]), note: row["note"], reminderID: row["reminder_id"])
    }

    private static func scheduledSend(_ row: Row) throws -> ScheduledSendRow {
        guard let state = ScheduledSendState(rawValue: row["state"]) else {
            throw MailServiceError.internalError(reason: "unknown scheduled send state")
        }
        let error = (row["error_json"] as String?).flatMap {
            try? JSONDecoder().decode(MailServiceError.self, from: Data($0.utf8))
        }
        return ScheduledSendRow(
            id: row["id"], draftID: row["draft_id"], accountID: row["account_id"], draftDigest: row["draft_digest"],
            at: date(row["at"]), state: state, createdAt: date(row["created_at"]), error: error)
    }

    /// An unknown keep, action or state is an error, never a guess.
    private static func cleanup(_ row: Row) throws -> Cleanup {
        guard let keep = CleanupKeep(parsing: row["keep"]), let action = CleanupAction(rawValue: row["action"]),
            let state = CleanupState(rawValue: row["state"])
        else { throw MailServiceError.internalError(reason: "unknown stored cleanup value") }
        let lastRun: Int64? = row["last_run_at"]
        return Cleanup(
            id: row["id"],
            definition: CleanupDefinition(
                name: row["name"], query: row["query"], mailboxID: row["mailbox_id"], keep: keep, action: action),
            accountID: row["account_id"], state: state, confirmedCount: row["confirmed_count"],
            createdAt: date(row["created_at"]), updatedAt: date(row["updated_at"]), lastRunAt: lastRun.map(date),
            lastRunMoved: row["last_run_moved"])
    }

    private static func cleanupMove(_ row: Row) -> CleanupMoveRow {
        CleanupMoveRow(
            runID: row["run_id"], cleanupID: row["cleanup_id"], cleanupName: row["cleanup_name"], at: date(row["at"]),
            messageID: row["message_id"], fromMailboxID: row["from_mailbox_id"], toMailboxID: row["to_mailbox_id"],
            restored: row["restored"])
    }

    /// An unknown state is an error, never a guess (the CHECK constraint should make it impossible).
    private static func snooze(_ row: Row) throws -> SnoozeRow {
        guard let state = SnoozedState(rawValue: row["state"]) else {
            throw MailServiceError.internalError(reason: "unknown snooze state")
        }
        return SnoozeRow(
            messageID: row["message_id"], accountID: row["account_id"], snoozedMailboxID: row["snoozed_mailbox_id"],
            returnMailboxID: row["return_mailbox_id"], until: date(row["until"]), state: state,
            createdAt: date(row["created_at"]))
    }
}
