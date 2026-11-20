import Foundation
import GRDB
import MailIdentity
import MailModel

/// A mailbox as the resolver reports it: everything a caller needs to address it in Mail (decision 0004).
public struct ResolvedMailbox: Sendable, Hashable {
    /// Project mailbox ID (`mbx_…`).
    public var id: String
    /// Account ID as the index and Mail know it (the UUID in the mailbox URL).
    public var accountID: String
    /// Scheme of the mailbox URL: `imap`, `local`, `ews`, and so on.
    public var kind: String
    /// Path components as Mail's hierarchy has them. Split on the raw URL's `/` and percent-decoded per component, so
    /// a name that contains an encoded `/` (`%2F`) stays one component.
    public var path: [String]
    public var role: MailboxRole?
    /// The URL the index stores for this mailbox.
    public var url: String

    /// On My Mac mailboxes (`local://`) belong to no AppleScript account.
    public var isLocal: Bool { kind == "local" }
    /// The components joined with `/`, the way `Mailbox.path` reports them.
    public var pathString: String { path.joined(separator: "/") }

    public init(id: String, accountID: String, kind: String, path: [String], role: MailboxRole?, url: String) {
        self.id = id
        self.accountID = accountID
        self.kind = kind
        self.path = path
        self.role = role
        self.url = url
    }
}

public struct ResolvedAccount: Sendable, Hashable {
    public var id: String
    public var name: String
    public var kind: String

    public var isLocal: Bool { kind == "local" }

