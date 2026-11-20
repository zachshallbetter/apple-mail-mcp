import Foundation
import GRDB
import MailModel

// Triage (decision 0024): what the index knows about each Inbox message, and bulk mail grouped by list or sender. A
// message is the user's when it sits in a Sent mailbox, as in People (0021); the user wrote to an address when it is
// in the To or Cc of one of those, and an address is the user's own when it is the From of one.

/// One Inbox message with the signals triage sorts on.
public struct TriageCandidate: Sendable, Hashable {
    public var summary: MessageSummary
    /// The thread ID, or the message ID of a message outside any thread.
    public var threadKey: String
    public var urgent: Bool
    public var listID: String?
    public var unsubscribe: UnsubscribeKind
    /// Mail's replied mark on this message.
    public var replied: Bool
    /// Nothing newer in its thread, the user's own messages included.
    public var newestInThread: Bool
    /// The user has written to the sender, and the sender isn't one of the user's own addresses.
    public var wroteToSender: Bool
    /// A current calendar invite waiting on the user's answer, for an event not yet over (decision 0025).
    public var pendingInvite: Bool

    /// Mailing-list or unsubscribe headers.
    public var isBulk: Bool { listID != nil || unsubscribe != .none }

    public init(
        summary: MessageSummary, threadKey: String, urgent: Bool, listID: String?, unsubscribe: UnsubscribeKind,
        replied: Bool, newestInThread: Bool, wroteToSender: Bool, pendingInvite: Bool = false
    ) {
        self.summary = summary
        self.threadKey = threadKey
        self.urgent = urgent
        self.listID = listID
        self.unsubscribe = unsubscribe
        self.replied = replied
        self.newestInThread = newestInThread
        self.wroteToSender = wroteToSender
        self.pendingInvite = pendingInvite
    }
}

