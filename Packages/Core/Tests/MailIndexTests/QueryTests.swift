import Foundation
import GRDB
import MailIdentity
import MailModel
import MailQuery
import Testing

@testable import MailIndex

/// A store holding the shared dataset, built once per test.
@discardableResult
private func withDataset<T>(_ body: (MailIndexStore, MailIndexService) async throws -> T) async throws -> T {
    try await withTemporaryDirectory { dir in
        let store = try makeStore(in: dir)
        _ = try await store.ingest(dataset.map(\.item))
        return try await body(store, makeService(store))
    }
}

private func sorted(_ values: [String]) -> [String] { values.sorted() }

@Suite struct QueryTermTests {
    @Test func everyTermHasAMapping() async throws {
        // One expectation per `Term` case. The switch has no default: a new case fails to compile here.
        func covered(_ term: Term) -> String {
            switch term {
            case .freeText: "freeText"
            case .phrase: "phrase"
            case .from: "from"
            case .to: "to"
            case .cc: "cc"
            case .subject: "subject"
            case .hasAttachment: "hasAttachment"
            case .isUnread: "isUnread"
            case .isRead: "isRead"
            case .isFlagged: "isFlagged"
            case .inMailbox: "inMailbox"
            case .account: "account"
            case .before: "before"
            case .after: "after"
            case .larger: "larger"
            case .smaller: "smaller"
            case .isJunk: "isJunk"
            case .filename: "filename"
            case .olderThan: "olderThan"
            case .newerThan: "newerThan"
            case .list: "list"
            case .isReplied: "isReplied"
            case .isForwarded: "isForwarded"
            case .isUrgent: "isUrgent"
            case .hasUnsubscribe: "hasUnsubscribe"
            case .category: "category"
            case .isImportant: "isImportant"
            case .hasInvite: "hasInvite"
            }
        }
        #expect(covered(.hasAttachment) == "hasAttachment")
    }

    @Test(
        arguments: [
            // freeText: any column; diacritics folded; whole words only.
            ("invoice", ["Quarterly invoice 0042", "Re: Lunch plans"]),
            ("resume", ["Quarterly invoice 0042"]),
            ("budget", ["Old thread budget", "Weekly meeting notes"]),
            ("budg", []),
            ("invoice-2026-0042", ["Quarterly invoice 0042"]),
            // phrase: word order matters.
            ("\"lunch tomorrow\"", ["Lunch plans"]),
            ("\"tomorrow lunch\"", []),
            // from / to / cc: case-insensitive substring of name or address.
            ("from:alice", ["Draft proposal", "Quarterly invoice 0042", "Re: Lunch plans"]),
            ("from:ALICE@EXAMPLE.COM", ["Draft proposal", "Quarterly invoice 0042", "Re: Lunch plans"]),
            ("from:\"Alice Example\"", ["Quarterly invoice 0042"]),
            ("from:al", ["Draft proposal", "Quarterly invoice 0042", "Re: Lunch plans"]),
            ("from:promo", ["Newsletter"]),
            ("to:bob", ["Quarterly invoice 0042", "Re: Lunch plans"]),
            ("to:team@beta.test", ["Newsletter", "Old thread budget", "Weekly meeting notes"]),
            ("cc:carol", ["Lunch plans"]),
            ("cc:ca", ["Lunch plans"]),
            // subject: words in the subject only.
            ("subject:lunch", ["Lunch plans", "Re: Lunch plans"]),
            ("subject:invoice", ["Quarterly invoice 0042"]),
            ("subject:noon", []),
            // flags and attachments.
            ("has:attachment", ["Quarterly invoice 0042"]),
            ("is:unread", ["Newsletter", "Quarterly invoice 0042", "Weekly meeting notes"]),
            ("is:read", ["Draft proposal", "Lunch plans", "Old thread budget", "Re: Lunch plans"]),
            ("is:flagged", ["Lunch plans", "Weekly meeting notes"]),
            // mailbox and account: by path (case-insensitive), by name, by ID.
            ("in:inbox", ["Lunch plans", "Newsletter", "Quarterly invoice 0042", "Weekly meeting notes"]),
            ("in:\"Sent Messages\"", ["Re: Lunch plans"]),
            ("in:\"[Gmail]/All Mail\"", ["Lunch plans"]),
            ("in:Drafts", ["Draft proposal"]),
            ("in:nowhere", []),
            (
                "account:imap.alpha.test",
                ["Draft proposal", "Lunch plans", "Quarterly invoice 0042", "Re: Lunch plans"]
            ),
            ("account:\(accountB)", ["Newsletter", "Old thread budget", "Weekly meeting notes"]),
            ("account:nobody", []),
            // dates (UTC): before is exclusive of the day, after includes it.
            ("before:2024-02-01", ["Newsletter", "Old thread budget"]),
            ("before:2024-01-01", ["Old thread budget"]),
            ("after:2024-03-11", ["Draft proposal", "Lunch plans", "Re: Lunch plans"]),
            ("after:2024-03-12 before:2024-03-13", ["Re: Lunch plans"]),
            // sizes in bytes: strict.
            ("larger:100000", ["Newsletter"]),
            ("smaller:1000", ["Draft proposal", "Re: Lunch plans"]),
            ("larger:1200 smaller:6000", ["Quarterly invoice 0042", "Old thread budget"]),
            // attachment file names: case-insensitive substring.
            ("filename:INVOICE", ["Quarterly invoice 0042"]),
            ("filename:.pdf", ["Quarterly invoice 0042"]),
            ("filename:docx", []),
            ("is:junk", []),
        ] as [(String, [String])])
    func term(query: String, expected: [String]) async throws {
        try await withDataset { _, service in
            let found = try await subjects(service, query)
            #expect(sorted(found) == sorted(expected), "query: \(query)")
        }
    }