    public init(id: String, name: String, kind: String) {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

/// A message resolved to the one copy a write acts on.
public struct ResolvedMessage: Sendable, Hashable {
    /// Project message ID (`msg_…`).
    public var id: String
    public var accountID: String
    /// RFC Message-ID header without angle brackets; Mail addresses messages by it.
    public var messageIDHeader: String
    /// The chosen copy.
    public var mailbox: ResolvedMailbox
    /// Every copy the index knows, ordered by mailbox ID.
    public var copies: [ResolvedMailbox]
}

/// An indexed message found by header.
public struct IndexedMessageKey: Sendable, Hashable {
    public var id: String
    public var accountID: String
}

/// Maps project IDs to what Mail needs (decision 0004): header, account and mailbox path. Reads the index only;
/// it never guesses, so an ID that matches several copies is `ambiguous` unless the caller names the mailbox.
/// Server-side rules may file mail anywhere, so callers resolve through the index and never assume INBOX.
public final class MailResolver: Sendable {
    let pool: DatabasePool

    public init(store: MailIndexStore) { pool = store.pool }

    // MARK: Messages

    /// Resolves a message ID, and `mailboxID` when given, to one copy.
    ///
    /// - `notFound`: no such message, or `mailboxID` does not hold a copy.
    /// - `ambiguous` (with the candidate mailbox IDs): several copies and no `mailboxID`.
    /// - `invalidArgument`: the message has no Message-ID header, so Mail cannot be asked for it.
    public func message(id: String, mailboxID: String?) async throws(MailServiceError) -> ResolvedMessage {
        let (message, copies) = try await load(id: id)
        return try choose(message, copies: copies, from: copies, mailboxID: mailboxID)
    }

    /// Resolves a draft ID to its copy in a drafts mailbox. A message with no copy in a drafts mailbox is
    /// `invalidArgument`. `copies` still lists every copy.
    public func draft(id: String) async throws(MailServiceError) -> ResolvedMessage {
        let (message, copies) = try await load(id: id)
        let drafts = copies.filter { $0.role == .drafts }
        guard !drafts.isEmpty else {
            throw .invalidArgument(field: "draft_id", reason: "message is not in a drafts mailbox")
        }
        return try choose(message, copies: copies, from: drafts, mailboxID: nil)
    }

    /// Indexed messages whose Message-ID header is `header`, ordered by message ID.
    public func messages(header: String) async throws(MailServiceError) -> [IndexedMessageKey] {
        let normalized = normalizeMessageID(header)
        guard !normalized.isEmpty else { return [] }
        return try await mapServiceErrors {
            try await pool.read { db in
                try Row.fetchAll(
                    db, sql: "SELECT id, account_id FROM messages WHERE message_id_header = ? ORDER BY id",
                    arguments: [normalized]
                ).map { IndexedMessageKey(id: $0["id"], accountID: $0["account_id"]) }
            }
        }
    }

    // MARK: Mailboxes and accounts

    public func mailbox(id: String) async throws(MailServiceError) -> ResolvedMailbox {
        try await mapServiceErrors {
            try await pool.read { db in
                guard
                    let row = try Row.fetchOne(
                        db, sql: "SELECT id, account_id, url, role FROM mailboxes WHERE id = ?", arguments: [id])
                else { throw MailServiceError.notFound(id: id) }
                return try Self.mailbox(row)
            }
        }
    }

    public func account(id: String) async throws(MailServiceError) -> ResolvedAccount {
        try await mapServiceErrors {
            try await pool.read { db in
                guard
                    let row = try Row.fetchOne(
                        db, sql: "SELECT id, name, kind FROM accounts WHERE id = ?", arguments: [id])
                else { throw MailServiceError.notFound(id: id) }
                return ResolvedAccount(id: row["id"], name: row["name"], kind: row["kind"])
            }
        }
    }

    /// The mailbox of `accountID` with this path, or nil when the index has none.
    public func mailbox(accountID: String, path: [String]) async throws(MailServiceError) -> ResolvedMailbox? {
        try await mapServiceErrors {
            try await pool.read { db in
                let rows = try Row.fetchAll(
                    db,
                    sql:
                        "SELECT id, account_id, url, role FROM mailboxes WHERE account_id = ? AND path = ? ORDER BY id",
                    arguments: [accountID, path.joined(separator: "/")])
                return try rows.map(Self.mailbox).first { $0.path == path }
            }
        }
    }

    /// The account's mailbox for `role` (drafts, trash, archive, sent). Nil when it has none; `ambiguous` (with the
    /// candidate mailbox IDs) when several carry the role.
    public func specialMailbox(accountID: String, role: MailboxRole) async throws(MailServiceError)
        -> ResolvedMailbox?
    {
        let found: [ResolvedMailbox] = try await mapServiceErrors {
            try await pool.read { db in
                try Row.fetchAll(
                    db,
                    sql:
                        "SELECT id, account_id, url, role FROM mailboxes WHERE account_id = ? AND role = ? ORDER BY id",
                    arguments: [accountID, role.rawValue]
                ).map(Self.mailbox)
            }
        }
        if found.count > 1 {
            throw .ambiguous(id: "\(accountID):\(role.rawValue)", candidateMailboxIDs: found.map(\.id))
        }
        return found.first
    }

    /// The mailbox a create will produce, before the index has seen it: scheme and authority are taken from another
    /// mailbox of the account, the path is percent-encoded per component. Returns the indexed mailbox if it exists.
    /// `notFound` when the account has no mailbox to take the authority from.
    public func newMailbox(accountID: String, path: [String]) async throws(MailServiceError) -> ResolvedMailbox {
        if let existing = try await mailbox(accountID: accountID, path: path) { return existing }
        let template: String? = try await mapServiceErrors {
            try await pool.read { db in
                try String.fetchOne(
                    db, sql: "SELECT url FROM mailboxes WHERE account_id = ? ORDER BY id LIMIT 1",
                    arguments: [accountID])
            }
        }
        guard let template, let prefix = mailboxURLPrefix(template) else { throw .notFound(id: accountID) }
        return try Self.synthesize(prefix: prefix, accountID: accountID, path: path)
    }

    /// `mailbox` with its last path component replaced by `leaf`, as Mail reports it after a rename.
    public func renamedMailbox(_ mailbox: ResolvedMailbox, leaf: String) throws(MailServiceError) -> ResolvedMailbox {
        guard let prefix = mailboxURLPrefix(mailbox.url), !mailbox.path.isEmpty else {
            throw .internalError(reason: "mailbox URL unusable")
        }
        return try Self.synthesize(
            prefix: prefix, accountID: mailbox.accountID, path: Array(mailbox.path.dropLast()) + [leaf])
    }

    // MARK: Internals

    private struct MessageRow: Sendable {
        var id: String
        var rid: Int64
        var accountID: String
        var header: String?
    }

    private func load(id: String) async throws(MailServiceError) -> (MessageRow, [ResolvedMailbox]) {
        try await mapServiceErrors {
            try await pool.read { db in
                guard
                    let row = try Row.fetchOne(
                        db, sql: "SELECT rid, account_id, message_id_header FROM messages WHERE id = ?",
                        arguments: [id])
                else { throw MailServiceError.notFound(id: id) }
                let message = MessageRow(
                    id: id, rid: row["rid"], accountID: row["account_id"], header: row["message_id_header"])
                let copies = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT mb.id, mb.account_id, mb.url, mb.role FROM message_mailboxes mm
                        JOIN mailboxes mb ON mb.id = mm.mailbox_id WHERE mm.message_rid = ? ORDER BY mb.id
                        """,
                    arguments: [message.rid]
                ).map(Self.mailbox)
                return (message, copies)
            }
        }
    }

    private func choose(
        _ message: MessageRow, copies: [ResolvedMailbox], from candidates: [ResolvedMailbox], mailboxID: String?
    ) throws(MailServiceError) -> ResolvedMessage {
        guard let header = message.header.map(normalizeMessageID), !header.isEmpty else {
            throw .invalidArgument(field: "id", reason: "message has no Message-ID header, so Mail cannot address it")
        }
        let chosen: ResolvedMailbox
        if let mailboxID {
            guard let match = candidates.first(where: { $0.id == mailboxID }) else { throw .notFound(id: message.id) }
            chosen = match
        } else if candidates.count == 1, let only = candidates.first {
            chosen = only
        } else if candidates.isEmpty {
            throw .notFound(id: message.id)
        } else {
            throw .ambiguous(id: message.id, candidateMailboxIDs: candidates.map(\.id))
        }
        return ResolvedMessage(
            id: message.id, accountID: message.accountID, messageIDHeader: header, mailbox: chosen, copies: copies)
    }

    static func mailbox(_ row: Row) throws -> ResolvedMailbox {
        let url: String = row["url"]
        let roleText: String? = row["role"]
        guard let parts = MailboxURLParts(url: url), let path = mailboxPathComponents(url: url) else {
            throw MailServiceError.internalError(reason: "mailbox URL unusable")
        }
        return ResolvedMailbox(
            id: row["id"], accountID: row["account_id"], kind: parts.accountKind, path: path,
            role: roleText.flatMap(MailboxRole.init(rawValue:)), url: url)
    }

    private static func synthesize(prefix: String, accountID: String, path: [String]) throws(MailServiceError)
        -> ResolvedMailbox
    {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        let encoded = path.map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0 }
        let url = prefix + "/" + encoded.joined(separator: "/")
        guard let parts = MailboxURLParts(url: url) else { throw .internalError(reason: "mailbox URL unusable") }
        let id: MailboxID
        do {
            id = try MailboxID(accountID: accountID, mailboxURL: url)
        } catch {
            throw .internalError(reason: "mailbox ID unavailable")
        }
        return ResolvedMailbox(
            id: id.rawValue, accountID: accountID, kind: parts.accountKind, path: path, role: parts.role, url: url)
    }
}

/// Path components of a mailbox URL: the raw path split on `/` first, then each component percent-decoded.
func mailboxPathComponents(url: String) -> [String]? {
    guard let separator = url.range(of: "://") else { return nil }
    let remainder = url[separator.upperBound...]
    let authorityEnd = remainder.firstIndex { "/?#".contains($0) } ?? remainder.endIndex
    var raw = String(remainder[authorityEnd...])
    if let cut = raw.firstIndex(where: { "?#".contains($0) }) { raw = String(raw[..<cut]) }
    return raw.split(separator: "/", omittingEmptySubsequences: true).map {
        String($0).removingPercentEncoding ?? String($0)
    }
}

/// `scheme://authority` of a mailbox URL.
func mailboxURLPrefix(_ url: String) -> String? {
    guard let separator = url.range(of: "://") else { return nil }
    let remainder = url[separator.upperBound...]
    let authorityEnd = remainder.firstIndex { "/?#".contains($0) } ?? remainder.endIndex
    guard authorityEnd > remainder.startIndex else { return nil }
    return String(url[..<separator.upperBound]) + String(remainder[..<authorityEnd])
}
