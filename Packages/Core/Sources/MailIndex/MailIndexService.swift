import Foundation
import GRDB
import MailModel
import MailQuery

/// Facts about the running server that the index cannot know; reported by `status()`.
public struct ServerStatusInfo: Sendable, Hashable {
    public var serverVersion: String
    public var protocolVersion: String
    public var permissions: [PermissionKind: PermissionState]
    public var mailDataVersion: String?
    public var sendPolicyEnabled: Bool
    /// True when writes are off: no write service, or the policy's read-only mode.
    public var readOnly: Bool

    public init(
        serverVersion: String = "0.0.0", protocolVersion: String = "2025-11-25",
        permissions: [PermissionKind: PermissionState] = [:], mailDataVersion: String? = nil,
        sendPolicyEnabled: Bool = false, readOnly: Bool = true
    ) {
        self.serverVersion = serverVersion
        self.protocolVersion = protocolVersion
        self.permissions = permissions
        self.mailDataVersion = mailDataVersion
        self.sendPolicyEnabled = sendPolicyEnabled
        self.readOnly = readOnly
    }
}

/// The accounts reads may see (PRD §6: the account allowlist applies to reads as well as writes). Nil allows every
/// account; an empty set allows none. A message, mailbox or thread of any other account behaves exactly like an ID
/// that is not in the index.
struct AccountScope: Sendable {
    var allowed: Set<String>?

    static let all = AccountScope(allowed: nil)

    func permits(_ accountID: String) -> Bool { allowed?.contains(accountID) ?? true }

    /// A SQL boolean over `column`, built from fixed fragments with the account IDs bound. With `firstIndex` the
    /// placeholders are numbered from it (`?3, ?4`), for statements that already use numbered placeholders.
    func condition(_ column: String, firstIndex: Int? = nil) -> (sql: String, arguments: [DatabaseValue]) {
        guard let allowed else { return ("1", []) }
        guard !allowed.isEmpty else { return ("0", []) }
        let ids = allowed.sorted()
        let marks = ids.indices.map { offset in firstIndex.map { "?\($0 + offset)" } ?? "?" }
        return ("\(column) IN (\(marks.joined(separator: ", ")))", ids.map(\.databaseValue))
    }
}

/// `MailReadService` over the project index.
///
/// Reads never touch Mail. Raw headers, message source and attachment content come from Mail's message files through
/// `messageFile` (read-only); without it they are refused with `invalidArgument`, never invented.
public final class MailIndexService: MailReadService {
    /// Most drafts `listDrafts` returns.
    public static let maxDrafts = 200

    let pool: DatabasePool
    private let info: ServerStatusInfo
    private let compiler: QueryCompiler
    let messageFile: MessageFileReader?
    /// Parts Mail keeps beside a partial message file (decision 0025); nil reads only the message file.
    let attachmentPart: AttachmentPartReader?
    let attachmentFolder: AttachmentSaveFolder?
    private let infoProvider: (@Sendable () async -> ServerStatusInfo)?
    let embedder: (any EmbeddingProvider)?
    let summarizer: (any ThreadSummarizer)?
    let scope: AccountScope
    /// False when saving attachments to disk is refused (read-only mode).
    let savesAllowed: Bool
    let accountAddresses: (@Sendable () async -> [String: [String]])?
    /// Contacts for the people tools (decision 0021); nil answers from mail alone, reporting `unavailable`.
    let contacts: (any ContactsDirectory)?
    /// The user's calendar for `check_invite` (decision 0025); nil answers from mail alone, reporting `unavailable`.
    let calendar: (any CalendarDirectory)?