    /// `older_than:` and `newer_than:` count back from the compiler's clock in calendar units.
    @Test func relativeAgesCountBackFromNow() async throws {
        try await withDataset { store, _ in
            // 2024-03-15T00:00Z: three days after the newest message (2024-03-12).
            let compiler = QueryCompiler(timeZone: utc, now: { Date(timeIntervalSince1970: 1_710_460_800) })
            func subjects(_ term: Term) async throws -> [String] {
                let compiled = try compiler.compile(.term(term))
                return try await store.pool.read { db in
                    try String.fetchAll(
                        db, sql: "SELECT m.subject FROM messages m WHERE \(compiled.whereSQL) ORDER BY m.subject",
                        arguments: StatementArguments(compiled.arguments))
                }
            }
            #expect(
                try await subjects(.newerThan(Age(count: 4, unit: .day))) == [
                    "Draft proposal", "Lunch plans", "Re: Lunch plans",
                ])
            #expect(try await subjects(.olderThan(Age(count: 2, unit: .month))) == ["Old thread budget"])
            #expect(try await subjects(.olderThan(Age(count: 1, unit: .year))).isEmpty)
            let week = try await subjects(.newerThan(Age(count: 1, unit: .week)))
            let older = try await subjects(.olderThan(Age(count: 1, unit: .week)))
            #expect(Set(week).isDisjoint(with: older))
        }
    }

    @Test func mailboxAndAccountMatchByIdentifier() async throws {
        try await withDataset { _, service in
            let sent = try MailboxID(accountID: accountA, mailboxURL: alphaSent).rawValue
            #expect(try await subjects(service, "in:\(sent)") == ["Re: Lunch plans"])
        }
    }

    @Test(
        arguments: [
            ("invoice -from:alice", []),
            ("invoice -subject:invoice", ["Re: Lunch plans"]),
            ("-is:read -has:attachment", ["Newsletter", "Weekly meeting notes"]),
            ("lunch OR budget", ["Lunch plans", "Old thread budget", "Re: Lunch plans", "Weekly meeting notes"]),
            ("(from:alice OR from:bob) -is:read", ["Quarterly invoice 0042"]),
            ("meeting -budget", ["Lunch plans"]),
            ("-meeting is:flagged", []),
            ("-(from:alice OR in:inbox)", ["Old thread budget"]),
            ("has:attachment OR larger:100000", ["Newsletter", "Quarterly invoice 0042"]),
            ("\"budget approval\" OR \"lunch tomorrow\"", ["Lunch plans", "Old thread budget"]),
        ] as [(String, [String])])
    func combinations(query: String, expected: [String]) async throws {
        try await withDataset { _, service in
            let found = try await subjects(service, query)
            #expect(sorted(found) == sorted(expected), "query: \(query)")
        }
    }

    @Test func timeZoneDecidesWhereTheDayBegins() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest(dataset.map(\.item))
            // 2024-03-10T12:00Z is still March 10 in UTC+0 but already March 11 at UTC+13.
            let ahead = MailIndexService(store: store, timeZone: TimeZone(secondsFromGMT: 13 * 3600) ?? utc)
            let behind = makeService(store)
            #expect(try await subjects(ahead, "before:2024-03-11 invoice").isEmpty)
            #expect(try await subjects(behind, "before:2024-03-11 invoice") == ["Quarterly invoice 0042"])
        }
    }

    @Test func invalidQueriesReportPosition() async throws {
        try await withDataset { _, service in
            for (query, expected) in [("foo:bar", 0), ("invoice (unclosed", 8)] {
                do {
                    _ = try await service.search(SearchRequest(query: query))
                    Issue.record("expected invalidQuery for \(query)")
                } catch let error as MailServiceError {
                    guard case .invalidQuery(_, let position) = error else {
                        Issue.record("wrong error \(error)")
                        return
                    }
                    #expect(position == expected, "query \(query)")
                }
            }
            await #expect(throws: MailServiceError.self) { _ = try await service.search(SearchRequest(query: "   ")) }
        }
    }
}

