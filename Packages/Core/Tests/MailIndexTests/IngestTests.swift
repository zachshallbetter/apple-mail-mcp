import Foundation
import GRDB
import MailIdentity
import MailModel
import Testing

@testable import MailIndex

@Suite struct SchemaTests {
    @Test func migrationCreatesSchemaV1() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            try await store.pool.read { db in
                let names = try String.fetchAll(
                    db, sql: "SELECT name FROM sqlite_master WHERE type IN ('table', 'trigger') ORDER BY name")
                for expected in [
                    "accounts", "mailboxes", "messages", "addresses", "message_mailboxes", "attachments", "quarantine",
                    "sync_state", "message_fts", "message_trigram", "messages_ai", "messages_ad", "messages_au",
                ] {
                    #expect(names.contains(expected), "missing \(expected)")
                }
                let fts = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'message_fts'") ?? ""
                #expect(fts.contains("unicode61 remove_diacritics 2"))
                #expect(fts.contains("subject, addresses_text, body_text, attachment_names"))
                let trigram =
                    try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'message_trigram'") ?? ""
                #expect(trigram.contains("trigram"))
                #expect(try Bool.fetchOne(db, sql: "PRAGMA foreign_keys") == true)
            }
        }
    }

    @Test func reopeningIsIdempotent() async throws {
        try await withTemporaryDirectory { dir in
            let first = try makeStore(in: dir)
            _ = try await first.ingest([dataset[0].item])
            let second = try makeStore(in: dir)
            let status = try await makeService(second).status()
            #expect(status.indexedMessages == 1)
            let applied = try await second.pool.read { db in
                try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations")
            }
            #expect(applied == ["v1", "v2", "v3", "v4", "v5"])
        }
    }
}

@Suite struct IngestTests {
    @Test func rowsCarryCanonicalIdentityAndParsedContent() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let report = try await store.ingest([dataset[0].item])
            #expect(report.indexed == 1 && report.quarantined == 0)
            let service = makeService(store)

            let expectedID = try MessageID(accountID: accountA, messageIDHeader: "<m1@x>", fallbackHeaders: nil)
            let expectedMailbox = try MailboxID(accountID: accountA, mailboxURL: alphaInbox)
            let expectedThread = try ThreadID(accountID: accountA, rootMessageID: "<root1@x>")

