import Foundation
import GRDB
import MailModel

/// What a follow-up needs to know about a thread (decision 0022).
public struct ThreadActivity: Sendable, Hashable {
    /// The thread ID, or the message ID of a message outside any thread.
    public var threadID: String
    public var newestMessageID: String
    /// The newest message's Message-ID header, for a `message:` link.
    public var newestHeader: String?
    public var accountID: String
    public var subject: String
    /// The newest message in the thread that isn't in a Sent mailbox, if any.
    public var latestFromOthers: Date?
}

extension MailResolver {
    /// The thread for a thread or message ID. `notFound` when the index has no such thread.
    public func threadActivity(id: String) async throws(MailServiceError) -> ThreadActivity {
        try await mapServiceErrors {
            try await pool.read { db in
                let scope = try MailIndexService.threadScope(id, accounts: AccountScope(allowed: nil), in: db)
                guard
                    let newest = try Row.fetchOne(
                        db,
                        sql: """
                            SELECT m.id AS id, m.account_id AS account_id, m.subject AS subject,
                                   m.message_id_header AS header FROM messages m
                            WHERE \(scope.condition) ORDER BY m.date_received DESC, m.rid DESC LIMIT 1
                            """,
                        arguments: StatementArguments(scope.arguments))
                else { throw MailServiceError.notFound(id: id) }
                let latest = try Int64.fetchOne(
                    db,
                    sql: """
                        SELECT MAX(m.date_received) FROM messages m WHERE \(scope.condition)
                          AND NOT EXISTS (SELECT 1 FROM message_mailboxes mm JOIN mailboxes mb ON mb.id = mm.mailbox_id
                                          WHERE mm.message_rid = m.rid AND mb.role = 'sent')
                        """,
                    arguments: StatementArguments(scope.arguments))
                return ThreadActivity(
                    threadID: scope.threadID, newestMessageID: newest["id"], newestHeader: newest["header"],
                    accountID: newest["account_id"],
                    subject: newest["subject"],
                    latestFromOthers: latest.map { Date(timeIntervalSince1970: TimeInterval($0)) })
            }
        }
    }
}