    /// - Parameters:
    ///   - timeZone: decides where `before:` and `after:` days begin.
    ///   - messageFile: reads Mail's message file for a source copy (raw headers, source, attachments).
    ///   - attachmentFolder: the only folder `get_attachment` may save into; nil refuses `save`.
    ///   - infoProvider: live server facts (permissions, sync) read at each `status()` call; `info` otherwise.
    ///   - embedder: embeds `semanticSearch` queries; nil refuses that search.
    ///   - summarizer: writes `getThreadSummary` summaries; nil refuses that call.
    ///   - accountAllowlist: the only accounts any read may see; nil means all (`PolicySettings.accountAllowlist`).
    ///   - savesAllowed: false refuses `get_attachment` in save mode (read-only mode).
    ///   - contacts: Contacts for the people tools; nil leaves them answering from mail.
    public init(
        store: MailIndexStore, info: ServerStatusInfo = ServerStatusInfo(), timeZone: TimeZone = .current,
        messageFile: MessageFileReader? = nil, attachmentPart: AttachmentPartReader? = nil,
        attachmentFolder: AttachmentSaveFolder? = nil,
        infoProvider: (@Sendable () async -> ServerStatusInfo)? = nil, embedder: (any EmbeddingProvider)? = nil,
        summarizer: (any ThreadSummarizer)? = nil, accountAllowlist: Set<String>? = nil, savesAllowed: Bool = true,
        accountAddresses: (@Sendable () async -> [String: [String]])? = nil, contacts: (any ContactsDirectory)? = nil,
        calendar: (any CalendarDirectory)? = nil
    ) {
        pool = store.pool
        self.info = info
        compiler = QueryCompiler(timeZone: timeZone)
        self.messageFile = messageFile
        self.attachmentPart = attachmentPart
        self.attachmentFolder = attachmentFolder
        self.infoProvider = infoProvider
        self.embedder = embedder
        self.summarizer = summarizer
        scope = AccountScope(allowed: accountAllowlist)
        self.savesAllowed = savesAllowed
        self.accountAddresses = accountAddresses
        self.contacts = contacts
        self.calendar = calendar
    }

    // MARK: Accounts and mailboxes

    /// Accounts from the index, with each one's addresses from `accountAddresses` when the server has it (decision
    /// 0016). The index does not hold addresses; an account Mail does not report keeps an empty list.
    public func listAccounts() async throws(MailServiceError) -> [Account] {
        let scope = scope
        let accounts: [Account] = try await mapServiceErrors {
            try await pool.read { db in
                let allowed = scope.condition("id")
                return try Row.fetchAll(
                    db, sql: "SELECT id, name, kind FROM accounts WHERE \(allowed.sql) ORDER BY name, id",
                    arguments: StatementArguments(allowed.arguments)
                ).map {
                    Account(id: $0["id"], name: $0["name"], kind: $0["kind"], emailAddresses: [])
                }
            }
        }
        guard let accountAddresses, !accounts.isEmpty else { return accounts }
        let addresses = await accountAddresses()
        return accounts.map { account in
            var account = account
            account.emailAddresses = addresses[account.id] ?? []
            return account
        }
    }

    public func listMailboxes(accountID: String?) async throws(MailServiceError) -> [MailModel.Mailbox] {
        let scope = scope
        return try await mapServiceErrors {
            try await pool.read { db in
                let allowed = scope.condition("mb.account_id", firstIndex: 2)
                return try Row.fetchAll(
                    db,
                    sql: """
                        SELECT mb.id, mb.account_id, mb.path, mb.role,
                               (SELECT COUNT(*) FROM message_mailboxes mm WHERE mm.mailbox_id = mb.id) AS total,
                               (SELECT COUNT(*) FROM message_mailboxes mm JOIN messages m ON m.rid = mm.message_rid
                                 WHERE mm.mailbox_id = mb.id AND m.read = 0) AS unread
                        FROM mailboxes mb WHERE (?1 IS NULL OR mb.account_id = ?1) AND \(allowed.sql)
                        ORDER BY mb.account_id, mb.path, mb.id
                        """,
                    arguments: StatementArguments([accountID.databaseValue] + allowed.arguments)
                ).map { row in
                    let role: String? = row["role"]
                    return MailModel.Mailbox(
                        id: row["id"], accountID: row["account_id"], path: row["path"],
                        role: role.flatMap(MailboxRole.init(rawValue:)), totalCount: row["total"],
                        unreadCount: row["unread"])
                }
            }
        }
    }

    // MARK: Search

