import CryptoKit
import Foundation
import GRDB
import MailModel
import SQLite3

@testable import MailIndex

/// A scratch directory removed when the value goes out of scope of `withTemporaryDirectory`.
@discardableResult
func withTemporaryDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "mailindex-tests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try await body(directory)
}

func date(_ iso: String) -> Date {
    let formatter = ISO8601DateFormatter()
    guard let value = formatter.date(from: iso) else { fatalError("bad test date \(iso)") }
    return value
}

let utc = TimeZone(secondsFromGMT: 0) ?? .current

/// A settable clock for quarantine backoff tests.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

let accountA = "AAAA-1111"
let accountB = "BBBB-2222"
func url(_ account: String, _ host: String, _ path: String) -> String { "imap://\(account)@\(host)/\(path)" }
let alphaInbox = url(accountA, "imap.alpha.test", "INBOX")
let alphaSent = url(accountA, "imap.alpha.test", "Sent%20Messages")
let alphaDrafts = url(accountA, "imap.alpha.test", "Drafts")
let alphaAllMail = url(accountA, "imap.alpha.test", "%5BGmail%5D/All%20Mail")
let betaInbox = url(accountB, "imap.beta.test", "INBOX")
let betaArchive = url(accountB, "imap.beta.test", "Archive")

/// A message the tests describe in plain terms; `item` builds the RFC 5322 bytes.
struct Spec {
    var rowID: Int64
    var mailbox: String
    var messageID: String?
    var subject: String
    var from: (name: String?, email: String)?
    var to: [String] = []
    var cc: [String] = []
    var body: String
    var received: Date
    var read = true
    var flagged = false
    var size = 1_000
    var attachments: [String] = []
    var root: String?
    var extraHeaders: [String] = []
    var replied = false
    var forwarded = false
    var urgent = false
    var category: SourceCategory = .none
    var mailImportant = false

    func rfc822() -> [UInt8] {
        var headers: [String] = []
        if let messageID { headers.append("Message-ID: <\(messageID)>") }
        headers.append("Date: Mon, 01 Jan 2024 00:00:00 +0000")
        if let from { headers.append("From: " + (from.name.map { "\($0) <\(from.email)>" } ?? from.email)) }
        if !to.isEmpty { headers.append("To: " + to.joined(separator: ", ")) }
        if !cc.isEmpty { headers.append("Cc: " + cc.joined(separator: ", ")) }
        headers.append("Subject: \(subject)")
        headers.append(contentsOf: extraHeaders)
        headers.append("MIME-Version: 1.0")
        var text: String
        if attachments.isEmpty {
            headers.append("Content-Type: text/plain; charset=utf-8")
            text = headers.joined(separator: "\r\n") + "\r\n\r\n" + body + "\r\n"
        } else {
            headers.append("Content-Type: multipart/mixed; boundary=\"BND\"")
            text =
                headers.joined(separator: "\r\n") + "\r\n\r\n--BND\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
            text += body + "\r\n"
            for name in attachments {
                text += "--BND\r\nContent-Type: application/pdf; name=\"\(name)\"\r\n"
                text += "Content-Disposition: attachment; filename=\"\(name)\"\r\n"
                text += "Content-Transfer-Encoding: base64\r\n\r\nJVBERi0xLjQK\r\n"
            }
            text += "--BND--\r\n"
        }
        return Array(text.utf8)
    }

    var item: IngestItem {
        IngestItem(
            source: SourceMessage(
                rowID: rowID, mailboxURL: mailbox, messageIDHeader: messageID.map { "<\($0)>" }, subject: subject,
                from: from.map { Address(name: $0.name, email: $0.email) },
                to: to.map { Address(name: nil, email: $0) }, cc: cc.map { Address(name: nil, email: $0) },
                dateReceived: received, size: size, read: read, flagged: flagged,
                flagColor: flagged ? 2 : nil, replied: replied, forwarded: forwarded, urgent: urgent,
                category: category, mailImportant: mailImportant, conversationRootMessageID: root.map { "<\($0)>" }),
            payload: .rfc822(rfc822()))
    }
}