extension MailResolver {
    /// Inbox messages received since `since`, newest first, at most `limit` (and whether there were more). Accounts
    /// outside `allowedAccounts` are left out.
    public func triageCandidates(
        accountID: String?, since: Date, includeRead: Bool, limit: Int, allowedAccounts: Set<String>?
    ) async throws(MailServiceError) -> (candidates: [TriageCandidate], truncated: Bool) {
        let scope = AccountScope(allowed: allowedAccounts)
        return try await mapServiceErrors {
            try await pool.read { db in
                let allowed = scope.condition("m.account_id", firstIndex: 5)
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT \(MailIndexService.summaryColumns), m.urgent AS urgent, m.list_id AS list_id,
                               m.unsubscribe AS unsubscribe, m.replied AS replied,
                               COALESCE(m.thread_id, m.id) AS thread_key,
                               (SELECT lower(f.email) FROM addresses f WHERE f.message_rid = m.rid AND f.kind = 'from'
                                ORDER BY f.position LIMIT 1) AS sender,
                               (m.thread_id IS NULL OR NOT EXISTS (
                                    SELECT 1 FROM messages later WHERE later.thread_id = m.thread_id
                                      AND (later.date_received > m.date_received
                                           OR (later.date_received = m.date_received AND later.rid > m.rid)))) AS newest
                        FROM messages m
                        WHERE m.date_received >= ?1 AND (?2 IS NULL OR m.account_id = ?2) AND (?3 = 1 OR m.read = 0)
                          AND \(allowed.sql)
                          AND EXISTS (SELECT 1 FROM message_mailboxes mm JOIN mailboxes mb ON mb.id = mm.mailbox_id
                                      WHERE mm.message_rid = m.rid AND mb.role = 'inbox')
                        ORDER BY m.date_received DESC, m.rid DESC LIMIT ?4
                        """,
                    arguments: StatementArguments(
                        [
                            epochSeconds(since).databaseValue, accountID.databaseValue, includeRead.databaseValue,
                            (limit + 1).databaseValue,
                        ] + allowed.arguments))
                let page = Array(rows.prefix(limit))
                let senders = Array(Set(page.compactMap { $0["sender"] as String? })).sorted()
                let wrote = try Self.sentAddresses(db, kinds: ["to", "cc"], among: senders)
                let own = try Self.sentAddresses(db, kinds: ["from"], among: senders)
                let summaries = try MailIndexService.hydrate(page, in: db)
                let pending = try Self.pendingInvites(
                    db, rids: page.map { $0["rid"] as Int64 }, now: epochSeconds(Date()))
                let candidates = try zip(page, summaries).map { row, summary throws in
                    let sender: String? = row["sender"]
                    let stored: String = row["unsubscribe"]
                    guard let unsubscribe = UnsubscribeKind(rawValue: stored) else {
                        throw MailServiceError.internalError(reason: "unknown stored unsubscribe kind")
                    }
                    return TriageCandidate(
                        summary: summary, threadKey: row["thread_key"], urgent: row["urgent"], listID: row["list_id"],
                        unsubscribe: unsubscribe, replied: row["replied"], newestInThread: row["newest"],
                        wroteToSender: sender.map { wrote.contains($0) && !own.contains($0) } ?? false,
                        pendingInvite: pending.contains(row["rid"]))
                }
                return (candidates, rows.count > limit)
            }
        }
    }

    /// The addresses among `emails` that appear with one of `kinds` on a message in a Sent mailbox, lower-cased.
    static func sentAddresses(_ db: Database, kinds: [String], among emails: [String]) throws -> Set<String> {
        var found: Set<String> = []
        for start in stride(from: 0, to: emails.count, by: 500) {
            let chunk = Array(emails[start..<min(start + 500, emails.count)])
            found.formUnion(
                try String.fetchAll(
                    db,
                    sql: """
                        SELECT DISTINCT lower(a.email) FROM addresses a
                        WHERE a.kind IN (\(databaseQuestionMarks(count: kinds.count)))
                          AND lower(a.email) IN (\(databaseQuestionMarks(count: chunk.count)))
                          AND EXISTS (SELECT 1 FROM message_mailboxes mm JOIN mailboxes mb ON mb.id = mm.mailbox_id
                                      WHERE mm.message_rid = a.message_rid AND mb.role = 'sent')
                        """,
                    arguments: StatementArguments(kinds + chunk)))
        }
        return found
    }
}

extension MailIndexService {
    /// Bulk mail received in the last `days` days, grouped by `List-Id`, or by sender for messages with an unsubscribe
    /// header and no list. Most messages first. Messages in Sent mailboxes are left out.
    public func listSubscriptions(_ request: SubscriptionsRequest) async throws(MailServiceError) -> [Subscription] {
        guard (1...SubscriptionsRequest.maxDays).contains(request.days) else {
            throw .invalidArgument(field: "days", reason: "must be between 1 and \(SubscriptionsRequest.maxDays)")
        }
        guard (1...SubscriptionsRequest.maxLimit).contains(request.limit) else {
            throw .invalidArgument(field: "limit", reason: "must be between 1 and \(SubscriptionsRequest.maxLimit)")
        }
        let since = Int64(Date().timeIntervalSince1970) - Int64(request.days) * 86_400
        let scope = scope
        return try await mapServiceErrors {
            try await pool.read { db in
                let allowed = scope.condition("m.account_id", firstIndex: 4)
                // SQLite takes the bare columns from the row that holds MAX(date_received), so sender, name,
                // unsubscribe and category describe the most recent message of each group.
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT g.list_id AS list_id, g.sender AS sender, g.name AS name, g.unsubscribe AS unsubscribe,
                               g.category AS category, MAX(g.date_received) AS last_received, COUNT(*) AS messages,
                               SUM(g.read = 0) AS unread, MAX(g.replied) AS replied
                        FROM (
                            SELECT m.list_id, m.unsubscribe, m.category, m.date_received, m.read, m.replied,
                                   lower(f.email) AS sender, f.name AS name,
                                   COALESCE('list:' || m.list_id, 'sender:' || lower(f.email)) AS grp
                            FROM messages m
                            JOIN addresses f ON f.message_rid = m.rid AND f.kind = 'from' AND f.position = 0
                            WHERE m.date_received >= ?1 AND (?2 IS NULL OR m.account_id = ?2) AND \(allowed.sql)
                              AND (m.list_id IS NOT NULL OR m.unsubscribe != 'none')
                              AND NOT EXISTS (SELECT 1 FROM message_mailboxes mm JOIN mailboxes mb
                                              ON mb.id = mm.mailbox_id
                                              WHERE mm.message_rid = m.rid AND mb.role = 'sent')
                        ) g
                        GROUP BY g.grp
                        ORDER BY messages DESC, last_received DESC, g.grp LIMIT ?3
                        """,
                    arguments: StatementArguments(
                        [since.databaseValue, request.accountID.databaseValue, request.limit.databaseValue]
                            + allowed.arguments))
                return try rows.map { row throws in
                    let stored: String = row["unsubscribe"]
                    guard let unsubscribe = UnsubscribeKind(rawValue: stored) else {
                        throw MailServiceError.internalError(reason: "unknown stored unsubscribe kind")
                    }
                    let name: String? = row["name"]
                    return Subscription(
                        listID: row["list_id"], sender: row["sender"],
                        senderName: name.flatMap { $0.isEmpty ? nil : UntrustedText($0) }, messages: row["messages"],
                        unread: row["unread"],
                        lastReceived: Date(timeIntervalSince1970: Double(row["last_received"] as Int64)),
                        everReplied: row["replied"], unsubscribe: unsubscribe,
                        category: try SourceCategory.stored(row["category"]).category)
                }
            }
        }
    }
}