    public func search(_ request: SearchRequest) async throws(MailServiceError) -> SearchPage {
        guard (1...SearchRequest.maxLimit).contains(request.limit) else {
            throw .invalidArgument(field: "limit", reason: "must be between 1 and \(SearchRequest.maxLimit)")
        }
        let node: QueryNode
        do throws(QueryError) {
            node = try QueryParser.parse(request.query)
        } catch {
            throw .invalidQuery(message: String(describing: error), position: Self.position(of: error))
        }
        let compiled = try compiler.compile(node)
        var cursor: SearchCursor?
        if let text = request.cursor {
            cursor = try SearchCursor.decode(text, sort: request.sort, query: request.query)
        }
        let position = cursor
        let sort = request.sort
        let limit = request.limit
        let queryHash = SearchCursor.hash(of: request.query)
        let scope = scope

        return try await mapServiceErrors {
            try await pool.read { db in
                var arguments: [DatabaseValue] = []
                let scoreSQL: String
                var join = ""
                var prefix = ""
                if sort == .relevance, let match = compiled.rankMatch {
                    // Materialized once: as a plain subquery SQLite re-runs the FTS scan per outer row.
                    prefix = """
                        WITH r AS MATERIALIZED (SELECT rowid AS rrid, bm25(message_fts, 10.0, 3.0, 1.0, 3.0) AS score \
                        FROM message_fts WHERE message_fts MATCH ?)\u{20}
                        """
                    join = " LEFT JOIN r ON r.rrid = m.rid"
                    arguments.append(match.databaseValue)
                    scoreSQL = "COALESCE(r.score, 0.0)"
                } else {
                    scoreSQL = "0.0"
                }
                arguments.append(contentsOf: compiled.arguments)

                var conditions = [compiled.whereSQL]
                let allowed = scope.condition("m.account_id")
                conditions.append(allowed.sql)
                arguments.append(contentsOf: allowed.arguments)
                if let cursor = position {
                    switch sort {
                    case .newest:
                        conditions.append("(m.date_received, m.rid) < (?, ?)")
                        arguments.append(contentsOf: [cursor.date.databaseValue, cursor.rid.databaseValue])
                    case .oldest:
                        conditions.append("(m.date_received, m.rid) > (?, ?)")
                        arguments.append(contentsOf: [cursor.date.databaseValue, cursor.rid.databaseValue])
                    case .relevance:
                        let bits = cursor.score.flatMap { UInt64($0, radix: 16) } ?? 0
                        let score = Double(bitPattern: bits)
                        conditions.append(
                            "(\(scoreSQL) > ? OR (\(scoreSQL) = ? AND (m.date_received < ? OR (m.date_received = ? AND m.rid < ?))))"
                        )
                        arguments.append(contentsOf: [
                            score.databaseValue, score.databaseValue, cursor.date.databaseValue,
                            cursor.date.databaseValue, cursor.rid.databaseValue,
                        ])
                    }
                }
                let order: String
                switch sort {
                case .newest: order = "m.date_received DESC, m.rid DESC"
                case .oldest: order = "m.date_received ASC, m.rid ASC"
                case .relevance: order = "\(scoreSQL) ASC, m.date_received DESC, m.rid DESC"
                }
                arguments.append(Int64(limit + 1).databaseValue)

                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        \(prefix)SELECT \(Self.summaryColumns), \(scoreSQL) AS score
                        FROM messages m\(join)
                        WHERE \(conditions.joined(separator: " AND "))
                        ORDER BY \(order) LIMIT ?
                        """,
                    arguments: StatementArguments(arguments))

                let page = Array(rows.prefix(limit))
                var next: String?
                if rows.count > limit, let last = page.last {
                    let score: Double = last["score"]
                    next = try SearchCursor(
                        version: 1, sort: sort.rawValue, queryHash: queryHash, date: last["date_received"],
                        rid: last["rid"], score: sort == .relevance ? String(score.bitPattern, radix: 16) : nil
                    ).encoded()
                }
                let items = try Self.hydrate(page, in: db)
                let meta = try Self.freshness(db)
                return SearchPage(items: items, nextCursor: next, indexAsOf: meta.asOf, partial: meta.partial)
            }
        }
    }

    // MARK: Messages and threads

    public func getMessage(id: String, mailboxID: String?, format: MessageFormat) async throws(MailServiceError)
        -> MessageDetail
    {
        let scope = scope
        var detail = try await mapServiceErrors {
            try await pool.read { db in try Self.detail(id: id, mailboxID: mailboxID, scope: scope, in: db) }
        }
        switch format {
        case .text:
            return detail
        case .rawHeaders, .source:
            let (_, bytes, _) = try await loadMessage(id: id, mailboxID: mailboxID)
            let raw = Self.rawText(bytes, format: format)
            detail.raw = UntrustedText(raw.text)
            detail.rawTruncated = raw.truncated
            return detail
        }
    }

    public func getMessages(ids: [String]) async throws(MailServiceError) -> [MessageDetail] {
        guard (1...MailLimits.maxBatchIDs).contains(ids.count) else {
            throw .invalidArgument(field: "ids", reason: "must hold 1 to \(MailLimits.maxBatchIDs) IDs")
        }
        let scope = scope
        return try await mapServiceErrors {
            try await pool.read { db in try ids.map { try Self.detail(id: $0, mailboxID: nil, scope: scope, in: db) } }
        }
    }

    /// `id` is a thread ID or a message ID (PRD §5); a message resolves to its thread.
    public func getThread(id: String) async throws(MailServiceError) -> ThreadDetail {
        let accounts = scope
        return try await mapServiceErrors {
            try await pool.read { db in
                let scope = try Self.threadScope(id, accounts: accounts, in: db)
                let rows = try Row.fetchAll(
                    db,
                    sql:
                        "SELECT \(Self.summaryColumns) FROM messages m WHERE \(scope.condition) ORDER BY m.date_received, m.rid",
                    arguments: StatementArguments(scope.arguments))
                return ThreadDetail(id: scope.threadID, messages: try Self.hydrate(rows, in: db))
            }
        }
    }

    /// Which messages make up the thread for `id`: a thread ID as given, or a message ID resolved to its thread. A
    /// message with no thread is its own thread (its ID stands in for the thread ID). Unknown IDs are `notFound`.
    struct ThreadScope {
        var threadID: String
        /// SQL condition on alias `m` using numbered placeholders `?1…?n`, the first being the thread (or message)
        /// and the rest the allowed accounts. Bound to `arguments`; a caller's own placeholders start at `?n+1`.
        var condition: String
        var arguments: [DatabaseValue]
    }

    /// Only messages of allowed accounts count: a thread seen only through other accounts is `notFound`.
    static func threadScope(_ id: String, accounts: AccountScope, in db: Database) throws -> ThreadScope {
        let allowed = accounts.condition("m.account_id", firstIndex: 2)
        func scoped(_ column: String, _ value: String) -> ThreadScope {
            ThreadScope(
                threadID: value, condition: "\(column) = ?1 AND \(allowed.sql)",
                arguments: [value.databaseValue] + allowed.arguments)
        }
        let byThread = scoped("m.thread_id", id)
        if try Row.fetchOne(
            db, sql: "SELECT 1 FROM messages m WHERE \(byThread.condition) LIMIT 1",
            arguments: StatementArguments(byThread.arguments)) != nil
        {
            return byThread
        }
        let byID = scoped("m.id", id)
        guard
            let row = try Row.fetchOne(
                db, sql: "SELECT m.thread_id AS thread_id FROM messages m WHERE \(byID.condition)",
                arguments: StatementArguments(byID.arguments))
        else { throw MailServiceError.notFound(id: id) }
        if let thread: String = row["thread_id"] { return scoped("m.thread_id", thread) }
        return byID
    }

    public func getAttachment(messageID: String, index: Int, mode: AttachmentMode) async throws(MailServiceError)
        -> AttachmentContent
    {
        if mode == .save, !savesAllowed {
            throw .policyDenied(reason: "read_only")
        }
        let scope = scope
        let summary: AttachmentSummary = try await mapServiceErrors {
            try await pool.read { db in
                guard
                    let owner = try Row.fetchOne(
                        db, sql: "SELECT rid, account_id FROM messages WHERE id = ?", arguments: [messageID]),
                    scope.permits(owner["account_id"])
                else { throw MailServiceError.notFound(id: messageID) }
                let rid: Int64 = owner["rid"]
                guard
                    let row = try Row.fetchOne(
                        db,
                        sql: "SELECT idx, filename, mime_type, size FROM attachments WHERE message_rid = ? AND idx = ?",
                        arguments: [rid, index])
                else { throw MailServiceError.invalidArgument(field: "index", reason: "no attachment at this index") }
                let name: String? = row["filename"]
                return AttachmentSummary(
                    index: row["idx"], filename: name.map { UntrustedText($0) }, mimeType: row["mime_type"],
                    size: row["size"])
            }
        }
        if mode == .save, attachmentFolder == nil {
            throw .invalidArgument(field: "mode", reason: "saving attachments is not enabled on this server")
        }
        let (message, _, rowID) = try await loadMessage(id: messageID, mailboxID: nil)
        let infos = message.attachments
        guard index < infos.count, let part = message.root.part(at: infos[index].path) else {
            throw .invalidArgument(
                field: "index", reason: "attachment content is not in Mail's file (not downloaded); open it in Mail")
        }
        // A partial message file leaves attachment bodies empty; Mail keeps them in its Attachments folder (0025).
        var stored: [UInt8]?
        if part.rawBody.isEmpty, let reader = attachmentPart,
            let section = Self.imapSection(infos[index].path, root: message.root)
        {
            stored = await reader(rowID, section)
        }
        if part.rawBody.isEmpty, stored == nil {
            throw .invalidArgument(
                field: "index", reason: "attachment content is not downloaded; open the message in Mail first")
        }
        switch mode {
        case .text:
            return AttachmentContent(
                attachment: summary,
                text: UntrustedText(
                    try Self.attachmentText(part, decoded: stored, mimeType: infos[index].mimeType)),
                savedPath: nil)
        case .save:
            let bytes = stored ?? part.decodedBody
            guard bytes.count <= MessageContentLimits.maxSavedAttachmentBytes else {
                throw .invalidArgument(field: "index", reason: "attachment is larger than the save limit")
            }
            guard let folder = attachmentFolder else {
                throw .invalidArgument(field: "mode", reason: "saving attachments is not enabled on this server")
            }
            let path = try Self.save(bytes, name: Self.safeFilename(infos[index].filename, index: index), in: folder)
            return AttachmentContent(attachment: summary, text: nil, savedPath: path)
        }
    }

    public func listDrafts(accountID: String?) async throws(MailServiceError) -> [MessageSummary] {
        let scope = scope
        return try await mapServiceErrors {
            try await pool.read { db in
                let allowed = scope.condition("m.account_id", firstIndex: 3)
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT \(Self.summaryColumns) FROM messages m
                        WHERE (?1 IS NULL OR m.account_id = ?1) AND \(allowed.sql)
                          AND EXISTS (SELECT 1 FROM message_mailboxes mm JOIN mailboxes mb ON mb.id = mm.mailbox_id
                                       WHERE mm.message_rid = m.rid AND mb.role = 'drafts')
                        ORDER BY m.date_received DESC, m.rid DESC LIMIT ?2
                        """,
                    arguments: StatementArguments(
                        [accountID.databaseValue, Self.maxDrafts.databaseValue] + allowed.arguments))
                return try Self.hydrate(rows, in: db)
            }
        }
    }

    public func status() async throws(MailServiceError) -> ServerStatus {
        let info = await infoProvider?() ?? info
        return try await mapServiceErrors {
            try await pool.read { db in
                let indexed = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages") ?? 0
                let quarantined = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM quarantine") ?? 0
                let unrecognized =
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages WHERE category = 'unrecognized'") ?? 0
                let meta = try Self.freshness(db)
                let fingerprint = try String.fetchOne(
                    db, sql: "SELECT value FROM sync_state WHERE key = 'schema_fingerprint'")
                let supported =
                    try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = 'schema_supported'") == "1"
                return ServerStatus(
                    serverVersion: info.serverVersion, protocolVersion: info.protocolVersion,
                    permissions: info.permissions, mailDataVersion: info.mailDataVersion,
                    schemaFingerprint: fingerprint, schemaSupported: supported, indexedMessages: indexed,
                    quarantinedMessages: quarantined, indexAsOf: meta.asOf, readOnly: info.readOnly,
                    sendPolicyEnabled: info.sendPolicyEnabled, unrecognizedCategories: unrecognized)
            }
        }
    }

    // MARK: Shared row handling

    static let summaryColumns = """
        m.rid AS rid, m.id AS id, m.account_id AS account_id, m.thread_id AS thread_id, m.subject AS subject, \
        m.snippet AS snippet, m.date_received AS date_received, m.read AS read, m.flagged AS flagged, \
        m.flag_color AS flag_color, m.junk AS junk, m.has_attachments AS has_attachments, m.category AS category, \
        m.mail_important AS mail_important
        """

    static func position(of error: QueryError) -> Int {
        switch error {
        case .emptyQuery, .queryTooLong: 0
        case .nestingTooDeep(let position, _), .unknownOperator(_, let position), .emptyValue(_, let position),
            .invalidValue(_, _, let position), .invalidDate(_, let position), .invalidSize(_, let position),
            .invalidAge(_, let position),
            .unterminatedQuote(let position), .unbalancedParenthesis(let position), .missingOperand(let position):
            position
        }
    }

    static func freshness(_ db: Database) throws -> (asOf: Date?, partial: Bool) {
        let stamp = try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = 'index_as_of'")
        let quarantined = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM quarantine") ?? 0
        return (stamp.flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }, quarantined > 0)
    }

    /// Builds summaries for rows that carry `summaryColumns`, keeping row order.
    static func hydrate(_ rows: [Row], in db: Database) throws -> [MessageSummary] {
        guard !rows.isEmpty else { return [] }
        var addresses: [Int64: (from: Address?, to: [Address])] = [:]
        var mailboxes: [Int64: [String]] = [:]
        let rids = rows.map { $0["rid"] as Int64 }
        for start in stride(from: 0, to: rids.count, by: 500) {
            let chunk = Array(rids[start..<min(start + 500, rids.count)])
            let marks = databaseQuestionMarks(count: chunk.count)
            for row in try Row.fetchAll(
                db,
                sql: """
                    SELECT message_rid, kind, name, email FROM addresses
                    WHERE message_rid IN (\(marks)) AND kind IN ('from', 'to') ORDER BY message_rid, kind, position
                    """,
                arguments: StatementArguments(chunk))
            {
                let rid: Int64 = row["message_rid"]
                let kind: String = row["kind"]
                let address = Address(name: row["name"], email: row["email"])
                var entry = addresses[rid] ?? (nil, [])
                if kind == "from" { entry.from = address } else { entry.to.append(address) }
                addresses[rid] = entry
            }
            for row in try Row.fetchAll(
                db,
                sql:
                    "SELECT message_rid, mailbox_id FROM message_mailboxes WHERE message_rid IN (\(marks)) ORDER BY message_rid, mailbox_id",
                arguments: StatementArguments(chunk))
            {
                mailboxes[row["message_rid"], default: []].append(row["mailbox_id"])
            }
        }
        return try rows.map { row in
            let rid: Int64 = row["rid"]
            let color: Int? = row["flag_color"]
            let snippet: String = row["snippet"]
            return MessageSummary(
                id: row["id"], threadID: row["thread_id"], accountID: row["account_id"],
                mailboxIDs: mailboxes[rid] ?? [], from: addresses[rid]?.from, to: addresses[rid]?.to ?? [],
                subject: UntrustedText(row["subject"]), snippet: snippet.isEmpty ? nil : UntrustedText(snippet),
                dateReceived: Date(timeIntervalSince1970: Double(row["date_received"] as Int64)),
                flags: MessageFlags(
                    read: row["read"], flagged: row["flagged"], flagColor: color, junk: row["junk"]),
                hasAttachments: row["has_attachments"], category: try SourceCategory.stored(row["category"]).category,
                mailImportant: row["mail_important"])
        }
    }

    static func detail(id: String, mailboxID: String?, scope: AccountScope, in db: Database) throws -> MessageDetail {
        guard
            let row = try Row.fetchOne(
                db,
                sql:
                    "SELECT \(summaryColumns), m.message_id_header AS message_id_header, m.body_text AS body_text FROM messages m WHERE m.id = ?",
                arguments: [id]),
            scope.permits(row["account_id"])
        else { throw MailServiceError.notFound(id: id) }
        let rid: Int64 = row["rid"]
        if let mailboxID {
            let found = try Row.fetchOne(
                db, sql: "SELECT 1 FROM message_mailboxes WHERE message_rid = ? AND mailbox_id = ?",
                arguments: [rid, mailboxID])
            guard found != nil else { throw MailServiceError.notFound(id: id) }
        }
        guard let summary = try hydrate([row], in: db).first else { throw MailServiceError.notFound(id: id) }

        func addresses(_ kind: String) throws -> [Address] {
            try Row.fetchAll(
                db,
                sql: "SELECT name, email FROM addresses WHERE message_rid = ? AND kind = ? ORDER BY position",
                arguments: [rid, kind]
            ).map { Address(name: $0["name"], email: $0["email"]) }
        }
        let attachments = try Row.fetchAll(
            db, sql: "SELECT idx, filename, mime_type, size FROM attachments WHERE message_rid = ? ORDER BY idx",
            arguments: [rid]
        ).map { attachment in
            let name: String? = attachment["filename"]
            return AttachmentSummary(
                index: attachment["idx"], filename: name.map { UntrustedText($0) }, mimeType: attachment["mime_type"],
                size: attachment["size"])
        }
        let body: String = row["body_text"]
        return MessageDetail(
            summary: summary, cc: try addresses("cc"), replyTo: try addresses("reply_to"),
            messageIDHeader: row["message_id_header"], body: body.isEmpty ? nil : UntrustedText(body), raw: nil,
            rawTruncated: false, attachments: attachments)
    }
}

