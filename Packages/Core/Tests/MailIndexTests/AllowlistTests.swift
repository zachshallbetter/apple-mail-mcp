import Foundation
import MailIdentity
import MailModel
import Testing

@testable import MailIndex

/// The account allowlist applies to every read (PRD §6): an ID of a non-allowed account behaves exactly like an
/// unknown ID, and no list, search or scan returns it.
@Suite struct AllowlistTests {
    private func spec(
        _ row: Int64, _ mailbox: String, _ subject: String, root: String? = nil, daysAgo: Double = 5,
        attachments: [String] = []
    ) -> IngestItem {
        Spec(
            rowID: row, mailbox: mailbox, messageID: "al\(row)@x", subject: subject,
            from: (name: nil, email: "me@example.com"), to: ["you@example.com"], body: "budget \(subject)",
            received: Date().addingTimeInterval(-daysAgo * 86_400), attachments: attachments, root: root
        ).item
    }

    /// Account A: row 1 inbox, 2 sent, 3 drafts. Account B: rows 11 to 13 likewise, 11 with an attachment.
    private func seed(_ store: MailIndexStore) async throws {
        _ = try await store.ingest([
            spec(1, alphaInbox, "Invoice alpha", root: "ra@x"),
            spec(2, alphaSent, "Waiting alpha", root: "wa@x"),
            spec(3, alphaDrafts, "Draft alpha"),
            spec(11, betaInbox, "Invoice beta", root: "rb@x", attachments: ["secret.pdf"]),
            spec(12, url(accountB, "imap.beta.test", "Sent%20Messages"), "Waiting beta", root: "wb@x"),
            spec(13, url(accountB, "imap.beta.test", "Drafts"), "Draft beta"),
        ])
    }

    private func make(
        _ dir: URL, allow: Set<String>?, embedder: (any EmbeddingProvider)? = nil,
        summarizer: (any ThreadSummarizer)? = nil, file: MessageFileReader? = nil
    ) async throws -> (MailIndexService, MailIndexStore) {
        let store = try makeStore(in: dir)
        try await seed(store)
        return (
            MailIndexService(
                store: store, timeZone: utc, messageFile: file, attachmentFolder: nil, embedder: embedder,
                summarizer: summarizer, accountAllowlist: allow), store
        )
    }

    private func id(_ account: String, _ header: String) -> String {
        (try? MessageID(accountID: account, messageIDHeader: header, fallbackHeaders: nil).rawValue) ?? "invalid"
    }

    @Test func accountsAndMailboxesAreFiltered() async throws {
        try await withTemporaryDirectory { dir in
            let (service, _) = try await make(dir, allow: [accountA])
            #expect(try await service.listAccounts().map(\.id) == [accountA])
            let mailboxes = try await service.listMailboxes(accountID: nil)
            #expect(!mailboxes.isEmpty && mailboxes.allSatisfy { $0.accountID == accountA })
            #expect(try await service.listMailboxes(accountID: accountB).isEmpty)
            #expect(try await service.listMailboxes(accountID: accountA).count == mailboxes.count)
        }
    }

    @Test func searchNeverReturnsAForeignMessageWhateverTheQuery() async throws {
        try await withTemporaryDirectory { dir in
            let (service, _) = try await make(dir, allow: [accountA])
            for query in [
                "budget", "subject:beta", "account:\(accountB)", "-subject:alpha", "has:attachment", "beta OR alpha",
            ] {
                for sort in [SearchSort.newest, .oldest, .relevance] {
                    let titles = try await subjects(service, query, sort: sort)
                    #expect(!titles.contains { $0.contains("beta") }, "\(query) \(sort): \(titles)")
                }
            }
            #expect(Set(try await subjects(service, "budget")) == ["Invoice alpha", "Waiting alpha", "Draft alpha"])
            // Paging with a cursor stays inside the allowlist too.
            let first = try await service.search(SearchRequest(query: "budget", limit: 2))
            let second = try await service.search(SearchRequest(query: "budget", limit: 2, cursor: first.nextCursor))
            #expect((first.items + second.items).allSatisfy { $0.accountID == accountA } && second.items.count == 1)
        }
    }

    @Test func anEmptyAllowlistSeesNothingAndNilSeesEverything() async throws {
        try await withTemporaryDirectory { dir in
            let (none, _) = try await make(dir, allow: [])
            #expect(try await none.listAccounts().isEmpty)
            #expect(try await subjects(none, "budget").isEmpty)
            #expect(try await none.listDrafts(accountID: nil).isEmpty)
        }
        try await withTemporaryDirectory { dir in
            let (all, _) = try await make(dir, allow: nil)
            #expect(try await all.listAccounts().count == 2)
            #expect(try await subjects(all, "budget").count == 6)
        }
    }