/// The shared dataset. Subjects are unique so tests can name results by subject.
let dataset: [Spec] = [
    Spec(
        rowID: 1, mailbox: alphaInbox, messageID: "m1@x", subject: "Quarterly invoice 0042",
        from: ("Alice Example", "alice@example.com"), to: ["bob@example.net"],
        body: "Please find the invoice attached. The résumé of expenses follows.",
        received: date("2024-03-10T12:00:00Z"), read: false, size: 5_000,
        attachments: ["invoice-2026-0042.pdf"], root: "root1@x"),
    Spec(
        rowID: 2, mailbox: alphaInbox, messageID: "m2@x", subject: "Lunch plans",
        from: ("Bob", "bob@example.net"), to: ["alice@example.com"], cc: ["carol@example.org"],
        body: "Lunch tomorrow? We can hold the meeting at noon.", received: date("2024-03-11T12:00:00Z"),
        flagged: true, size: 1_200, root: "root2@x"),
    Spec(
        rowID: 3, mailbox: alphaSent, messageID: "m3@x", subject: "Re: Lunch plans",
        from: (nil, "alice@example.com"), to: ["bob@example.net"], body: "Noon works. Bring the invoice.",
        received: date("2024-03-12T12:00:00Z"), size: 900, root: "root2@x"),
    Spec(
        rowID: 4, mailbox: alphaDrafts, messageID: "m4@x", subject: "Draft proposal",
        from: (nil, "alice@example.com"), to: ["dave@example.com"], body: "Work in progress on the proposal.",
        received: date("2024-03-13T12:00:00Z"), size: 700),
    Spec(
        rowID: 5, mailbox: betaInbox, messageID: "m5@x", subject: "Weekly meeting notes",
        from: ("Erin", "erin@beta.test"), to: ["team@beta.test"],
        body: "meeting notes meeting agenda budget budget budget", received: date("2024-02-01T09:00:00Z"),
        read: false, flagged: true, size: 30_000),
    Spec(
        rowID: 6, mailbox: betaInbox, messageID: "m6@x", subject: "Newsletter",
        from: (nil, "news@promo.example"), to: ["team@beta.test"], body: "unsubscribe offer sale",
        received: date("2024-01-15T09:00:00Z"), read: false, size: 150_000),
    Spec(
        rowID: 7, mailbox: betaArchive, messageID: "m7@x", subject: "Old thread budget",
        from: (nil, "frank@beta.test"), to: ["team@beta.test"], body: "budget approval",
        received: date("2023-12-31T23:30:00Z"),
        size: 2_000),
    // The same message as #2, filed in a second mailbox (Gmail All Mail).
    Spec(
        rowID: 8, mailbox: alphaAllMail, messageID: "m2@x", subject: "Lunch plans",
        from: ("Bob", "bob@example.net"), to: ["alice@example.com"], cc: ["carol@example.org"],
        body: "Lunch tomorrow? We can hold the meeting at noon.", received: date("2024-03-11T12:00:00Z"),
        flagged: true, size: 1_200, root: "root2@x"),
]

func makeStore(
    in directory: URL, name: String = "index.sqlite", clock: TestClock? = nil
) throws -> MailIndexStore {
    let path = directory.appendingPathComponent(name).path
    if let clock { return try MailIndexStore(path: path, now: { clock.now }) }
    return try MailIndexStore(path: path)
}

func makeService(_ store: MailIndexStore) -> MailIndexService {
    MailIndexService(store: store, timeZone: utc)
}

/// Titles of the search results for `query`, newest first.
func subjects(_ service: MailIndexService, _ query: String, sort: SearchSort = .newest) async throws -> [String] {
    var titles: [String] = []
    var cursor: String?
    repeat {
        let page = try await service.search(SearchRequest(query: query, limit: 100, cursor: cursor, sort: sort))
        titles += page.items.map(\.subject.text)
        cursor = page.nextCursor
    } while cursor != nil
    return titles
}

// MARK: Synthetic Envelope Index

