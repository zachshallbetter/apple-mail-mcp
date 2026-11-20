import Foundation
import GRDB
import MailIdentity
import MailModel
import MailParsing

/// The project index database and its only writer (decision 0005).
public final class MailIndexStore: Sendable {
    let pool: DatabasePool
    let now: @Sendable () -> Date

    /// Opens or creates the index at `path` and applies every migration.
    public init(path: String, now: @escaping @Sendable () -> Date = { Date() }) throws(MailServiceError) {
        self.now = now
        do {
            var configuration = Configuration()
            configuration.busyMode = .timeout(5)
            // `index_now()` gives SQL the store's clock, so the removal trigger and pruning agree (decision 0019).
            configuration.prepareDatabase { db in
                db.add(
                    function: DatabaseFunction("index_now", argumentCount: 0, pure: false) { _ in epochSeconds(now()) })
            }
            let pool = try DatabasePool(path: path, configuration: configuration)
            try IndexSchema.migrator().migrate(pool)
            self.pool = pool
        } catch let error as DatabaseError {
            throw mapDatabaseError(error)
        } catch {
            throw .internalError(reason: String(describing: type(of: error)))
        }
    }

    // MARK: Ingest

    /// Indexes a batch. Every item is prepared on its own (parse, identity); an item that cannot be
    /// prepared is quarantined with its reason and the rest are still indexed. Re-ingesting an item
    /// updates its rows (idempotent) and clears any quarantine entry for it.
    ///
    /// Only typed preparation failures (`MailParsingError`, `MailIdentityError`, an unusable mailbox URL)
    /// are quarantined. A database error aborts the call and rolls the whole batch back.
    public func ingest(_ items: [IngestItem]) async throws(MailServiceError) -> IngestReport {
        let prepared = try await Self.prepareConcurrently(items)
        let stamp = epochSeconds(now())
        return try await mapServiceErrors {
            try await pool.write { db in
                var report = IngestReport(indexed: 0, quarantined: 0, quarantinedKeys: [])
                for (item, outcome) in zip(items, prepared) {
                    switch outcome {
                    case .success(let message):
                        try Self.write(message, in: db)
                        report.indexed += 1
                    case .failure(let failure):
                        let key = quarantineKey(mailboxURL: item.source.mailboxURL, rowID: item.source.rowID)
                        try Self.quarantine(
                            key: key, source: item.source, failure: failure, at: stamp, in: db)
                        report.quarantined += 1
                        report.quarantinedKeys.append(key)
                    }
                }
                try db.execute(
                    sql:
                        "INSERT INTO sync_state(key, value) VALUES ('index_as_of', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    arguments: [String(stamp)])
                return report
            }
        }
    }

    /// Parses every item's message (the expensive, pure step) across the CPU cores, keeping input order. The single
    /// write transaction that follows stays serial.
    static func prepareConcurrently(_ items: [IngestItem]) async throws(MailServiceError) -> [Result<
        PreparedMessage, PrepareFailure
    >] {
        let width = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8))
        guard items.count > 1, width > 1 else {
            return try items.map { item throws(MailServiceError) in try prepare(item) }
        }
        let chunk = (items.count + width - 1) / width
        let ranges = stride(from: 0, to: items.count, by: chunk).map { $0..<min($0 + chunk, items.count) }
        let results: [[Result<PreparedMessage, PrepareFailure>]]
        do {
            results = try await withThrowingTaskGroup(of: (Int, [Result<PreparedMessage, PrepareFailure>]).self) {
                group in
                for (index, range) in ranges.enumerated() {
                    let slice = Array(items[range])
                    group.addTask { (index, try slice.map { item throws(MailServiceError) in try prepare(item) }) }
                }
                var ordered = [[Result<PreparedMessage, PrepareFailure>]](repeating: [], count: ranges.count)
                for try await (index, part) in group { ordered[index] = part }
                return ordered
            }
        } catch let error as MailServiceError {
            throw error
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .internalError(reason: String(describing: type(of: error)))
        }
        return results.flatMap { $0 }
    }

    /// Registers mailboxes (and their accounts) that have no messages yet.
    public func upsertMailboxes(_ mailboxes: [SourceMailbox]) async throws(MailServiceError) {
        try await mapServiceErrors {
            try await pool.write { db in
                for mailbox in mailboxes {
                    guard let parts = MailboxURLParts(url: mailbox.url),
                        let id = try? MailboxID(accountID: parts.accountID, mailboxURL: mailbox.url)
                    else { continue }
                    try Self.upsertAccount(parts, in: db)
                    try Self.upsertMailbox(id: id.rawValue, url: mailbox.url, parts: parts, in: db)
                }
            }
        }
    }

    /// Records which Envelope Index schema the data came from (shown by `server_status`).
    public func recordSourceSchema(fingerprint: String, supported: Bool) async throws(MailServiceError) {
        try await mapServiceErrors {
            try await pool.write { db in
                let upsert =
                    "INSERT INTO sync_state(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value"
                try db.execute(sql: upsert, arguments: ["schema_fingerprint", fingerprint])
                try db.execute(sql: upsert, arguments: ["schema_supported", supported ? "1" : "0"])
            }
        }
    }

    /// Quarantined messages whose next retry time has passed, oldest first. Pass nil for all of them.
    public func quarantineEntries(dueAt: Date? = nil) async throws(MailServiceError) -> [QuarantineEntry] {
        try await mapServiceErrors {
            try await pool.read { db in
                let cutoff = dueAt.map(epochSeconds)
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT source_key, mailbox_url, source_rowid, reason, detail, attempts,
                               first_failed_at, last_failed_at, next_retry_at
                        FROM quarantine WHERE (?1 IS NULL OR next_retry_at <= ?1)
                        ORDER BY first_failed_at, source_key
                        """,
                    arguments: [cutoff])
                return rows.map { row in
                    QuarantineEntry(
                        sourceKey: row["source_key"], mailboxURL: row["mailbox_url"],
                        sourceRowID: row["source_rowid"], reason: row["reason"], detail: row["detail"],
                        attempts: row["attempts"],
                        firstFailedAt: Date(timeIntervalSince1970: Double(row["first_failed_at"] as Int64)),
                        lastFailedAt: Date(timeIntervalSince1970: Double(row["last_failed_at"] as Int64)),
                        nextRetryAt: Date(timeIntervalSince1970: Double(row["next_retry_at"] as Int64)))
                }
            }
        }
    }

    // MARK: Preparation (pure, no database)

    struct PrepareFailure: Error, Sendable {
        var reason: String
        var detail: String
    }

    struct PreparedAttachment: Sendable {
        var index: Int
        var filename: String?
        var mimeType: String
        var size: Int
    }

    struct PreparedMessage: Sendable {
        var messageID: String
        var threadID: String?
        var accountID: String
        var parts: MailboxURLParts
        var mailboxID: String
        var source: SourceMessage
        var messageIDHeader: String?
        var subject: String
        var from: Address?
        var to: [Address]
        var cc: [Address]
        var replyTo: [Address]
        var body: String
        var snippet: String
        var attachments: [PreparedAttachment]
        var partial: Bool
        /// The `List-Id` header's list identifier, lower-cased (decision 0019).
        var listID: String?
        var unsubscribe: UnsubscribeKind
        /// The first calendar part that holds an event (decision 0025), with its text capped for the index.
        var invite: CalendarInvite?
        var inviteRaw: String?
    }

    /// The identifier inside `List-Id` (`Name <list.example.com>` gives `list.example.com`), lower-cased; nil when
    /// the header is absent or empty.
    static func listID(from header: String?) -> String? {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty else {
            return nil
        }
        var value = header
        if let open = header.lastIndex(of: "<"), let close = header[open...].firstIndex(of: ">") {
            value = String(header[header.index(after: open)..<close])
        }
        let trimmed = value.trimmingCharacters(in: .whitespaces).lowercased()
        return trimmed.isEmpty ? nil : String(trimmed.prefix(255))
    }

    static func prepare(_ item: IngestItem) throws(MailServiceError) -> Result<PreparedMessage, PrepareFailure> {
        let source = item.source
        guard let parts = MailboxURLParts(url: source.mailboxURL) else {
            return .failure(PrepareFailure(reason: QuarantineReason.invalidMailboxURL, detail: "mailbox URL unusable"))
        }
        do {
            let message: MIMEMessage?
            switch item.payload {
            case .emlx(let bytes): message = try EmlxFile(parsing: bytes).parseMessage()
            case .rfc822(let bytes): message = try MIMEMessage.parse(bytes)
            case .none: message = nil
            }

            let sourceHeader = source.messageIDHeader.map(normalizeMessageID) ?? ""
            let header =
                sourceHeader.isEmpty ? message?.headers.first(named: "message-id")?.rawValue : source.messageIDHeader
            let fallback = message.map { m in
                NomidHeaders(
                    date: m.headers.first(named: "date")?.rawValue ?? "",
                    from: m.headers.first(named: "from")?.rawValue ?? "",
                    to: m.headers.first(named: "to")?.rawValue ?? "",
                    subject: m.headers.first(named: "subject")?.rawValue ?? "")
            }
            let messageID = try MessageID(
                accountID: parts.accountID, messageIDHeader: header, fallbackHeaders: fallback)
            let mailboxID = try MailboxID(accountID: parts.accountID, mailboxURL: source.mailboxURL)

            var threadID: String?
            if let root = source.conversationRootMessageID, !normalizeMessageID(root).isEmpty {
                threadID = try ThreadID(accountID: parts.accountID, rootMessageID: root).rawValue
            }

            let normalizedHeader = header.map(normalizeMessageID).flatMap { $0.isEmpty ? nil : $0 }
            let mimeFrom = message?.from.first.map { Address(name: $0.name, email: $0.address) }
            let mimeTo = message?.to.map { Address(name: $0.name, email: $0.address) } ?? []
            let mimeCc = message?.cc.map { Address(name: $0.name, email: $0.address) } ?? []
            let replyTo =
                message?.headers.values(named: "reply-to")
                .flatMap { MailParsing.Mailbox.parseList($0.rawValue) }
                .map { Address(name: $0.name, email: $0.address) } ?? []

            let body = String((message?.textBody?.text ?? "").prefix(MailIndexLimits.maxBodyCharacters))
            let invite = Self.invite(in: message, extra: item.calendarParts)
            let attachments = (message?.attachments ?? []).prefix(MailIndexLimits.maxAttachments).enumerated()
                .map { offset, info in
                    PreparedAttachment(
                        index: offset, filename: info.filename, mimeType: info.mimeType, size: info.size)
                }

            return .success(
                PreparedMessage(
                    messageID: messageID.rawValue, threadID: threadID, accountID: parts.accountID, parts: parts,
                    mailboxID: mailboxID.rawValue, source: source, messageIDHeader: normalizedHeader,
                    subject: source.subject ?? message?.subject ?? "", from: source.from ?? mimeFrom,
                    to: source.to.isEmpty ? mimeTo : source.to, cc: source.cc.isEmpty ? mimeCc : source.cc,
                    replyTo: replyTo, body: body, snippet: Self.snippet(of: body), attachments: Array(attachments),
                    partial: message == nil || message?.isPartial == true,
                    listID: Self.listID(from: message?.headers.first(named: "list-id")?.rawValue),
                    unsubscribe: UnsubscribeKind.from(
                        header: message?.headers.first(named: "list-unsubscribe")?.rawValue,
                        post: message?.headers.first(named: "list-unsubscribe-post")?.rawValue),
                    invite: invite?.invite, inviteRaw: invite?.raw))
        } catch let error as MailParsingError {
            switch error {
            case .emptyInput:
                return .failure(PrepareFailure(reason: QuarantineReason.emptyInput, detail: "message has no bytes"))
            case .inputTooLarge(let count, let limit):
                return .failure(
                    PrepareFailure(
                        reason: QuarantineReason.inputTooLarge, detail: "\(count) bytes exceeds limit \(limit)"))
            }
        } catch let error as MailIdentityError {
            switch error {
            case .missingMessageIDAndHeaders:
                return .failure(
                    PrepareFailure(
                        reason: QuarantineReason.missingIdentity, detail: "no Message-ID and no headers to derive one"))
            case .emptyAccountID:
                return .failure(PrepareFailure(reason: QuarantineReason.invalidAccount, detail: "empty account"))
            case .emptyRootMessageID:
                return .failure(
                    PrepareFailure(reason: QuarantineReason.emptyRootMessageID, detail: "empty conversation root"))
            case .invalidMailboxURL:
                return .failure(
                    PrepareFailure(reason: QuarantineReason.invalidMailboxURL, detail: "mailbox URL unusable"))
            case .fieldTooLong:
                return .failure(
                    PrepareFailure(reason: QuarantineReason.fieldTooLong, detail: "identity field too long"))
            }
        } catch {
            // Parsing and identity throw only the types above. Anything else is a defect: the batch fails.
            throw .internalError(reason: String(describing: type(of: error)))
        }
    }

    static func snippet(of body: String) -> String {
        var out = ""
        var pendingSpace = false
        var count = 0
        for character in body {
            if character.isWhitespace {
                pendingSpace = !out.isEmpty
                continue
            }
            if pendingSpace {
                out.append(" ")
                count += 1
                pendingSpace = false
            }
            guard count < MailIndexLimits.snippetCharacters else { break }
            out.append(character)
            count += 1
        }
        return String(out.prefix(MailIndexLimits.snippetCharacters))
    }

    // MARK: Writes

    static func upsertAccount(_ parts: MailboxURLParts, in db: Database) throws {
        let statement = try db.cachedStatement(
            sql: """
                INSERT INTO accounts(id, name, kind) VALUES (?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET name = excluded.name, kind = excluded.kind
                """)
        try statement.execute(arguments: [parts.accountID, parts.accountName, parts.accountKind])
    }

    static func upsertMailbox(id: String, url: String, parts: MailboxURLParts, in db: Database) throws {
        let statement = try db.cachedStatement(
            sql: """
                INSERT INTO mailboxes(id, account_id, url, path, role) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET url = excluded.url, path = excluded.path, role = excluded.role
                """)
        try statement.execute(arguments: [id, parts.accountID, url, parts.path, parts.role?.rawValue])
    }

    static func text(_ addresses: [Address]) -> String {
        addresses.map { [$0.name, $0.email].compactMap { $0 }.joined(separator: " ") }.joined(separator: " ")
    }

    static func write(_ m: PreparedMessage, in db: Database) throws {
        try upsertAccount(m.parts, in: db)
        try upsertMailbox(id: m.mailboxID, url: m.source.mailboxURL, parts: m.parts, in: db)

        let fromText = m.from.map { text([$0]) } ?? ""
        let toText = text(m.to)
        let ccText = text(m.cc)
        let allText = [fromText, toText, ccText].filter { !$0.isEmpty }.joined(separator: " ")
        let attachmentNames = m.attachments.compactMap(\.filename).joined(separator: " ")
        let s = m.source
        // The embedding covers subject and snippet; a row whose text is unchanged keeps its vector.
        let previous = try Row.fetchOne(
            db.cachedStatement(sql: "SELECT subject, snippet FROM messages WHERE id = ?"), arguments: [m.messageID])
        let textChanged =
            previous.map { ($0["subject"] as String) != m.subject || ($0["snippet"] as String) != m.snippet }
            ?? true

        let upsert = try db.cachedStatement(
            sql: """
                INSERT INTO messages(
                    id, account_id, thread_id, message_id_header, subject, from_text, to_text, cc_text,
                    addresses_text, body_text, attachment_names, snippet, date_received, date_sent, size,
                    read, flagged, flag_color, junk, has_attachments, partial_content, list_id, unsubscribe, replied,
                    forwarded, urgent, category, mail_important)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    account_id = excluded.account_id, thread_id = excluded.thread_id,
                    message_id_header = excluded.message_id_header, subject = excluded.subject,
                    from_text = excluded.from_text, to_text = excluded.to_text, cc_text = excluded.cc_text,
                    addresses_text = excluded.addresses_text, body_text = excluded.body_text,
                    attachment_names = excluded.attachment_names, snippet = excluded.snippet,
                    date_received = excluded.date_received, date_sent = excluded.date_sent,
                    size = excluded.size, read = excluded.read, flagged = excluded.flagged,
                    flag_color = excluded.flag_color, junk = excluded.junk,
                    has_attachments = excluded.has_attachments, partial_content = excluded.partial_content,
                    list_id = excluded.list_id, unsubscribe = excluded.unsubscribe, replied = excluded.replied,
                    forwarded = excluded.forwarded, urgent = excluded.urgent, category = excluded.category,
                    mail_important = excluded.mail_important
                """)
        try upsert.execute(
            arguments: [
                m.messageID, m.accountID, m.threadID, m.messageIDHeader, m.subject, fromText, toText, ccText,
                allText, m.body, attachmentNames, m.snippet, epochSeconds(s.dateReceived),
                s.dateSent.map(epochSeconds), max(0, s.size), s.read, s.flagged, s.flagColor, s.junk,
                !m.attachments.isEmpty, m.partial, m.listID, m.unsubscribe.rawValue, s.replied, s.forwarded, s.urgent,
                s.category.stored, s.mailImportant,
            ])
        guard
            let rid = try Int64.fetchOne(
                db.cachedStatement(sql: "SELECT rid FROM messages WHERE id = ?"), arguments: [m.messageID])
        else { throw MailServiceError.internalError(reason: "message row missing after upsert") }

        // The embedded text (subject, snippet) changed; the sync engine embeds it again.
        if textChanged {
            try db.cachedStatement(sql: "DELETE FROM message_vectors WHERE rid = ?").execute(arguments: [rid])
        }

        try db.execute(sql: "DELETE FROM addresses WHERE message_rid = ?", arguments: [rid])
        let insertAddress = try db.cachedStatement(
            sql: "INSERT INTO addresses(message_rid, kind, position, name, email) VALUES (?, ?, ?, ?, ?)")
        let groups: [(String, [Address])] = [
            ("from", m.from.map { [$0] } ?? []), ("to", m.to), ("cc", m.cc), ("reply_to", m.replyTo),
        ]
        for (kind, addresses) in groups {
            for (position, address) in addresses.enumerated() {
                try insertAddress.execute(arguments: [rid, kind, position, address.name, address.email])
            }
        }

        try db.execute(sql: "DELETE FROM attachments WHERE message_rid = ?", arguments: [rid])
        let insertAttachment = try db.cachedStatement(
            sql: "INSERT INTO attachments(message_rid, idx, filename, mime_type, size) VALUES (?, ?, ?, ?, ?)")
        for attachment in m.attachments {
            try insertAttachment.execute(
                arguments: [rid, attachment.index, attachment.filename, attachment.mimeType, attachment.size])
        }

        // A copy whose calendar part isn't on disk keeps the invite another copy gave.
        if let invite = m.invite, let raw = m.inviteRaw { try Self.writeInvite(invite, raw: raw, rid: rid, db: db) }

        try db.cachedStatement(
            sql: """
                INSERT INTO message_mailboxes(message_rid, mailbox_id, source_rowid) VALUES (?, ?, ?)
                ON CONFLICT(message_rid, mailbox_id) DO UPDATE SET source_rowid = excluded.source_rowid
                """
        ).execute(arguments: [rid, m.mailboxID, s.rowID])

        try db.cachedStatement(sql: "DELETE FROM quarantine WHERE source_key = ?")
            .execute(arguments: [quarantineKey(mailboxURL: s.mailboxURL, rowID: s.rowID)])
    }

    /// First retry after 60 s, doubling per failed attempt, capped at one day.
    static func quarantine(
        key: String, source: SourceMessage, failure: PrepareFailure, at stamp: Int64, in db: Database
    ) throws {
        try db.cachedStatement(
            sql: """
                INSERT INTO quarantine(
                    source_key, mailbox_url, source_rowid, reason, detail, attempts,
                    first_failed_at, last_failed_at, next_retry_at)
                VALUES (?1, ?2, ?3, ?4, ?5, 1, ?6, ?6, ?6 + 60)
                ON CONFLICT(source_key) DO UPDATE SET
                    reason = excluded.reason, detail = excluded.detail, attempts = attempts + 1,
                    last_failed_at = excluded.last_failed_at,
                    next_retry_at = excluded.last_failed_at + MIN(60 * (1 << MIN(attempts, 20)), 86400)
                """
        ).execute(arguments: [key, source.mailboxURL, source.rowID, failure.reason, failure.detail, stamp])
    }
}

extension UnsubscribeKind {
    /// How a message offers to unsubscribe, from `List-Unsubscribe` and `List-Unsubscribe-Post` (RFC 2369, 8058).
    static func from(header: String?, post: String?) -> UnsubscribeKind {
        guard let header else { return .none }
        let targets = header.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
                .lowercased()
        }
        let web = targets.contains { $0.hasPrefix("https://") || $0.hasPrefix("http://") }
        if web, post?.lowercased().contains("list-unsubscribe=one-click") == true { return .oneClick }
        if web { return .http }
        return targets.contains { $0.hasPrefix("mailto:") } ? .mailto : .none
    }
}

// MARK: Invites (decision 0025)

extension MailIndexStore {
    /// Largest invite text kept in the index.
    static let maxInviteRawBytes = 65_536

    /// The first calendar part in the message, then in `extra` (Mail's Attachments folder), that holds an event.
    static func invite(in message: MIMEMessage?, extra: [[UInt8]]) -> (invite: CalendarInvite, raw: String)? {
        var candidates: [[UInt8]] = []
        if let message {
            for info in message.attachments
            where ["text/calendar", "application/ics"].contains(info.mimeType)
                || info.filename?.lowercased().hasSuffix(".ics") == true
            {
                if let body = message.root.part(at: info.path)?.decodedBody, !body.isEmpty { candidates.append(body) }
            }
        }
        candidates += extra
        for bytes in candidates {
            guard let invite = CalendarInvite(parsing: bytes) else { continue }
            let text = String(decoding: bytes.prefix(maxInviteRawBytes), as: UTF8.self)
            return (invite, text)
        }
        return nil
    }

    static func writeInvite(_ invite: CalendarInvite, raw: String, rid: Int64, db: Database) throws {
        func columns(_ time: InviteTime?) -> (at: Int64?, text: String?, zone: String?, day: Bool, unresolved: Bool) {
            switch time {
            case .instant(let date, let zone): (epochSeconds(date), nil, zone, false, false)
            case .day(let y, let m, let d):
                (
                    DateComponents(
                        calendar: Calendar(identifier: .gregorian), timeZone: TimeZone(secondsFromGMT: 0),
                        year: y, month: m, day: d
                    ).date.map(epochSeconds),
                    String(format: "%04d-%02d-%02d", y, m, d), nil, true, false
                )
            case .unresolved(let text, let zone): (nil, text, zone, false, true)
            case nil: (nil, nil, nil, false, false)
            }
        }
        let start = columns(invite.start)
        let end = columns(invite.end)
        try db.execute(sql: "DELETE FROM invites WHERE message_rid = ?", arguments: [rid])
        try db.execute(
            sql: """
                INSERT INTO invites(message_rid, uid, method, sequence, summary, location, starts_at, ends_at, all_day,
                    time_zone, time_unresolved, start_text, recurring, cancelled, organizer_email, organizer_name, raw)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                rid, invite.uid, invite.method.rawValue, invite.sequence, invite.summary, invite.location, start.at,
                end.at, start.day, start.zone, start.unresolved || end.unresolved, start.text, invite.recurring,
                invite.cancelled, invite.organizer?.email, invite.organizer?.name, raw,
            ])
        for (position, attendee) in invite.attendees.enumerated() {
            try db.execute(
                sql: """
                    INSERT INTO invite_attendees(message_rid, position, email, name, status, rsvp)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [rid, position, attendee.email, attendee.name, attendee.status.rawValue, attendee.rsvp])
        }
    }
}