extension MailIndexService {
    /// Threads whose latest message sits in a Sent mailbox, was received between `withinDays` and `days` days ago,
    /// and has nothing newer in its thread. A message with no thread counts as its own thread.
    public func findAwaitingReply(_ request: AwaitingReplyRequest) async throws(MailServiceError) -> [MessageSummary] {
        guard (0...AwaitingReplyRequest.maxDays).contains(request.days) else {
            throw .invalidArgument(field: "days", reason: "must be between 0 and \(AwaitingReplyRequest.maxDays)")
        }
        guard (request.days...AwaitingReplyRequest.maxDays).contains(request.withinDays) else {
            throw .invalidArgument(
                field: "within_days", reason: "must be between days and \(AwaitingReplyRequest.maxDays)")
        }
        guard (1...AwaitingReplyRequest.maxLimit).contains(request.limit) else {
            throw .invalidArgument(field: "limit", reason: "must be between 1 and \(AwaitingReplyRequest.maxLimit)")
        }
        let now = Int64(Date().timeIntervalSince1970)
        let newest = now - Int64(request.days) * 86_400
        let oldest = now - Int64(request.withinDays) * 86_400
        let scope = scope
        return try await mapServiceErrors {
            try await pool.read { db in
                let allowed = scope.condition("m.account_id", firstIndex: 5)
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT \(Self.summaryColumns) FROM messages m
                        WHERE m.date_received <= ?1 AND m.date_received >= ?2
                          AND (?3 IS NULL OR m.account_id = ?3) AND \(allowed.sql)
                          AND EXISTS (SELECT 1 FROM message_mailboxes mm JOIN mailboxes mb ON mb.id = mm.mailbox_id
                                       WHERE mm.message_rid = m.rid AND mb.role = 'sent')
                          AND (m.thread_id IS NULL OR NOT EXISTS (
                                SELECT 1 FROM messages later WHERE later.thread_id = m.thread_id
                                  AND (later.date_received > m.date_received
                                       OR (later.date_received = m.date_received AND later.rid > m.rid))))
                        ORDER BY m.date_received DESC, m.rid DESC LIMIT ?4
                        """,
                    arguments: StatementArguments(
                        [
                            newest.databaseValue, oldest.databaseValue, request.accountID.databaseValue,
                            request.limit.databaseValue,
                        ]
                            + allowed.arguments))
                return try Self.hydrate(rows, in: db)
            }
        }
    }
    /// Changes after the cursor, in sequence order, from the change log the index keeps (decision 0019). Messages in
    /// accounts outside the allowlist are left out, removals included.
    public func listChanges(_ request: ChangesRequest) async throws(MailServiceError) -> ChangePage {
        guard (1...ChangesRequest.maxLimit).contains(request.limit) else {
            throw .invalidArgument(field: "limit", reason: "must be between 1 and \(ChangesRequest.maxLimit)")
        }
        let scope = scope
        let wanted = request.cursor
        return try await mapServiceErrors {
            try await pool.read { db in
                let epoch =
                    try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = 'change_epoch'") ?? ""
                let floor =
                    Int64(
                        try String.fetchOne(
                            db, sql: "SELECT value FROM sync_state WHERE key = 'removals_floor'") ?? "0") ?? 0
                let current = try Int64.fetchOne(db, sql: "SELECT seq FROM change_counter WHERE one = 1") ?? 0
                guard let wanted else {
                    return ChangePage(
                        cursor: ChangeCursor(epoch: epoch, seq: current).encoded, changed: [], removed: [],
                        hasMore: false)
                }
                guard let after = ChangeCursor(decoding: wanted), after.epoch == epoch, after.seq <= current,
                    after.seq >= floor
                else { throw MailServiceError.cursorExpired }
                let allowedM = scope.condition("account_id", firstIndex: 3)
                let allowedR = scope.condition("account_id", firstIndex: 3 + allowedM.arguments.count)
                let events = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT seq, id, removed FROM (
                            SELECT change_seq AS seq, id, 0 AS removed FROM messages
                            WHERE change_seq > ?1 AND \(allowedM.sql)
                            UNION ALL
                            SELECT seq, id, 1 AS removed FROM removals WHERE seq > ?1 AND \(allowedR.sql)
                        ) ORDER BY seq LIMIT ?2
                        """,
                    arguments: StatementArguments(
                        [after.seq.databaseValue, (request.limit + 1).databaseValue] + allowedM.arguments
                            + allowedR.arguments))
                let page = events.prefix(request.limit)
                let changedIDs = page.filter { ($0["removed"] as Int) == 0 }.map { $0["id"] as String }
                let removed = page.filter { ($0["removed"] as Int) == 1 }.map { $0["id"] as String }
                var changed: [MessageSummary] = []
                if !changedIDs.isEmpty {
                    let rows = try Row.fetchAll(
                        db,
                        sql:
                            "SELECT \(Self.summaryColumns) FROM messages m WHERE m.id IN (\(databaseQuestionMarks(count: changedIDs.count))) ORDER BY m.change_seq",
                        arguments: StatementArguments(changedIDs))
                    changed = try Self.hydrate(rows, in: db)
                }
                let last = page.last.map { $0["seq"] as Int64 } ?? max(after.seq, events.isEmpty ? current : after.seq)
                return ChangePage(
                    cursor: ChangeCursor(epoch: epoch, seq: last).encoded, changed: changed, removed: removed,
                    hasMore: events.count > request.limit)
            }
        }
    }
}

/// A `list_changes` position: the index's epoch and a change sequence, as an opaque, URL-safe string
/// (`c1.<epoch>.<seq>`). Deterministic: the same index state gives the same cursor.
struct ChangeCursor: Equatable {
    var epoch: String
    var seq: Int64

    var encoded: String { "c1.\(epoch).\(seq)" }

    init(epoch: String, seq: Int64) {
        self.epoch = epoch
        self.seq = seq
    }

    init?(decoding text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "c1", !parts[1].isEmpty, parts[1].count <= 32,
            parts[1].allSatisfy(\.isHexDigit), let seq = Int64(parts[2]), seq >= 0
        else { return nil }
        self.epoch = String(parts[1])
        self.seq = seq
    }
}