            let detail = try await service.getMessage(id: expectedID.rawValue, mailboxID: nil, format: .text)
            #expect(detail.summary.id == expectedID.rawValue)
            #expect(detail.summary.threadID == expectedThread.rawValue)
            #expect(detail.summary.mailboxIDs == [expectedMailbox.rawValue])
            #expect(detail.summary.accountID == accountA)
            #expect(detail.summary.from == Address(name: "Alice Example", email: "alice@example.com"))
            #expect(detail.summary.to == [Address(name: nil, email: "bob@example.net")])
            #expect(detail.summary.subject.text == "Quarterly invoice 0042")
            #expect(detail.summary.hasAttachments)
            #expect(detail.summary.flags == MessageFlags(read: false, flagged: false, flagColor: nil, junk: false))
            #expect(detail.messageIDHeader == "m1@x")
            #expect(detail.body?.text.contains("résumé") == true)
            #expect(detail.body?.untrustedContent == true)
            #expect(detail.attachments.count == 1)
            #expect(detail.attachments.first?.filename?.text == "invoice-2026-0042.pdf")
            #expect(detail.attachments.first?.mimeType == "application/pdf")
            #expect(detail.summary.dateReceived == date("2024-03-10T12:00:00Z"))
        }
    }

    @Test func reingestIsIdempotentAndUpdatesInPlace() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let service = makeService(store)
            _ = try await store.ingest(dataset.map(\.item))
            let before = try await service.status().indexedMessages
            #expect(before == 7)  // #8 is a second copy of #2

            _ = try await store.ingest(dataset.map(\.item))
            #expect(try await service.status().indexedMessages == before)
            try await store.pool.write { db in
                #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_mailboxes") == 8)
                #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM addresses WHERE kind = 'cc'") == 1)
                #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attachments") == 1)
                // The text index stayed in step with the table through updates.
                #expect(
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_fts WHERE message_fts MATCH '\"invoice\"'")
                        == 2)
                try db.execute(sql: "INSERT INTO message_fts(message_fts) VALUES ('integrity-check')")
                try db.execute(sql: "INSERT INTO message_trigram(message_trigram) VALUES ('integrity-check')")
            }

            // A changed flag and body replace the old values and the old text leaves the index.
            var changed = dataset[0]
            changed.read = true
            changed.body = "Totally different words here."
            _ = try await store.ingest([changed.item])
            let page = try await service.search(SearchRequest(query: "is:unread invoice"))
            #expect(page.items.isEmpty)
            #expect(try await subjects(service, "different") == ["Quarterly invoice 0042"])
            #expect(try await subjects(service, "résumé").isEmpty)
            try await store.pool.write { db in
                try db.execute(sql: "INSERT INTO message_fts(message_fts) VALUES ('integrity-check')")
                try db.execute(sql: "INSERT INTO message_trigram(message_trigram) VALUES ('integrity-check')")
            }
        }
    }

    @Test func sameMessageInTwoMailboxesIsOneMessageWithTwoCopies() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let service = makeService(store)
            _ = try await store.ingest([dataset[1].item, dataset[7].item])
            let id = try MessageID(accountID: accountA, messageIDHeader: "m2@x", fallbackHeaders: nil).rawValue
            let inbox = try MailboxID(accountID: accountA, mailboxURL: alphaInbox).rawValue
            let allMail = try MailboxID(accountID: accountA, mailboxURL: alphaAllMail).rawValue

            let detail = try await service.getMessage(id: id, mailboxID: nil, format: .text)
            #expect(Set(detail.summary.mailboxIDs) == [inbox, allMail])
            #expect(try await service.getMessage(id: id, mailboxID: allMail, format: .text).summary.id == id)
            let other = try MailboxID(accountID: accountA, mailboxURL: alphaSent).rawValue
            await #expect(throws: MailServiceError.notFound(id: id)) {
                _ = try await service.getMessage(id: id, mailboxID: other, format: .text)
            }
            #expect(try await service.status().indexedMessages == 1)
        }
    }

    @Test func threadsGroupByRootAndOrderByDate() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let service = makeService(store)
            _ = try await store.ingest(dataset.map(\.item))
            let thread = try ThreadID(accountID: accountA, rootMessageID: "root2@x").rawValue
            let result = try await service.getThread(id: thread)
            #expect(result.messages.map(\.subject.text) == ["Lunch plans", "Re: Lunch plans"])
            #expect(result.messages.first?.mailboxIDs.count == 2)
            await #expect(throws: MailServiceError.notFound(id: "thr_nothing")) {
                _ = try await service.getThread(id: "thr_nothing")
            }
        }
    }

    @Test func hostileMessageContentIsStoredLiterally() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let service = makeService(store)
            var spec = dataset[0]
            spec.subject = "'); DROP TABLE messages; -- \"quoted\""
            spec.from = ("Robert'); DROP TABLE accounts;--", "bobby@tables.test")
            _ = try await store.ingest([spec.item])
            let page = try await service.search(SearchRequest(query: "from:bobby"))
            #expect(page.items.first?.subject.text == "'); DROP TABLE messages; -- \"quoted\"")
            #expect(page.items.first?.from?.name == "Robert'); DROP TABLE accounts;--")
            #expect(try await service.listAccounts().count == 1)
        }
    }

    @Test func corpusMessagesIndexWithoutQuarantineAndBodiesAreSearchable() async throws {
        let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MailParsingTests/Fixtures")
        let files = try FileManager.default.contentsOfDirectory(at: fixtures, includingPropertiesForKeys: nil)
        let sources = files.filter { !$0.lastPathComponent.hasSuffix(".expected.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(sources.count == 74)

        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let service = makeService(store)
            let mailbox = url("CORPUS-0000", "corpus.test", "INBOX")
            var items: [IngestItem] = []
            for (offset, file) in sources.enumerated() {
                let bytes = [UInt8](try Data(contentsOf: file))
                let payload: MessagePayload = file.pathExtension == "emlx" ? .emlx(bytes) : .rfc822(bytes)
                items.append(
                    IngestItem(
                        source: SourceMessage(
                            rowID: Int64(offset + 1), mailboxURL: mailbox, messageIDHeader: nil, subject: nil,
                            from: nil,
                            dateReceived: Date(timeIntervalSince1970: 1_700_000_000 + Double(offset))),
                        payload: payload))
            }
            let report = try await store.ingest(items)
            #expect(report.quarantined == 0, "quarantined: \(report.quarantinedKeys)")
            #expect(report.indexed == 74)

            // Each case's expected body text must be findable through the index.
            var checked = 0
            for file in sources {
                let name = file.deletingPathExtension().lastPathComponent
                let expectedURL = fixtures.appendingPathComponent(name + ".expected.json")
                guard
                    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: expectedURL))
                        as? [String: Any],
                    let parts = object["parts"] as? [[String: Any]],
                    let text = parts.first(where: { ($0["type"] as? String) == "text/plain" })?["text"] as? String,
                    let subject = object["subject"] as? String, !subject.isEmpty
                else { continue }
                let word = text.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
                    .map(String.init).filter { $0.count >= 4 }.max { $0.count < $1.count }
                guard let word else { continue }
                let found = try await subjects(service, word)
                #expect(found.contains(subject), "\(name): '\(word)' did not find '\(subject)'")
                checked += 1
            }
            #expect(checked >= 20, "only \(checked) corpus cases had checkable text")

            // Diacritics fold: the corpus case with "Ünïcödé" is found by "unicode".
            #expect(try await subjects(service, "unicode").contains("charset utf8-qp"))
        }
    }
}