@Suite struct PaginationTests {
    private func bulk(count: Int) -> [IngestItem] {
        (1...count).map { (n: Int) -> IngestItem in
            // Ten distinct timestamps shared across all messages, so ties must break on the row.
            let body: String = String(repeating: "shared ", count: n % 5 + 1) + "words"
            let offset: Double = Double(n % 10)
            let received = Date(timeIntervalSince1970: 1_700_000_000 + offset)
            return Spec(
                rowID: Int64(n), mailbox: alphaInbox, messageID: "page\(n)@x", subject: "Page item \(n)",
                from: (nil, "page@example.com"), to: ["team@example.com"],
                body: body, received: received, read: n % 2 == 0
            ).item
        }
    }

    @Test(arguments: [SearchSort.newest, .oldest, .relevance])
    func cursorWalksEveryMessageOnceInTheSameOrderAsOnePage(sort: SearchSort) async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let service = makeService(store)
            _ = try await store.ingest(bulk(count: 53))

            let whole = try await service.search(SearchRequest(query: "shared", limit: 100, sort: sort))
            #expect(whole.items.count == 53 && whole.nextCursor == nil)

            var walked: [String] = []
            var cursor: String?
            var pages = 0
            repeat {
                let page = try await service.search(
                    SearchRequest(query: "shared", limit: 7, cursor: cursor, sort: sort))
                #expect(page.items.count <= 7)
                walked += page.items.map(\.id)
                cursor = page.nextCursor
                pages += 1
            } while cursor != nil
            #expect(pages == 8)
            #expect(walked == whole.items.map(\.id))
            #expect(Set(walked).count == 53)
        }
    }

    @Test func newestAndOldestAreExactReverses() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let service = makeService(store)
            _ = try await store.ingest(bulk(count: 25))
            let newest = try await service.search(SearchRequest(query: "shared", limit: 100, sort: .newest)).items
            let oldest = try await service.search(SearchRequest(query: "shared", limit: 100, sort: .oldest)).items
            #expect(newest.map(\.id) == oldest.map(\.id).reversed())
            #expect(zip(newest, newest.dropFirst()).allSatisfy { $0.dateReceived >= $1.dateReceived })
        }
    }

    @Test func relevanceRanksTheBetterMatchFirst() async throws {
        try await withDataset { _, service in
            let ranked = try await subjects(service, "meeting", sort: .relevance)
            #expect(ranked.first == "Weekly meeting notes")
            #expect(ranked.contains("Lunch plans"))
            // With no text term there is nothing to rank by: the order falls back to newest first.
            let byDate = try await subjects(service, "is:read", sort: .relevance)
            #expect(byDate == (try await subjects(service, "is:read", sort: .newest)))
        }
    }

    @Test func badCursorsAndLimitsAreRejected() async throws {
        try await withDataset { _, service in
            let first = try await service.search(SearchRequest(query: "is:read", limit: 1))
            let cursor = try #require(first.nextCursor)

            for bad in ["", "garbage", "e30", cursor + "x", String(cursor.dropLast(4))] {
                await #expect(throws: MailServiceError.self, "cursor \(bad)") {
                    _ = try await service.search(SearchRequest(query: "is:read", limit: 1, cursor: bad))
                }
            }
            await #expect(
                throws: MailServiceError.invalidArgument(
                    field: "cursor", reason: "cursor belongs to a different query or sort")
            ) {
                _ = try await service.search(SearchRequest(query: "is:unread", limit: 1, cursor: cursor))
            }
            await #expect(
                throws: MailServiceError.invalidArgument(
                    field: "cursor", reason: "cursor belongs to a different query or sort")
            ) {
                _ = try await service.search(SearchRequest(query: "is:read", limit: 1, cursor: cursor, sort: .oldest))
            }
            for limit in [0, -1, 101] {
                await #expect(
                    throws: MailServiceError.invalidArgument(field: "limit", reason: "must be between 1 and 100")
                ) {
                    _ = try await service.search(SearchRequest(query: "is:read", limit: limit))
                }
            }
        }
    }

    @Test func searchPageReportsFreshness() async throws {
        try await withTemporaryDirectory { dir in
            let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
            let store = try makeStore(in: dir, clock: clock)
            _ = try await store.ingest(dataset.map(\.item))
            let page = try await makeService(store).search(SearchRequest(query: "invoice"))
            #expect(page.indexAsOf == clock.now)
            #expect(!page.partial)
        }
    }
}

