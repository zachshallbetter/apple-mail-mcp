import CryptoKit
import Foundation
import GRDB
import MailModel

/// Reads Mail's Envelope Index without writing to it (decision 0005).
///
/// - Every read opens its own connection with `SQLITE_OPEN_READONLY` (plus `query_only`), runs one short
///   read transaction and closes. Nothing is held between reads, so Mail is never blocked.
/// - `SQLITE_BUSY` or `SQLITE_LOCKED` is retried a bounded number of times, then reported as
///   `MailServiceError.sourceBusy`.
/// - The schema fingerprint is the SHA-256 of the sorted DDL in `sqlite_master`. Data is read only when the
///   fingerprint is in `supportedFingerprints`; any other fingerprint is `schemaUnsupported`, never a guess.
///
/// Columns this adapter maps, verified against Mail `V10` on macOS 27.2.1 (2026-11-17, 17,141 messages):
/// - `messages`: `ROWID`, `global_message_id` (to `message_global_data.ROWID`; `messages.message_id` does not
///   join), `subject_prefix` + `subject` (to `subjects`; the display subject is prefix then subject), `sender`
///   (to `addresses`), `date_sent`, `date_received` (Unix seconds), `mailbox` (to `mailboxes`), `read`,
///   `flagged`, `flag_color`, `deleted`, `size`, `conversation_id`, `is_urgent`, and `flags`, Mail's message
///   bitfield: bit 24 is "junk" (there is no `junk` column; bits 0, 1 and 4 agree with `read`, `deleted` and
///   `flagged`), bit 2 is "replied" and bit 8 "forwarded" (checked against Mail's `was replied to` and
///   `was forwarded` for 60 and 9 messages, 2026-11-17)
/// - `subjects(ROWID, subject)`, `addresses(ROWID, address, comment)`
/// - `recipients(message, address, type, position)` with `type` 0 = To, 1 = Cc (Bcc is not read)
/// - `mailboxes(ROWID, url, total_count, unread_count)`
/// - `message_global_data(ROWID, message_id_header, model_category, category_model_version, model_high_impact)`;
///   the category codes are read only for model versions 2 and 3 (decision 0024, `SourceCategory`)
public final class EnvelopeIndexAdapter: Sendable {
    public enum SchemaStatus: Sendable, Hashable {
        case supported(fingerprint: String)
        case unsupported(fingerprint: String)

        public var fingerprint: String {
            switch self {
            case .supported(let value), .unsupported(let value): value
            }
        }
    }

    /// Bounded retry for a busy source.
    public struct BusyRetry: Sendable, Hashable {
        public var attempts: Int
        public var delay: Duration

        public init(attempts: Int, delay: Duration) {
            self.attempts = attempts
            self.delay = delay
        }

        public static let `default` = BusyRetry(attempts: 5, delay: .milliseconds(100))
    }

    /// Schema fingerprints verified against a real Mail install, with the columns above checked by aggregate
    /// queries (no message content read). Pass these, plus any the host app adds after its own check, as
    /// `supportedFingerprints`.
    /// - `ccc3423f…4b37`: Mail `V10`, macOS 27.2.1, 2026-11-17 (docs/spikes/s3-s4-real-mail-read.md).
    public static let verifiedFingerprints: Set<String> = [
        "ccc3423fb9ec34925568eecd53c59be78b302211e3ba79349e53e2abce884b37"
    ]

    public let path: String
    public let supportedFingerprints: Set<String>
    private let retry: BusyRetry

    public init(path: String, supportedFingerprints: Set<String>, retry: BusyRetry = .default) {
        self.path = path
        self.supportedFingerprints = supportedFingerprints
        self.retry = retry
    }

