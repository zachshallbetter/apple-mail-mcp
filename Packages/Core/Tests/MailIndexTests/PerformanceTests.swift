import Foundation
import MailModel
import Testing

@testable import MailIndex

/// Deterministic generator so every run indexes the same corpus.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    return sorted[
        min(
            sorted.count - 1,
            Int((Double(sorted.count) * p).rounded(.up)) - 1 < 0 ? 0 : Int((Double(sorted.count) * p).rounded(.up)) - 1)
    ]
}

private func sysctlString(_ name: String) -> String {
    var size = 0
    sysctlbyname(name, nil, &size, nil, 0)
    var buffer = [CChar](repeating: 0, count: size)
    sysctlbyname(name, &buffer, &size, nil, 0)
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

/// Opt-in: `MAIL_INDEX_PERF=1`. `MAIL_INDEX_PERF_COUNT` overrides the corpus size (default 50,000).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MAIL_INDEX_PERF"] == "1"))
struct PerformanceSmokeTests {
    @Test func searchLatencyOnSyntheticCorpus() async throws {
        let count = Int(ProcessInfo.processInfo.environment["MAIL_INDEX_PERF_COUNT"] ?? "") ?? 50_000
        var rng = SplitMix64(state: 20_261_116)

        // Vocabulary: 3,000 pseudo-words with a skewed (Zipf-like) draw so some words are very common.
        let syllables = ["ka", "lo", "mi", "ne", "ru", "sa", "to", "vi", "xe", "zu", "ba", "di", "fo", "gu", "he"]
        let vocabulary: [String] = (0..<3_000).map { index in
            var n = index
            var word = ""
            repeat {
                word += syllables[n % syllables.count]
                n /= syllables.count
            } while n > 0
            return word + String(index % 7)
        }
        func word(_ rng: inout SplitMix64) -> String {
            let u = Double.random(in: 0..<1, using: &rng)
            return vocabulary[min(vocabulary.count - 1, Int(Double(vocabulary.count) * u * u * u))]
        }

        let senders = (0..<2_000).map { ("Person \(vocabulary[$0 % 300]) \($0)", "user\($0)@host\($0 % 40).test") }
        let mailboxes = (0..<12).map { n in
            url(
                ["PERF-A", "PERF-B", "PERF-C"][n % 3], "imap.perf\(n % 3).test",
                ["INBOX", "Sent", "Archive", "Work"][n % 4] + "\(n / 4)")
        }
        let start = 1_650_000_000.0
        let span = 3.0 * 365 * 86_400

        return try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let service = MailIndexService(store: store, timeZone: utc)

            // Ingest through the real path: RFC 5322 bytes, MIME parse, identity, rows, FTS.
            let ingestClock = ContinuousClock()
            let ingestStart = ingestClock.now
            var batch: [IngestItem] = []
            batch.reserveCapacity(500)
            for n in 1...count {
                let sender = senders[Int(rng.next() % UInt64(senders.count))]
                let subject = (0..<Int(4 + rng.next() % 5)).map { _ in word(&rng) }.joined(separator: " ")
                let body = (0..<Int(40 + rng.next() % 80)).map { _ in word(&rng) }.joined(separator: " ")
                let spec = Spec(
                    rowID: Int64(n), mailbox: mailboxes[Int(rng.next() % 12)], messageID: "perf\(n)@synthetic.test",
                    subject: subject, from: (sender.0, sender.1), to: ["team\(n % 50)@host.test"], body: body,
                    received: Date(timeIntervalSince1970: start + Double.random(in: 0..<span, using: &rng)),
                    read: rng.next() % 10 < 6, flagged: rng.next() % 20 == 0, size: Int(rng.next() % 200_000),
                    attachments: rng.next() % 20 == 0 ? ["report\(n).pdf"] : [])
                batch.append(spec.item)
                if batch.count == 500 || n == count {
                    let report = try await store.ingest(batch)
                    #expect(report.quarantined == 0)
                    batch.removeAll(keepingCapacity: true)
                }
            }
            let ingestSeconds =
                Double((ingestClock.now - ingestStart).components.seconds)
                + Double((ingestClock.now - ingestStart).components.attoseconds) / 1e18
            let status = try await service.status()
            #expect(status.indexedMessages == count)

            let dbBytes =
                try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("index.sqlite").path)[.size]
                as? Int ?? 0

            // Query mix. Each case runs `rounds` times with different words after a warm-up.
            func common(_ i: Int) -> String { vocabulary[i % 5] }  // among the most frequent words
            func rare(_ i: Int) -> String { vocabulary[2_000 + (i * 37) % 900] }
            func mid(_ i: Int) -> String { vocabulary[100 + (i * 13) % 400] }
            let cases: [(name: String, sort: SearchSort, query: (Int) -> String)] = [
                ("word common newest", .newest, { common($0) }),
                ("word rare newest", .newest, { rare($0) }),
                ("word mid newest", .newest, { mid($0) }),
                ("two words AND", .newest, { "\(mid($0)) \(mid($0 + 1))" }),
                ("word OR word", .newest, { "\(rare($0)) OR \(rare($0 + 1))" }),
                ("word -word", .newest, { "\(common($0)) -\(mid($0))" }),
                ("phrase", .newest, { "\"\(mid($0)) \(mid($0 + 1))\"" }),
                ("subject: word", .newest, { "subject:\(mid($0))" }),
                ("from: substring (trigram)", .newest, { "from:host\($0 % 40).test" }),
                ("from: 2 chars (scan)", .newest, { _ in "from:us" }),
                ("is:unread newest", .newest, { _ in "is:unread" }),
                ("in: mailbox + word", .newest, { "in:INBOX0 \(mid($0))" }),
                (
                    "account: + date range + word", .newest,
                    { "account:imap.perf1.test after:2023-01-01 before:2024-01-01 \(mid($0))" }
                ),
                ("has:attachment + word", .newest, { "has:attachment \(common($0))" }),
                ("word common relevance", .relevance, { common($0) }),
                ("word rare relevance", .relevance, { rare($0) }),
                ("two words relevance", .relevance, { "\(mid($0)) \(mid($0 + 1))" }),
            ]
            let only = ProcessInfo.processInfo.environment["MAIL_INDEX_PERF_ONLY"]
            let rounds = 60
            var allSamples: [Double] = []
            var lines: [String] = []
            for testCase in cases where only.map({ testCase.name.contains($0) }) ?? true {
                for i in 0..<5 {
                    _ = try await service.search(
                        SearchRequest(query: testCase.query(i + 1000), limit: 25, sort: testCase.sort))
                }
                var samples: [Double] = []
                var hits = 0
                for i in 0..<rounds {
                    let request = SearchRequest(query: testCase.query(i), limit: 25, sort: testCase.sort)
                    let clock = ContinuousClock()
                    let began = clock.now
                    let page = try await service.search(request)
                    let elapsed = clock.now - began
                    samples.append(
                        Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
                    hits += page.items.isEmpty ? 0 : 1
                }
                samples.sort()
                allSamples += samples
                lines.append(
                    String(
                        format: "  %-34@ p50 %8.2f ms  p95 %8.2f ms  max %8.2f ms  (%d/%d non-empty)",
                        testCase.name as NSString, percentile(samples, 0.5), percentile(samples, 0.95),
                        samples.last ?? 0, hits, rounds))
            }

            // Second page, get_message and get_thread.
            var pageTwo: [Double] = []
            for i in 0..<rounds {
                let query = common(i)
                let first = try await service.search(SearchRequest(query: query, limit: 25))
                guard let cursor = first.nextCursor else { continue }
                let clock = ContinuousClock()
                let began = clock.now
                _ = try await service.search(SearchRequest(query: query, limit: 25, cursor: cursor))
                let elapsed = clock.now - began
                pageTwo.append(
                    Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
            }
            pageTwo.sort()
            var getSamples: [Double] = []
            let sample = try await service.search(SearchRequest(query: "is:read", limit: 100)).items
            for item in sample {
                let clock = ContinuousClock()
                let began = clock.now
                _ = try await service.getMessage(id: item.id, mailboxID: nil, format: .text)
                let elapsed = clock.now - began
                getSamples.append(
                    Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
            }
            getSamples.sort()
            allSamples.sort()

            let machine =
                "\(sysctlString("machdep.cpu.brand_string")), \(Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824) GiB RAM"
            #if DEBUG
                let build = "debug"
            #else
                let build = "release"
            #endif
            print("PERF machine: \(machine); build: \(build)")
            print(
                String(
                    format: "PERF corpus: %d synthetic messages, index file %.1f MiB", count,
                    Double(dbBytes) / 1_048_576))
            print(
                String(
                    format: "PERF ingest (RFC 5322 parse + rows + FTS, batches of 500): %.1f s = %.0f messages/s",
                    ingestSeconds, Double(count) / ingestSeconds))
            for line in lines { print("PERF" + line) }
            print(
                String(
                    format: "PERF  %-34@ p50 %8.2f ms  p95 %8.2f ms", "search page 2 (cursor)" as NSString,
                    percentile(pageTwo, 0.5), percentile(pageTwo, 0.95)))
            print(
                String(
                    format: "PERF  %-34@ p50 %8.2f ms  p95 %8.2f ms  (%d messages)", "get_message" as NSString,
                    percentile(getSamples, 0.5), percentile(getSamples, 0.95), getSamples.count))
            print(
                String(
                    format: "PERF  %-34@ p50 %8.2f ms  p95 %8.2f ms  (%d queries)", "ALL search queries" as NSString,
                    percentile(allSamples, 0.5), percentile(allSamples, 0.95), allSamples.count))
            #expect(!allSamples.isEmpty)
        }
    }

    /// Query latency of `semanticSearch` over random unit vectors of NL sentence-embedding size (512).
    /// `MAIL_INDEX_PERF_VECTORS` overrides the count (default 20,000). Embedding time is not included: a fake
    /// provider returns the query vector, so this measures the scan, top-k and row fetch.
    @Test func semanticSearchLatencyOnSyntheticVectors() async throws {
        let count = Int(ProcessInfo.processInfo.environment["MAIL_INDEX_PERF_VECTORS"] ?? "") ?? 20_000
        let dimension = 512
        var rng = SplitMix64(state: 20_261_117)
        func randomVector() -> [Float] {
            (0..<dimension).map { _ in Float(Double.random(in: -1...1, using: &rng)) }
        }

        struct QueryEmbedder: EmbeddingProvider {
            let vector: [Float]
            func currentModelIDs() async -> Set<String> { ["perf-1"] }
            func embed(_ text: String) async -> TextEmbedding? { TextEmbedding(model: "perf-1", vector: vector) }
        }

        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            try await store.pool.write { db in
                try db.execute(sql: "INSERT INTO accounts(id, name, kind) VALUES ('perf', 'Perf', 'imap')")
                for n in 1...count {
                    try db.execute(
                        sql: """
                            INSERT INTO messages(
                                id, account_id, subject, from_text, to_text, cc_text, addresses_text, body_text,
                                attachment_names, snippet, date_received, size, read, flagged, junk, has_attachments,
                                partial_content)
                            VALUES (?, 'perf', ?, '', '', '', '', '', '', '', ?, 0, 1, 0, 0, 0, 0)
                            """, arguments: ["msg_perf_\(n)", "subject \(n)", 1_700_000_000 + n])
                }
            }
            var batch: [EmbeddingResult] = []
            for n in 1...count {
                batch.append(
                    EmbeddingResult(rid: Int64(n), embedding: TextEmbedding(model: "perf-1", vector: randomVector())))
                if batch.count == 1_000 || n == count {
                    try await store.storeEmbeddings(batch)
                    batch.removeAll(keepingCapacity: true)
                }
            }
            #expect(try await store.embeddedCount() == count)

            var samples: [Double] = []
            let clock = ContinuousClock()
            for round in 0..<60 {
                let service = MailIndexService(
                    store: store, timeZone: utc, embedder: QueryEmbedder(vector: randomVector()))
                let start = clock.now
                let hits = try await service.semanticSearch(SemanticSearchRequest(query: "q\(round)", limit: 10))
                let elapsed = clock.now - start
                #expect(hits.count == 10)
                if round >= 10 {  // the first rounds warm the page cache
                    samples.append(
                        Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15)
                }
            }
            samples.sort()
            #if DEBUG
                let build = "debug"
            #else
                let build = "release"
            #endif
            print(
                "PERF machine: \(sysctlString("machdep.cpu.brand_string")), \(ProcessInfo.processInfo.processorCount) cores, "
                    + "\(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) GiB; build: \(build)")
            print(
                String(
                    format:
                        "PERF semantic_search %d vectors x %d dims, limit 10: p50 %.1f ms  p95 %.1f ms  max %.1f ms (%d queries)",
                    count, dimension, percentile(samples, 0.5), percentile(samples, 0.95), samples.last ?? 0,
                    samples.count))
        }
    }
}