@Suite struct InjectionTests {
    private static let hostile = [
        "'); DROP TABLE messages; --",
        "\" OR 1=1 --",
        "x' OR '1'='1",
        "%",
        "_",
        "a\" OR \"b",
        "NEAR(invoice lunch) AND NOT meeting",
        "invoice OR lunch",
        "subject : invoice",
        "* OR *",
        "\\",
    ]

    @Test(arguments: hostile)
    func hostileValuesAreBoundNotInterpolated(value: String) async throws {
        try await withDataset { store, service in
            let before = try await service.status().indexedMessages
            let nodes: [QueryNode] = [
                .term(.freeText(value)), .term(.phrase(value)), .term(.from(value)), .term(.to(value)),
                .term(.cc(value)), .term(.subject(value)), .term(.inMailbox(value)), .term(.account(value)),
                .not(.term(.phrase(value))),
            ]
            let compiler = QueryCompiler(timeZone: utc)
            for node in nodes {
                let compiled = try compiler.compile(node)
                // The value never appears in the SQL text; it is only ever an argument.
                if value.count > 2 { #expect(!compiled.whereSQL.contains(value)) }
                #expect(compiled.whereSQL.filter { $0 == "?" }.count == compiled.arguments.count)
                let rows = try await store.pool.read { db in
                    try Int.fetchAll(
                        db, sql: "SELECT m.rid FROM messages m WHERE \(compiled.whereSQL)",
                        arguments: StatementArguments(compiled.arguments))
                }
                if case .not = node {
                    #expect(rows.count == before)  // nothing matched the phrase, so NOT matches every message
                } else {
                    #expect(rows.isEmpty, "\(String(reflecting: node)) matched \(rows.count)")
                }
            }
            // Wildcards and FTS operators are text: they do not widen a match.
            #expect(try await service.status().indexedMessages == before)
            try await store.pool.read { db in
                let tables = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master WHERE name = 'messages'")
                #expect(tables == 1)
            }
        }
    }

    @Test func embeddedNULIsNotATerminator() async throws {
        try await withDataset { store, _ in
            let compiler = QueryCompiler(timeZone: utc)
            for value in ["invoice\u{0}zzz", "\u{0}", "al\u{0}"] {
                for node in [
                    QueryNode.term(.from(value)), .term(.freeText(value)), .term(.subject(value)),
                    .term(.inMailbox(value)),
                ] {
                    let compiled = try compiler.compile(node)
                    let outcome: String
                    do {
                        let rows = try await store.pool.read { db in
                            try Int.fetchAll(
                                db, sql: "SELECT m.rid FROM messages m WHERE \(compiled.whereSQL)",
                                arguments: StatementArguments(compiled.arguments))
                        }
                        outcome = "\(rows.count) rows"
                    } catch {
                        outcome = "error \(error)"
                    }
                    #expect(
                        outcome == "0 rows",
                        "\(value.debugDescription) \(String(reflecting: node).debugDescription): \(outcome.debugDescription)"
                    )
                }
            }
        }
    }

    @Test func hostileQueryTextThroughTheParser() async throws {
        try await withDataset { store, service in
            let queries = [
                "\"'); DROP TABLE messages; --\"",
                "from:\"x' OR '1'='1\"",
                "subject:\"\\\" OR 1=1 --\"",
                "in:\"' OR 1=1 --\"",
                "account:\"'; DELETE FROM accounts; --\"",
                "\"invoice OR lunch\"",
                "to:\"%\"",
                "cc:\"_\"",
            ]
            for query in queries {
                let page = try await service.search(SearchRequest(query: query))
                #expect(page.items.isEmpty, "query \(query) matched \(page.items.map(\.subject.text))")
            }
            #expect(try await service.status().indexedMessages == 7)
            #expect(try await service.listAccounts().count == 2)
            try await store.pool.read { db in
                let accounts = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM accounts")
                #expect(accounts == 2)
            }
        }
    }

    @Test func idsAndMailboxIDsAreBoundInLookups() async throws {
        try await withDataset { _, service in
            await #expect(throws: MailServiceError.notFound(id: "x' OR '1'='1")) {
                _ = try await service.getMessage(id: "x' OR '1'='1", mailboxID: nil, format: .text)
            }
            await #expect(throws: MailServiceError.notFound(id: "' OR 1=1 --")) {
                _ = try await service.getThread(id: "' OR 1=1 --")
            }
            let mailboxes = try await service.listMailboxes(accountID: "' OR 1=1 --")
            let drafts = try await service.listDrafts(accountID: "' OR 1=1 --")
            #expect(mailboxes.isEmpty && drafts.isEmpty)
        }
    }
}