    @Test func foreignIDsAreNotFoundExactlyLikeUnknownOnes() async throws {
        try await withTemporaryDirectory { dir in
            let (service, _) = try await make(dir, allow: [accountA])
            let foreign = id(accountB, "al11@x")
            let own = id(accountA, "al1@x")
            _ = try await service.getMessage(id: own, mailboxID: nil, format: .text)
            for format in [MessageFormat.text, .rawHeaders, .source] {
                await #expect(throws: MailServiceError.notFound(id: foreign), "\(format)") {
                    _ = try await service.getMessage(id: foreign, mailboxID: nil, format: format)
                }
            }
            await #expect(throws: MailServiceError.notFound(id: foreign)) {
                _ = try await service.getMessages(ids: [own, foreign])
            }
            await #expect(throws: MailServiceError.notFound(id: foreign)) {
                _ = try await service.getThread(id: foreign)
            }
            await #expect(throws: MailServiceError.notFound(id: foreign)) {
                _ = try await service.getAttachment(messageID: foreign, index: 0, mode: .text)
            }
            _ = try await service.getThread(id: own)
        }
    }

    @Test func aForeignThreadIDIsNotFoundToo() async throws {
        try await withTemporaryDirectory { dir in
            let (all, store) = try await make(dir, allow: nil)
            let thread = try #require(
                try await all.search(SearchRequest(query: "subject:beta")).items.first {
                    $0.subject.text == "Invoice beta"
                }?
                .threadID)
            let service = MailIndexService(store: store, timeZone: utc, accountAllowlist: [accountA])
            await #expect(throws: MailServiceError.notFound(id: thread)) { _ = try await service.getThread(id: thread) }
        }
    }

    @Test func draftsAndAwaitingReplyAreScoped() async throws {
        try await withTemporaryDirectory { dir in
            let (service, _) = try await make(dir, allow: [accountA])
            #expect(try await service.listDrafts(accountID: nil).map(\.subject.text) == ["Draft alpha"])
            #expect(try await service.listDrafts(accountID: accountB).isEmpty)
            let waiting = try await service.findAwaitingReply(AwaitingReplyRequest(days: 3, withinDays: 30))
            #expect(waiting.map(\.subject.text) == ["Waiting alpha"])
            #expect(
                try await service.findAwaitingReply(AwaitingReplyRequest(days: 3, withinDays: 30, accountID: accountB))
                    .isEmpty)
        }
    }

    @Test func semanticSearchIsScoped() async throws {
        try await withTemporaryDirectory { dir in
            let embedder = FakeEmbedder()
            let store = try makeStore(in: dir)
            _ = try await store.ingest([
                Spec(
                    rowID: 1, mailbox: alphaInbox, messageID: "s1@x", subject: "Invoice one",
                    from: (name: nil, email: "a@x.test"), to: ["me@x.test"], body: "", received: Date()
                ).item,
                Spec(
                    rowID: 2, mailbox: betaInbox, messageID: "s2@x", subject: "Invoice two",
                    from: (name: nil, email: "a@x.test"), to: ["me@x.test"], body: "", received: Date()
                ).item,
            ])
            let pending = try await store.pendingEmbeddings(currentModels: await embedder.currentModelIDs(), limit: 10)
            var results: [EmbeddingResult] = []
            for item in pending {
                results.append(EmbeddingResult(rid: item.rid, embedding: await embedder.embed(item.text)))
            }
            try await store.storeEmbeddings(results)

            let all = MailIndexService(store: store, timeZone: utc, embedder: embedder)
            #expect(try await all.semanticSearch(SemanticSearchRequest(query: "invoice")).count == 2)
            let scoped = MailIndexService(store: store, timeZone: utc, embedder: embedder, accountAllowlist: [accountA])
            let hits = try await scoped.semanticSearch(SemanticSearchRequest(query: "invoice"))
            #expect(hits.map(\.summary.subject.text) == ["Invoice one"])
            let foreign = try await scoped.semanticSearch(SemanticSearchRequest(query: "invoice", accountID: accountB))
            #expect(foreign.isEmpty)
        }
    }

    @Test func threadSummariesAreScoped() async throws {
        try await withTemporaryDirectory { dir in
            let fake = FakeSummarizer()
            let (service, _) = try await make(dir, allow: [accountA], summarizer: fake)
            let foreign = id(accountB, "al11@x")
            await #expect(throws: MailServiceError.notFound(id: foreign)) {
                _ = try await service.getThreadSummary(id: foreign)
            }
            #expect(await fake.transcripts.isEmpty, "a foreign thread never reaches the model")
            _ = try await service.getThreadSummary(id: id(accountA, "al1@x"))
            #expect(await fake.transcripts.count == 1)
        }
    }
}