    /// SHA-256 (lowercase hex) of the non-internal `sqlite_master.sql` values in byte order, joined by LF.
    static func fingerprint(_ db: Database) throws -> String {
        let ddl = try String.fetchAll(
            db,
            sql: "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%' ORDER BY sql")
        let digest = SHA256.hash(data: Array(ddl.joined(separator: "\n").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The fingerprint of the source and whether this adapter supports it.
    public func schemaStatus() async throws(MailServiceError) -> SchemaStatus {
        let allowed = supportedFingerprints
        return try await read { db in
            let value = try Self.fingerprint(db)
            return allowed.contains(value) ? .supported(fingerprint: value) : .unsupported(fingerprint: value)
        }
    }

    public func mailboxes() async throws(MailServiceError) -> [SourceMailbox] {
        try await readSupported { db in
            try Row.fetchAll(
                db, sql: "SELECT ROWID AS id, url, total_count, unread_count FROM mailboxes ORDER BY ROWID"
            )
            .compactMap { row -> SourceMailbox? in
                guard let url: String = row["url"] else { return nil }
                return SourceMailbox(
                    rowID: row["id"], url: url, totalCount: row["total_count"] ?? 0,
                    unreadCount: row["unread_count"] ?? 0)
            }
        }
    }

    /// The highest `messages.ROWID`, or 0 when the table is empty.
    public func maxRowID() async throws(MailServiceError) -> Int64 {
        try await readSupported { db in
            try Int64.fetchOne(db, sql: "SELECT MAX(ROWID) FROM messages") ?? 0
        }
    }

    /// Up to `limit` live (not deleted) messages with `ROWID` greater than `afterRowID`, in `ROWID`
    /// order. Page with the last returned `rowID` for a full build; use the previous maximum for an
    /// incremental pass. Messages in a mailbox with no usable URL are skipped.
    public func messages(afterRowID: Int64, limit: Int) async throws(MailServiceError) -> [SourceMessage] {
        guard (1...10_000).contains(limit) else {
            throw .invalidArgument(field: "limit", reason: "must be between 1 and 10000")
        }
        return try await readSupported { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT m.ROWID AS id, mb.url AS mailbox_url, g.message_id_header AS message_id_header,
                           CASE WHEN s.subject IS NULL AND COALESCE(m.subject_prefix, '') = '' THEN NULL
                                ELSE COALESCE(m.subject_prefix, '') || COALESCE(s.subject, '') END AS subject,
                           a.address AS from_address, a.comment AS from_name,
                           m.date_received AS date_received, m.date_sent AS date_sent, m.size AS size,
                           m.read AS read, m.flagged AS flagged, m.flag_color AS flag_color, (m.flags >> 24) & 1 AS junk,
                           (m.flags >> 2) & 1 AS replied, (m.flags >> 8) & 1 AS forwarded, m.is_urgent AS urgent,
                           m.conversation_id AS conversation_id, \(Self.categoryColumns)
                    FROM messages m
                    JOIN mailboxes mb ON mb.ROWID = m.mailbox
                    LEFT JOIN message_global_data g ON g.ROWID = m.global_message_id
                    LEFT JOIN subjects s ON s.ROWID = m.subject
                    LEFT JOIN addresses a ON a.ROWID = m.sender
                    WHERE m.ROWID > ? AND m.deleted = 0
                    ORDER BY m.ROWID LIMIT ?
                    """,
                arguments: [afterRowID, limit])

            // Thread roots for the batch's conversations in one query per chunk. A correlated subquery per row made
            // SQLite pick Mail's `deleted` index and scan the table for every message (real V10 data, 2026-11-17);
            // `+m2.deleted` keeps that index out so the conversation_id indexes are used.
            var roots: [Int64: String] = [:]
            let conversations = Array(Set(rows.compactMap { $0["conversation_id"] as Int64? }))
            for chunk in stride(from: 0, to: conversations.count, by: 500).map({
                Array(conversations[$0..<min($0 + 500, conversations.count)])
            }) {
                let marks = databaseQuestionMarks(count: chunk.count)
                let rootRows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT m2.conversation_id AS conversation_id, g2.message_id_header AS header
                        FROM messages m2 JOIN message_global_data g2 ON g2.ROWID = m2.global_message_id
                        WHERE m2.conversation_id IN (\(marks)) AND +m2.deleted = 0
                          AND g2.message_id_header IS NOT NULL AND g2.message_id_header <> ''
                        ORDER BY m2.conversation_id, COALESCE(m2.date_sent, m2.date_received), m2.ROWID
                        """,
                    arguments: StatementArguments(chunk))
                for row in rootRows {
                    let conversation: Int64 = row["conversation_id"]
                    if roots[conversation] == nil { roots[conversation] = row["header"] }
                }
            }

            var recipients: [Int64: (to: [Address], cc: [Address])] = [:]
            let ids = rows.map { $0["id"] as Int64 }
            for chunk in stride(from: 0, to: ids.count, by: 500).map({ Array(ids[$0..<min($0 + 500, ids.count)]) }) {
                let marks = databaseQuestionMarks(count: chunk.count)
                let recipientRows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT r.message AS message, r.type AS type, a.address AS address, a.comment AS name
                        FROM recipients r JOIN addresses a ON a.ROWID = r.address
                        WHERE r.message IN (\(marks)) AND r.type IN (0, 1)
                        ORDER BY r.message, r.type, r.position, r.ROWID
                        """,
                    arguments: StatementArguments(chunk))
                for row in recipientRows {
                    guard let email: String = row["address"] else { continue }
                    let address = Address(name: row["name"], email: email)
                    let message: Int64 = row["message"]
                    let type: Int = row["type"]
                    var entry = recipients[message] ?? ([], [])
                    if type == 0 { entry.to.append(address) } else { entry.cc.append(address) }
                    recipients[message] = entry
                }
            }

            return rows.compactMap { row -> SourceMessage? in
                guard let url: String = row["mailbox_url"] else { return nil }
                let id: Int64 = row["id"]
                let received: Int64? = row["date_received"]
                let sent: Int64? = row["date_sent"]
                let from = (row["from_address"] as String?).map { Address(name: row["from_name"], email: $0) }
                let flagged: Bool = row["flagged"] ?? false
                let color: Int? = row["flag_color"]
                return SourceMessage(
                    rowID: id, mailboxURL: url, messageIDHeader: row["message_id_header"],
                    subject: row["subject"], from: from, to: recipients[id]?.to ?? [], cc: recipients[id]?.cc ?? [],
                    dateReceived: Date(timeIntervalSince1970: Double(received ?? sent ?? 0)),
                    dateSent: sent.map { Date(timeIntervalSince1970: Double($0)) }, size: row["size"] ?? 0,
                    read: row["read"] ?? false, flagged: flagged, flagColor: flagged ? color : nil,
                    junk: row["junk"] ?? false, replied: row["replied"] ?? false,
                    forwarded: row["forwarded"] ?? false, urgent: row["urgent"] ?? false,
                    category: Self.categoryValue(row), mailImportant: Self.importantValue(row),
                    conversationRootMessageID: (row["conversation_id"] as Int64?).flatMap { roots[$0] })
            }
        }
    }

    // MARK: Reading

    /// One short read-only transaction after the fingerprint check (also used by `SyncUpdates`).
    func readSupported<T: Sendable>(
        _ body: @escaping @Sendable (Database) throws -> T
    ) async throws(MailServiceError) -> T {
        let allowed = supportedFingerprints
        return try await read { db in
            let value = try Self.fingerprint(db)
            guard allowed.contains(value) else { throw MailServiceError.schemaUnsupported(fingerprint: value) }
            return try body(db)
        }
    }

    private func read<T: Sendable>(
        _ body: @escaping @Sendable (Database) throws -> T
    ) async throws(MailServiceError) -> T {
        guard FileManager.default.fileExists(atPath: path) else {
            throw .internalError(reason: "Envelope Index not found")
        }
        var attempt = 0
        while true {
            do {
                var configuration = Configuration()
                configuration.readonly = true
                configuration.busyMode = .immediateError
                configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA query_only = 1") }
                let queue = try DatabaseQueue(path: path, configuration: configuration)
                return try await queue.read(body)
            } catch let error as DatabaseError
                where error.resultCode == .SQLITE_BUSY || error.resultCode == .SQLITE_LOCKED
            {
                attempt += 1
                guard attempt <= retry.attempts else { throw .sourceBusy }
                do { try await Task.sleep(for: retry.delay) } catch { throw .cancelled }
            } catch let error as DatabaseError
                where error.resultCode == .SQLITE_CANTOPEN || error.resultCode == .SQLITE_PERM
                || error.resultCode == .SQLITE_AUTH
            {
                throw .permissionMissing(.fullDiskAccess)
            } catch let error as MailServiceError {
                throw error
            } catch let error as DatabaseError {
                throw mapDatabaseError(error)
            } catch is CancellationError {
                throw .cancelled
            } catch {
                throw .internalError(reason: String(describing: type(of: error)))
            }
        }
    }
}
