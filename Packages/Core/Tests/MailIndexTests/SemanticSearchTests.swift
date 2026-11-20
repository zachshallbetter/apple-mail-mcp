import Foundation
import GRDB
import MailModel
import NaturalLanguage
import Testing

@testable import MailIndex

/// Messages are embedded the way the sync engine does it (pending, embed, store); the fake provider makes the
/// expected order and scores exact.
@Suite struct SemanticSearchTests {
    private func message(_ row: Int64, _ subject: String, mailbox: String = alphaInbox, daysAgo: Double = 1)
        -> IngestItem
    {
        Spec(
            rowID: row, mailbox: mailbox, messageID: "m\(row)@x", subject: subject,
            from: (name: nil, email: "ann@example.com"), to: ["me@example.com"], body: "",
            received: Date().addingTimeInterval(-daysAgo * 86_400)
        ).item
    }

    private func embedPending(_ store: MailIndexStore, with embedder: FakeEmbedder = FakeEmbedder(), limit: Int = 100)
        async throws -> Int
    {
        let pending = try await store.pendingEmbeddings(currentModels: await embedder.currentModelIDs(), limit: limit)
        var results: [EmbeddingResult] = []
        for item in pending {
            results.append(EmbeddingResult(rid: item.rid, embedding: await embedder.embed(item.text)))
        }
        try await store.storeEmbeddings(results)
        return results.count
    }

    private func service(_ store: MailIndexStore, _ embedder: FakeEmbedder? = FakeEmbedder()) -> MailIndexService {
        MailIndexService(store: store, timeZone: utc, embedder: embedder)
    }

    @Test func ranksByCosineSimilarity() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest([
                message(1, "Invoice payment overdue"),
                message(2, "Invoice attached"),
                message(3, "Holiday flight booked"),
                message(4, "Meeting agenda"),
            ])
            #expect(try await embedPending(store) == 4)

            let hits = try await service(store).semanticSearch(
                SemanticSearchRequest(query: "invoice payment", limit: 10))
            // Row 1 is the same direction as the query; row 2 shares one of two axes; rows 3 and 4 are orthogonal.
            #expect(hits.map(\.summary.subject.text).prefix(2) == ["Invoice payment overdue", "Invoice attached"])
            #expect(abs(hits[0].score - 1.0) < 1e-5)
            #expect(abs(hits[1].score - 0.5.squareRoot()) < 1e-5)
            #expect(hits.dropFirst(2).allSatisfy { abs($0.score) < 1e-6 })
            #expect(hits.count == 4)