/// DDL of the subset schema the adapter maps. Built only inside tests, in a temporary file.
let envelopeDDL = [
    "CREATE TABLE message_global_data (ROWID INTEGER PRIMARY KEY, message_id_header TEXT, model_category INTEGER, model_subcategory INTEGER, category_model_version INTEGER, model_high_impact INTEGER)",
    "CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT)",
    "CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT)",
    "CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT, total_count INTEGER, unread_count INTEGER)",
    """
    CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, message_id INTEGER, global_message_id INTEGER, \
    sender INTEGER, subject_prefix TEXT, subject INTEGER, date_sent INTEGER, date_received INTEGER, mailbox INTEGER, \
    flags INTEGER, read INTEGER, flagged INTEGER, deleted INTEGER, size INTEGER, conversation_id INTEGER, \
    flag_color INTEGER, is_urgent INTEGER DEFAULT 0)
    """,
    "CREATE TABLE recipients (message INTEGER, address INTEGER, type INTEGER, position INTEGER)",
]

/// Builds a synthetic Envelope Index with five live messages, one deleted message and a Bcc recipient.
func makeEnvelopeIndex(at path: String, ddl: [String] = envelopeDDL) throws {
    let queue = try DatabaseQueue(path: path)
    try queue.write { db in
        for statement in ddl { try db.execute(sql: statement) }
        try db.execute(
            sql: """
                -- Categories (decision 0024): 1 primary, 2 updates marked important, 3 a version not checked, 4 none.
                INSERT INTO message_global_data (ROWID, message_id_header, model_category, category_model_version, model_high_impact)
                    VALUES (1, '<e1@x>', 0, 3, 0), (2, '<e2@x>', 2, 3, 1), (3, '<e3@x>', 1, 9, 1), (4, NULL, NULL, NULL, NULL),
                    (5, '<e5@x>', NULL, NULL, NULL);
                INSERT INTO subjects VALUES (1, 'Envelope one'), (2, 'Envelope two'), (3, 'Envelope three'), (4, 'No id'), (5, 'Gone');
                INSERT INTO addresses VALUES (1, 'alice@example.com', 'Alice Example'), (2, 'bob@example.net', 'Bob'),
                    (3, 'carol@example.org', NULL), (4, 'bcc@example.org', NULL);
                INSERT INTO mailboxes VALUES (1, '\(alphaInbox)', 4, 2), (2, '\(alphaSent)', 1, 0);
                -- Mirrors the real V10 shape: message_global_data joins on global_message_id (message_id holds unrelated
                -- values here, so a wrong join fails), the subject is subject_prefix || subjects.subject, and junk is
                -- bit 24 of flags (bit 0 read, bit 1 deleted, bit 4 flagged).
                INSERT INTO messages (ROWID, message_id, global_message_id, subject_prefix, subject, sender, date_sent, date_received, mailbox, flags, read, flagged, flag_color, deleted, size, conversation_id) VALUES
                    (10, 901, 1, NULL, 1, 1, 1710000000, 1710000100, 1, 16, 0, 1, 3, 0, 2048, 7),
                    (11, 902, 2, '', 2, 2, 1710001000, 1710001100, 1, 1, 1, 0, NULL, 0, 1024, 7),
                    (12, 903, 3, 'Re: ', 3, 1, 1710002000, 1710002100, 2, 16777217, 1, 0, NULL, 0, 512, 8),
                    (13, 904, 4, NULL, 4, 2, NULL, 1710003100, 1, 0, 0, 0, NULL, 0, 256, NULL),
                    (14, 905, 5, NULL, 5, 2, 1710004000, 1710004100, 1, 3, 1, 0, NULL, 1, 128, 7);
                INSERT INTO recipients VALUES (10, 2, 0, 0), (10, 3, 1, 0), (10, 4, 2, 0), (11, 1, 0, 0);
                """)
    }
}

func fileDigest(_ path: String) throws -> String {
    SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: path))).map { String(format: "%02x", $0) }.joined()
}

/// Holds `BEGIN EXCLUSIVE` on a rollback-journal database, as a writer inside Mail would.
final class ExclusiveLock: @unchecked Sendable {
    private var handle: OpaquePointer?

    init(path: String) throws {
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
            sqlite3_exec(handle, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK
        else { throw MailServiceError.internalError(reason: "test lock failed") }
    }

    func release() {
        sqlite3_exec(handle, "COMMIT", nil, nil, nil)
        sqlite3_close(handle)
        handle = nil
    }

    deinit { if handle != nil { release() } }
}