@Suite struct QuarantineTests {
    private func hundred(corruptAt bad: Int) -> [IngestItem] {
        (1...100).map { n in
            var spec = Spec(
                rowID: Int64(n), mailbox: alphaInbox, messageID: "bulk\(n)@x", subject: "Bulk message \(n)",
                from: (nil, "bulk@example.com"), to: ["team@example.com"], body: "ordinary body number \(n)",
                received: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)))
            spec.size = 100
            var item = spec.item
            if n == bad { item.payload = .emlx([]) }
            return item
        }
    }

    @Test func oneCorruptMessageInOneHundredLeavesNinetyNineIndexedAndOneQuarantined() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let service = makeService(store)
            let report = try await store.ingest(hundred(corruptAt: 37))
            #expect(report.indexed == 99)
            #expect(report.quarantined == 1)
            #expect(report.quarantinedKeys == [quarantineKey(mailboxURL: alphaInbox, rowID: 37)])

            let status = try await service.status()
            #expect(status.indexedMessages == 99)
            #expect(status.quarantinedMessages == 1)

            let entries = try await store.quarantineEntries()
            #expect(entries.count == 1)
            #expect(entries.first?.reason == QuarantineReason.emptyInput)
            #expect(entries.first?.sourceRowID == 37)
            #expect(entries.first?.attempts == 1)

            let titles = try await subjects(service, "ordinary")
            #expect(titles.count == 99)
            #expect(!titles.contains("Bulk message 37"))
            // A quarantined mailbox makes results partial (decision 0005).
            #expect(try await service.search(SearchRequest(query: "ordinary")).partial)
        }
    }

    @Test func retryWithBackoffThenSuccessClearsTheEntry() async throws {
        try await withTemporaryDirectory { dir in
            let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
            let store = try makeStore(in: dir, clock: clock)
            let broken = hundred(corruptAt: 5)
            _ = try await store.ingest(broken)
            let first = try #require(try await store.quarantineEntries().first)
            #expect(first.nextRetryAt == clock.now.addingTimeInterval(60))
            #expect(try await store.quarantineEntries(dueAt: clock.now).isEmpty)
            #expect(try await store.quarantineEntries(dueAt: clock.now.addingTimeInterval(60)).count == 1)

            clock.advance(by: 100)
            _ = try await store.ingest([broken[4]])  // fails again
            let second = try #require(try await store.quarantineEntries().first)
            #expect(second.attempts == 2)
            #expect(second.firstFailedAt == first.firstFailedAt)
            #expect(second.nextRetryAt == clock.now.addingTimeInterval(120))

            let fixed = hundred(corruptAt: 0)[4]
            let report = try await store.ingest([fixed])
            #expect(report.indexed == 1 && report.quarantined == 0)
            #expect(try await store.quarantineEntries().isEmpty)
            #expect(try await makeService(store).status().indexedMessages == 100)
        }
    }

    @Test func eachTypedFailureHasItsOwnReason() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let good = dataset[0].item
            var badMailbox = dataset[1].item
            badMailbox.source.mailboxURL = "not a url"
            var noIdentity = dataset[2].item
            noIdentity.source.messageIDHeader = nil
            noIdentity.payload = .none
            var noAccount = dataset[3].item
            noAccount.source.mailboxURL = "imap://@host/INBOX"
            var metadataOnly = dataset[4].item
            metadataOnly.payload = .none  // has a Message-ID: indexed, flagged partial

            let report = try await store.ingest([good, badMailbox, noIdentity, noAccount, metadataOnly])
            #expect(report.indexed == 2)
            #expect(report.quarantined == 3)
            let reasons = try await store.quarantineEntries().map(\.reason).sorted()
            #expect(
                reasons
                    == [
                        QuarantineReason.invalidMailboxURL, QuarantineReason.invalidMailboxURL,
                        QuarantineReason.missingIdentity,
                    ]
            )
            let partial = try await store.pool.read {
                try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM messages WHERE partial_content = 1")
            }
            #expect(partial == 1)
        }
    }

    @Test func nomidMessagesGetStableIdentityFromHeaders() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            var spec = dataset[0]
            spec.messageID = nil
            spec.root = nil
            _ = try await store.ingest([spec.item])
            _ = try await store.ingest([spec.item])
            let service = makeService(store)
            #expect(try await service.status().indexedMessages == 1)
            let id = try #require(try await service.search(SearchRequest(query: "invoice")).items.first).id
            #expect(id.hasPrefix("msg_"))
            #expect(try await service.getMessage(id: id, mailboxID: nil, format: .text).messageIDHeader == nil)
        }
    }
}
