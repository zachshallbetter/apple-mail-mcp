import Foundation
import GRDB
import MailModel
import Testing

@testable import MailIndex

/// Decision 0024: Mail's categories in the index and search, triage signals, and subscriptions.
@Suite struct TriageIndexTests {
    @Test func categoryCodesMapOnlyForCheckedModelVersions() {
        #expect(SourceCategory.from(code: 0, version: 3) == .known(.primary))
        #expect(SourceCategory.from(code: 1, version: 2) == .known(.transactions))
        #expect(SourceCategory.from(code: 2, version: 3) == .known(.updates))
        #expect(SourceCategory.from(code: 3, version: 3) == .known(.promotions))
        #expect(SourceCategory.from(code: 4, version: 3) == .unrecognized)
        #expect(SourceCategory.from(code: 0, version: 4) == .unrecognized)
        #expect(SourceCategory.from(code: 0, version: nil) == .unrecognized)
        #expect(SourceCategory.from(code: nil, version: 3) == SourceCategory.none)
        #expect(SourceCategory.important(1, version: 3))
        #expect(!SourceCategory.important(1, version: 9))
        #expect(!SourceCategory.important(0, version: 3))
    }

    @Test func adapterReadsCategoriesFromTheEnvelopeIndex() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir.appendingPathComponent("Envelope Index").path
            try makeEnvelopeIndex(at: path)
            let fingerprint = try await EnvelopeIndexAdapter(path: path, supportedFingerprints: []).schemaStatus()
                .fingerprint
            let adapter = EnvelopeIndexAdapter(path: path, supportedFingerprints: [fingerprint])
            let messages = try await adapter.messages(afterRowID: 0, limit: 100)
            let byRow = Dictionary(uniqueKeysWithValues: messages.map { ($0.rowID, $0) })
            #expect(byRow[10]?.category == .known(.primary) && byRow[10]?.mailImportant == false)
            #expect(byRow[11]?.category == .known(.updates) && byRow[11]?.mailImportant == true)
            #expect(byRow[12]?.category == .unrecognized && byRow[12]?.mailImportant == false)
            #expect(byRow[13]?.category == SourceCategory.none)
            let states = try await adapter.flagStates(afterRowID: 0, limit: 100)
            #expect(states.first { $0.rowID == 11 }?.category == .known(.updates))
            #expect(states.first { $0.rowID == 11 }?.mailImportant == true)
        }
    }

    private func spec(
        _ row: Int64, _ mailbox: String, from: String, to: [String], root: String, hoursAgo: Double,
        read: Bool = false, category: SourceCategory = .none, important: Bool = false, headers: [String] = [],
        replied: Bool = false
    ) -> IngestItem {
        var s = Spec(
            rowID: row, mailbox: mailbox, messageID: "m\(row)@x", subject: "Subject \(row)", from: (nil, from),
            to: to, body: "body", received: Date().addingTimeInterval(-hoursAgo * 3_600), read: read, root: root)
        s.category = category
        s.mailImportant = important
        s.extraHeaders = headers
        s.replied = replied
        return s.item
    }

    private let list = ["List-Id: News <news.example.com>", "List-Unsubscribe: <https://example.com/u>"]

    /// Ann: the user wrote to her; her newest message is unanswered. Bob: never written to, Primary. News: a list.
    /// Shop: unsubscribe header only. Me: a message from the user's own address in the Inbox.
    private func seeded(_ dir: URL) async throws -> MailIndexStore {
        let store = try makeStore(in: dir)
        _ = try await store.ingest([
            spec(1, alphaSent, from: "me@alpha.test", to: ["ann@example.com"], root: "t1", hoursAgo: 30, read: true),
            spec(
                2, alphaInbox, from: "ann@example.com", to: ["me@alpha.test"], root: "t1", hoursAgo: 5,
                category: .known(.primary)),
            spec(
                3, alphaInbox, from: "bob@example.com", to: ["me@alpha.test"], root: "t2", hoursAgo: 4,
                category: .known(.primary)),
            spec(
                4, alphaInbox, from: "news@example.com", to: ["me@alpha.test"], root: "t3", hoursAgo: 3,
                category: .known(.updates), headers: list),
            spec(
                5, alphaInbox, from: "news@example.com", to: ["me@alpha.test"], root: "t4", hoursAgo: 200,
                read: true, category: .known(.updates), headers: list),
            spec(
                6, alphaInbox, from: "shop@example.com", to: ["me@alpha.test"], root: "t5", hoursAgo: 2,
                category: .known(.promotions), headers: ["List-Unsubscribe: <mailto:u@example.com>"]),
            spec(
                7, alphaInbox, from: "me@alpha.test", to: ["me@alpha.test"], root: "t6", hoursAgo: 1,
                category: .unrecognized),
            spec(
                8, alphaInbox, from: "bill@example.com", to: ["me@alpha.test"], root: "t7", hoursAgo: 1.5,
                read: true, category: .known(.transactions), important: true),
        ])
        return store
    }

    @Test func searchSummariesAndStatusCarryCategories() async throws {
        try await withTemporaryDirectory { dir in
            let service = makeService(try await seeded(dir))
            #expect(try await subjects(service, "category:primary") == ["Subject 3", "Subject 2"])
            #expect(try await subjects(service, "category:Promotions") == ["Subject 6"])
            #expect(try await subjects(service, "is:important") == ["Subject 8"])
            await #expect(throws: MailServiceError.self) { _ = try await subjects(service, "category:social") }
            let page = try await service.search(SearchRequest(query: "category:transactions", limit: 10))
            #expect(page.items.first?.category == .transactions && page.items.first?.mailImportant == true)
            let unrecognized = try await service.search(SearchRequest(query: "subject:\"Subject 7\"", limit: 10))
            #expect(unrecognized.items.first?.category == nil)
            #expect(try await service.status().unrecognizedCategories == 1)
        }
    }

    @Test func aCategoryArrivingLaterUpdatesTheIndexAndTheChangeLog() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest([
                spec(1, alphaInbox, from: "ann@example.com", to: ["me@alpha.test"], root: "t1", hoursAgo: 1)
            ])
            let service = makeService(store)
            let cursor = try await service.listChanges(ChangesRequest()).cursor
            let report = try await store.applySourceStates(
                [SourceFlagState(rowID: 1, read: false, flagged: false, flagColor: nil, category: .known(.updates))],
                scope: .rowIDs([1]))
            #expect(report.updated == 1)
            #expect(try await subjects(service, "category:updates") == ["Subject 1"])
            let changes = try await service.listChanges(ChangesRequest(cursor: cursor))
            #expect(changes.changed.map(\.category) == [.updates])
            let again = try await store.applySourceStates(
                [SourceFlagState(rowID: 1, read: false, flagged: false, flagColor: nil, category: .known(.updates))],
                scope: .rowIDs([1]))
            #expect(again.updated == 0)
        }
    }

    @Test func triageCandidatesCarryTheSignals() async throws {
        try await withTemporaryDirectory { dir in
            let resolver = MailResolver(store: try await seeded(dir))
            let found = try await resolver.triageCandidates(
                accountID: nil, since: Date().addingTimeInterval(-48 * 3_600), includeRead: false, limit: 50,
                allowedAccounts: nil)
            #expect(!found.truncated)
            let bySubject = Dictionary(uniqueKeysWithValues: found.candidates.map { ($0.summary.subject.text, $0) })
            // Unread, in the Inbox, within the window: not the sent message, the old list mail or the read bill.
            #expect(
                found.candidates.map(\.summary.subject.text) == [
                    "Subject 7", "Subject 6", "Subject 4", "Subject 3", "Subject 2",
                ])
            #expect(bySubject["Subject 2"]?.wroteToSender == true)
            #expect(bySubject["Subject 2"]?.newestInThread == true)
            #expect(bySubject["Subject 3"]?.wroteToSender == false)
            #expect(bySubject["Subject 4"]?.listID == "news.example.com")
            #expect(bySubject["Subject 4"]?.unsubscribe == .http)
            #expect(bySubject["Subject 6"]?.unsubscribe == .mailto && bySubject["Subject 6"]?.isBulk == true)
            // The user's own address is never "someone the user wrote to".
            #expect(bySubject["Subject 7"]?.wroteToSender == false)

            let withRead = try await resolver.triageCandidates(
                accountID: nil, since: Date().addingTimeInterval(-48 * 3_600), includeRead: true, limit: 2,
                allowedAccounts: nil)
            #expect(withRead.candidates.map(\.summary.subject.text) == ["Subject 7", "Subject 8"])
            #expect(withRead.truncated)

            let none = try await resolver.triageCandidates(
                accountID: nil, since: Date().addingTimeInterval(-48 * 3_600), includeRead: true, limit: 50,
                allowedAccounts: [])
            #expect(none.candidates.isEmpty)
        }
    }

    @Test func subscriptionsGroupByListThenSender() async throws {
        try await withTemporaryDirectory { dir in
            let service = makeService(try await seeded(dir))
            let found = try await service.listSubscriptions(SubscriptionsRequest(days: 30))
            #expect(found.count == 2)
            #expect(found[0].listID == "news.example.com" && found[0].messages == 2 && found[0].unread == 1)
            #expect(found[0].unsubscribe == .http && found[0].category == .updates && !found[0].everReplied)
            #expect(found[1].listID == nil && found[1].sender == "shop@example.com")
            #expect(found[1].unsubscribe == .mailto && found[1].category == .promotions)
            let recent = try await service.listSubscriptions(SubscriptionsRequest(days: 1))
            #expect(recent.map(\.messages) == [1, 1])
            await #expect(throws: MailServiceError.self) {
                _ = try await service.listSubscriptions(SubscriptionsRequest(days: 0))
            }
        }
    }
}
