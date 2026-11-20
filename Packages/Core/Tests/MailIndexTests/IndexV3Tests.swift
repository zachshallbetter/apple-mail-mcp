import Foundation
import GRDB
import MailModel
import Testing

@testable import MailIndex

/// Decision 0019: list, unsubscribe, replied, forwarded and urgent fields; a change log kept by triggers.
@Suite struct IndexV3Tests {
    private func seq(_ store: MailIndexStore, _ id: String) async throws -> Int64 {
        try await store.pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT change_seq FROM messages WHERE id = ?", arguments: [id]) ?? -1
        }
    }

    private func id(_ store: MailIndexStore, header: String) async throws -> String {
        try await store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT id FROM messages WHERE message_id_header = ?", arguments: [header])
                ?? ""
        }
    }

    @Test func listAndUnsubscribeHeadersAreParsed() {
        #expect(MailIndexStore.listID(from: "Weekly News <News.Example.COM>") == "news.example.com")
        #expect(MailIndexStore.listID(from: "plain.list.example") == "plain.list.example")
        #expect(MailIndexStore.listID(from: "  ") == nil && MailIndexStore.listID(from: nil) == nil)
        typealias U = UnsubscribeKind
        #expect(U.from(header: "<mailto:u@x.test>", post: nil) == .mailto)
        #expect(U.from(header: "<https://x.test/u>, <mailto:u@x.test>", post: nil) == .http)
        #expect(U.from(header: "<https://x.test/u>", post: "List-Unsubscribe=One-Click") == .oneClick)
        #expect(U.from(header: "<mailto:u@x.test>", post: "List-Unsubscribe=One-Click") == .mailto)
        #expect(U.from(header: nil, post: nil) == .none && U.from(header: "<ftp://x>", post: nil) == .none)
    }

    @Test func newFieldsAreSearchable() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            var news = dataset[5]  // "Newsletter"
            news.extraHeaders = [
                "List-Id: Promo News <promo.example.com>", "List-Unsubscribe: <https://promo.example.com/u>",
                "List-Unsubscribe-Post: List-Unsubscribe=One-Click",
            ]
            var answered = dataset[0]
            answered.replied = true
            answered.urgent = true
            var passedOn = dataset[1]
            passedOn.forwarded = true
            _ = try await store.ingest([news.item, answered.item, passedOn.item, dataset[2].item])
            let service = makeService(store)
            #expect(try await subjects(service, "list:promo.example") == ["Newsletter"])
            #expect(try await subjects(service, "list:PROMO") == ["Newsletter"])
            #expect(try await subjects(service, "has:unsubscribe") == ["Newsletter"])
            #expect(try await subjects(service, "is:replied") == ["Quarterly invoice 0042"])
            #expect(try await subjects(service, "is:urgent") == ["Quarterly invoice 0042"])
            #expect(try await subjects(service, "is:forwarded") == ["Lunch plans"])
            #expect(try await subjects(service, "-has:unsubscribe is:replied") == ["Quarterly invoice 0042"])
        }
    }

    @Test func everyRealChangeAdvancesTheSequenceAndOnlyThose() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest([dataset[0].item, dataset[1].item])
            let invoice = try await id(store, header: "m1@x")
            let lunch = try await id(store, header: "m2@x")
            let first = try await seq(store, invoice)
            let second = try await seq(store, lunch)
            #expect(first > 0 && second > first)

            // The same message again, unchanged: no new sequence.
            _ = try await store.ingest([dataset[0].item])
            #expect(try await seq(store, invoice) == first)

            // A flag change from the source: a new sequence.
            let report = try await store.applySourceStates(
                [SourceFlagState(rowID: 1, read: true, flagged: true, flagColor: 1)], scope: .rowIDs([1]))
            #expect(report.updated == 1)
            let afterFlag = try await seq(store, invoice)
            #expect(afterFlag > second)

            // A second copy in another mailbox (a move or copy): a new sequence.
            var copy = dataset[0]
            copy.rowID = 99
            copy.mailbox = alphaAllMail
            _ = try await store.ingest([copy.item])
            #expect(try await seq(store, invoice) > afterFlag)

            // Removal: the row goes, and a removal with its account and a newer sequence takes its place.
            _ = try await store.applySourceStates([], scope: .rowIDs([2]))
            let removal = try await store.pool.read { db -> (account: String?, seq: Int64?) in
                let row = try Row.fetchOne(
                    db, sql: "SELECT account_id, seq FROM removals WHERE id = ?", arguments: [lunch])
                return (row?["account_id"], row?["seq"])
            }
            #expect(removal.account == accountA)
            #expect((removal.seq ?? 0) > afterFlag)
        }
    }

    /// An index built at v2, with rows in it, gains the v3 columns with defaults, keeps its search, and starts the
    /// source over so the new fields get filled.
    @Test func migratingFromV2KeepsSearchAndResetsTheSource() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir.appendingPathComponent("v2.sqlite").path
            let queue = try DatabaseQueue(path: path)
            try IndexSchema.migrator().migrate(queue, upTo: "v2")
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO accounts(id, name, kind) VALUES ('A', 'a.test', 'imap')")
                for (n, subject) in ["Quarterly invoice 0042", "Lunch plans", "Notes"].enumerated() {
                    // Only the v2 columns: the shape an index written before 0019 has.
                    try db.execute(
                        sql: """
                            INSERT INTO messages(id, account_id, subject, from_text, to_text, cc_text, addresses_text,
                                body_text, attachment_names, snippet, date_received, size, read, flagged, junk,
                                has_attachments, partial_content)
                            VALUES (?, 'A', ?, 'a@x.test', '', '', 'a@x.test', ?, '', '', ?, 10, 0, 0, 0, 0, 0)
                            """,
                        arguments: ["msg_v2_\(n)", subject, "body of \(subject)", 1_700_000_000 + n])
                }
                try db.execute(sql: "INSERT INTO sync_state(key, value) VALUES ('source_high_water_rowid', '8')")
            }
            try queue.close()
            let store = try MailIndexStore(path: path)
            let service = makeService(store)
            #expect(try await subjects(service, "invoice").contains("Quarterly invoice 0042"))
            #expect(try await store.syncCursor() == nil)
            let state = try await store.pool.read { db in
                (
                    try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = 'change_epoch'") ?? "",
                    try Int.fetchOne(
                        db, sql: "SELECT COUNT(*) FROM messages WHERE replied = 0 AND unsubscribe = 'none'")
                        ?? 0
                )
            }
            #expect(state.0.count == 16)
            #expect(state.1 == 3)
            // A flag update after the migration keeps the full-text index whole.
            try await store.pool.write { db in
                try db.execute(sql: "UPDATE messages SET flagged = 1, replied = 1 WHERE id = 'msg_v2_0'")
            }
            #expect(try await subjects(service, "invoice") == ["Quarterly invoice 0042"])
            #expect(try await subjects(service, "is:replied") == ["Quarterly invoice 0042"])
        }
    }

    @Test func listChangesFollowsAddsChangesAndRemovals() async throws {
        try await withTemporaryDirectory { dir in
            let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
            let store = try makeStore(in: dir, clock: clock)
            let service = makeService(store)
            let start = try await service.listChanges(ChangesRequest())
            #expect(start.changed.isEmpty && start.removed.isEmpty && !start.hasMore)

            _ = try await store.ingest([dataset[0].item, dataset[1].item, dataset[4].item])
            let lunch = try await id(store, header: "m2@x")
            let added = try await service.listChanges(ChangesRequest(cursor: start.cursor))
            #expect(
                added.changed.map(\.subject.text) == ["Quarterly invoice 0042", "Lunch plans", "Weekly meeting notes"])
            #expect(added.removed.isEmpty && !added.hasMore)
            #expect(try await service.listChanges(ChangesRequest(cursor: added.cursor)).changed.isEmpty)

            // Paging: one at a time, in order, then nothing.
            let first = try await service.listChanges(ChangesRequest(cursor: start.cursor, limit: 1))
            #expect(first.changed.map(\.subject.text) == ["Quarterly invoice 0042"] && first.hasMore)
            let second = try await service.listChanges(ChangesRequest(cursor: first.cursor, limit: 2))
            #expect(second.changed.map(\.subject.text) == ["Lunch plans", "Weekly meeting notes"] && !second.hasMore)

            _ = try await store.applySourceStates(
                [SourceFlagState(rowID: 1, read: true, flagged: true, flagColor: 1)], scope: .rowIDs([1]))
            _ = try await store.applySourceStates([], scope: .rowIDs([2]))
            let later = try await service.listChanges(ChangesRequest(cursor: added.cursor))
            #expect(later.changed.map(\.subject.text) == ["Quarterly invoice 0042"])
            #expect(later.removed == [lunch])

            // A cursor that isn't ours, or below the pruned removals, expires.
            for bad in [
                "junk", "c1.zz.1", "c1.0123456789abcdef.1", "c1.\(added.cursor.split(separator: ".")[1]).99999",
            ] {
                await #expect(throws: MailServiceError.cursorExpired) {
                    _ = try await service.listChanges(ChangesRequest(cursor: bad))
                }
            }
            clock.advance(by: 31 * 86_400)
            try await store.pruneRemovals()
            await #expect(throws: MailServiceError.cursorExpired) {
                _ = try await service.listChanges(ChangesRequest(cursor: added.cursor))
            }
            #expect(try await service.listChanges(ChangesRequest(cursor: later.cursor)).removed.isEmpty)
        }
    }

    @Test func listChangesHidesAccountsOutsideTheAllowlist() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let only = MailIndexService(store: store, timeZone: utc, accountAllowlist: [accountA])
            let start = try await only.listChanges(ChangesRequest())
            _ = try await store.ingest([dataset[0].item, dataset[4].item])  // account A, account B
            _ = try await store.applySourceStates([], scope: .rowIDs([5]))  // remove the account B message
            let page = try await only.listChanges(ChangesRequest(cursor: start.cursor))
            #expect(page.changed.map(\.accountID) == [accountA])
            #expect(page.removed.isEmpty)
        }
    }
}