            let top = try await service(store).semanticSearch(SemanticSearchRequest(query: "holiday", limit: 1))
            #expect(top.map(\.summary.subject.text) == ["Holiday flight booked"])
        }
    }

    @Test func accountFilterRestrictsResults() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest([
                message(1, "Invoice one", mailbox: alphaInbox), message(2, "Invoice two", mailbox: betaInbox),
            ])
            _ = try await embedPending(store)
            let hits = try await service(store).semanticSearch(
                SemanticSearchRequest(query: "invoice", limit: 10, accountID: accountB))
            #expect(hits.map(\.summary.subject.text) == ["Invoice two"])
            #expect(hits.first?.summary.accountID == accountB)
        }
    }

    @Test func vectorsFromAnotherModelAreIgnoredAndReembedded() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest([message(1, "Invoice payment")])
            _ = try await embedPending(store, with: FakeEmbedder(model: "fake-0"))
            #expect(try await service(store).semanticSearch(SemanticSearchRequest(query: "invoice")).isEmpty)

            // The old vector does not count as current, so the message is pending again.
            let pending = try await store.pendingEmbeddings(currentModels: ["fake-1"], limit: 10)
            #expect(pending.count == 1)
            #expect(try await embedPending(store) == 1)
            #expect(try await service(store).semanticSearch(SemanticSearchRequest(query: "invoice")).count == 1)
            #expect(try await store.embeddedCount() == 1)  // replaced, not added
            #expect(try await store.pendingEmbeddings(currentModels: ["fake-1"], limit: 10).isEmpty)
        }
    }

    @Test func textWithoutAVectorIsRecordedAndNotRetried() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest([message(1, "Lunch on Friday"), message(2, "Invoice")])
            #expect(try await embedPending(store) == 2)
            #expect(try await store.embeddedCount() == 1)
            #expect(try await embedPending(store) == 0)
        }
    }

    @Test func newestMessagesAreEmbeddedFirst() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest([
                message(1, "Old invoice", daysAgo: 30), message(2, "New invoice", daysAgo: 1),
                message(3, "Mid invoice", daysAgo: 10),
            ])
            let pending = try await store.pendingEmbeddings(currentModels: ["fake-1"], limit: 2)
            #expect(pending.map(\.rid) == [2, 3])
        }
    }

    @Test func vectorsAreStoredAtUnitLength() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest([message(1, "Invoice")])
            try await store.storeEmbeddings([
                EmbeddingResult(rid: 1, embedding: TextEmbedding(model: "fake-1", vector: [3, 4, 0]))
            ])
            let stored: [Float] = try await store.pool.read { db in
                let blob = try Data.fetchOne(db, sql: "SELECT vector FROM message_vectors WHERE rid = 1") ?? Data()
                return blob.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            }
            #expect(stored == [0.6, 0.8, 0])
        }
    }

    @Test func reingestAndDeletionKeepVectorsInStep() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest([message(1, "Invoice"), message(2, "Payment")])
            _ = try await embedPending(store)
            #expect(try await store.embeddedCount() == 2)

            _ = try await store.ingest([message(1, "Holiday")])  // same message, new subject
            #expect(try await store.embeddedCount() == 1)
            #expect(try await store.pendingEmbeddings(currentModels: ["fake-1"], limit: 10).map(\.text) == ["Holiday"])

            try await store.pool.write { try $0.execute(sql: "DELETE FROM messages WHERE rid = 2") }
            #expect(try await store.embeddedCount() == 0)
        }
    }

    @Test func refusesBadRequests() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let search = service(store)
            for request in [
                SemanticSearchRequest(query: "invoice", limit: 0), SemanticSearchRequest(query: "invoice", limit: 51),
                SemanticSearchRequest(query: "   "),
                SemanticSearchRequest(
                    query: String(repeating: "a", count: SemanticSearchRequest.maxQueryCharacters + 1)),
                SemanticSearchRequest(query: "lunch"),  // the fake makes no vector for it
            ] {
                await #expect(throws: MailServiceError.self) { _ = try await search.semanticSearch(request) }
            }
            await #expect(throws: MailServiceError.self) {
                _ = try await service(store, nil).semanticSearch(SemanticSearchRequest(query: "invoice"))
            }
        }
    }

    @Test func migrationV2AddsTheVectorTableToAV1Database() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir.appendingPathComponent("v1.sqlite").path
            let pool = try DatabasePool(path: path)
            let migrator = IndexSchema.migrator()
            try migrator.migrate(pool, upTo: "v1")
            #expect(try await pool.read { try $0.tableExists("message_vectors") } == false)
            _ = try MailIndexStore(path: path)
            #expect(try await pool.read { try $0.tableExists("message_vectors") })
        }
    }

    @Test func topScoresKeepsTheBestInOrder() {
        var top = TopScores(limit: 3)
        for rid in Int64(1)...100 { top.add(rid: rid, score: Float(rid % 10)) }
        let hits = top.finish()
        #expect(hits.map(\.score) == [9, 9, 9])
        #expect(hits.map(\.rid) == [99, 89, 79])  // ties go to the higher rid
    }
}

/// The real NaturalLanguage model, on hosts that have it.
@Suite struct NLSentenceEmbedderTests {
    static let available = NLEmbedding.currentSentenceEmbeddingRevision(for: .english) > 0

    @Test(.enabled(if: NLSentenceEmbedderTests.available))
    func ranksRelatedTextAboveUnrelatedText() async throws {
        try await withTemporaryDirectory { dir in
            let embedder = NLSentenceEmbedder()
            #expect(await embedder.currentModelIDs().contains { $0.hasPrefix("nl-sentence-en-") })
            let store = try makeStore(in: dir)
            _ = try await store.ingest([
                Spec(
                    rowID: 1, mailbox: alphaInbox, messageID: "a@x", subject: "Payment due for invoice 4412",
                    from: (name: nil, email: "ap@example.com"), to: ["me@example.com"], body: "", received: Date()
                ).item,
                Spec(
                    rowID: 2, mailbox: alphaInbox, messageID: "b@x", subject: "Lunch on Friday?",
                    from: (name: nil, email: "pal@example.com"), to: ["me@example.com"], body: "", received: Date()
                ).item,
            ])
            let pending = try await store.pendingEmbeddings(currentModels: await embedder.currentModelIDs(), limit: 10)
            var results: [EmbeddingResult] = []
            for item in pending {
                results.append(EmbeddingResult(rid: item.rid, embedding: await embedder.embed(item.text)))
            }
            try await store.storeEmbeddings(results)
            #expect(try await store.embeddedCount() == 2)

            let service = MailIndexService(store: store, timeZone: utc, embedder: embedder)
            let hits = try await service.semanticSearch(SemanticSearchRequest(query: "invoice for payment"))
            #expect(hits.first?.summary.subject.text == "Payment due for invoice 4412")
            #expect(hits.count == 2 && hits[0].score > hits[1].score)
            #expect(hits.allSatisfy { $0.score > -1.0001 && $0.score < 1.0001 })
        }
    }
}
