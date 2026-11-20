import Accelerate
import Foundation
import GRDB
import MailModel

/// Marker model id for a message whose text yields no vector; such a message is not embedded again.
let unembeddableModel = "none"

/// A message that still needs a vector: its row id and the text to embed.
public struct PendingEmbedding: Sendable, Hashable {
    public var rid: Int64
    public var text: String
}

/// A vector to store for a message. A nil `embedding` records that none can be made.
public struct EmbeddingResult: Sendable, Hashable {
    public var rid: Int64
    public var embedding: TextEmbedding?

    public init(rid: Int64, embedding: TextEmbedding?) {
        self.rid = rid
        self.embedding = embedding
    }
}

extension MailIndexStore {
    /// Up to `limit` messages, newest first, with no vector from a model in `currentModels` (none stored, or from
    /// an older model). Messages recorded as unembeddable are not returned.
    public func pendingEmbeddings(currentModels: Set<String>, limit: Int) async throws(MailServiceError)
        -> [PendingEmbedding]
    {
        let models = currentModels.sorted() + [unembeddableModel]
        return try await mapServiceErrors {
            try await pool.read { db in
                let marks = databaseQuestionMarks(count: models.count)
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT m.rid, m.subject, m.snippet FROM messages m
                        WHERE NOT EXISTS (SELECT 1 FROM message_vectors v WHERE v.rid = m.rid AND v.model IN (\(marks)))
                        ORDER BY m.date_received DESC, m.rid DESC LIMIT ?
                        """,
                    arguments: StatementArguments(models.map { $0 as (any DatabaseValueConvertible)? } + [limit]))
                return rows.map {
                    PendingEmbedding(
                        rid: $0["rid"], text: EmbeddingText.message(subject: $0["subject"], snippet: $0["snippet"]))
                }
            }
        }
    }

    /// Stores vectors, normalized to unit length so that cosine similarity is a dot product. A message deleted
    /// since it was read is skipped. A vector with no length is stored as unembeddable.
    public func storeEmbeddings(_ results: [EmbeddingResult]) async throws(MailServiceError) {
        guard !results.isEmpty else { return }
        try await mapServiceErrors {
            try await pool.write { db in
                let statement = try db.cachedStatement(
                    sql: """
                        INSERT OR REPLACE INTO message_vectors(rid, model, dimension, vector)
                        SELECT ?1, ?2, ?3, ?4 WHERE EXISTS (SELECT 1 FROM messages WHERE rid = ?1)
                        """)
                for result in results {
                    if let embedding = result.embedding, let unit = VectorMath.normalized(embedding.vector) {
                        let blob = unit.withUnsafeBufferPointer { Data(buffer: $0) }
                        try statement.execute(arguments: [result.rid, embedding.model, unit.count, blob])
                    } else {
                        try statement.execute(arguments: [result.rid, unembeddableModel, 0, Data()])
                    }
                }
            }
        }
    }

    /// Messages that hold a usable vector.
    func embeddedCount() async throws(MailServiceError) -> Int {
        try await mapServiceErrors {
            try await pool.read {
                try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM message_vectors WHERE dimension > 0") ?? 0
            }
        }
    }
}

enum VectorMath {
    /// `vector` scaled to unit length; nil when it is empty, has a non-finite value or has zero length.
    static func normalized(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty else { return nil }
        var sumSquares: Float = 0
        vDSP_svesq(vector, 1, &sumSquares, vDSP_Length(vector.count))
        let length = sumSquares.squareRoot()
        guard length.isFinite, length > 0 else { return nil }
        var out = [Float](repeating: 0, count: vector.count)
        var divisor = length
        vDSP_vsdiv(vector, 1, &divisor, &out, 1, vDSP_Length(vector.count))
        return out
    }
}

/// The best `limit` (score, rid) pairs of a stream, highest score first, ties to the higher rid.
struct TopScores {
    private(set) var hits: [(rid: Int64, score: Float)] = []
    private let limit: Int
    private var floor: Float = -.infinity

    init(limit: Int) { self.limit = limit }

    mutating func add(rid: Int64, score: Float) {
        guard score.isFinite else { return }
        // Ties with the floor stay: the higher rid wins them when pruned.
        if hits.count >= limit, score < floor { return }
        hits.append((rid, score))
        if hits.count >= limit * 4 { prune() }
    }

    mutating func finish() -> [(rid: Int64, score: Float)] {
        prune()
        return hits
    }

    private mutating func prune() {
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.rid > $1.rid }
        if hits.count > limit { hits.removeLast(hits.count - limit) }
        if hits.count == limit, let last = hits.last { floor = last.score }
    }
}

extension MailIndexService {
    static let scanChunkRows = 2_048

    /// Scores every stored vector of `model` against the unit-length `query` and returns the best `limit`.
    static func scan(
        _ query: [Float], model: String, accountID: String?, scope: AccountScope, limit: Int, in db: Database
    ) throws -> [(rid: Int64, score: Float)] {
        let dimension = query.count
        var top = TopScores(limit: limit)
        var matrix = [Float](repeating: 0, count: scanChunkRows * dimension)
        var scores = [Float](repeating: 0, count: scanChunkRows)
        var rids = [Int64](repeating: 0, count: scanChunkRows)
        var filled = 0

        func flush() {
            guard filled > 0 else { return }
            // scores (filled x 1) = matrix (filled x dimension) * query (dimension x 1)
            vDSP_mmul(matrix, 1, query, 1, &scores, 1, vDSP_Length(filled), 1, vDSP_Length(dimension))
            for index in 0..<filled { top.add(rid: rids[index], score: scores[index]) }
            filled = 0
        }

        let allowed = scope.condition("m.account_id", firstIndex: 4)
        let cursor = try Row.fetchCursor(
            db,
            sql: """
                SELECT v.rid, v.vector FROM message_vectors v JOIN messages m ON m.rid = v.rid
                WHERE v.model = ?1 AND v.dimension = ?2 AND (?3 IS NULL OR m.account_id = ?3) AND \(allowed.sql)
                """,
            arguments: StatementArguments(
                [model.databaseValue, dimension.databaseValue, accountID.databaseValue] + allowed.arguments))
        while let row = try cursor.next() {
            let blob: Data = row["vector"]
            guard blob.count == dimension * MemoryLayout<Float>.size else { continue }  // damaged row: skip
            rids[filled] = row["rid"]
            matrix.withUnsafeMutableBytes { target in
                let offset = filled * dimension * MemoryLayout<Float>.size
                blob.copyBytes(to: UnsafeMutableRawBufferPointer(rebasing: target[offset..<offset + blob.count]))
            }
            filled += 1
            if filled == scanChunkRows { flush() }
        }
        flush()
        return top.finish()
    }

    /// See `MailReadService.semanticSearch`. Only vectors of the model that embeds the query are compared.
    public func semanticSearch(_ request: SemanticSearchRequest) async throws(MailServiceError) -> [ScoredMessage] {
        guard (1...SemanticSearchRequest.maxLimit).contains(request.limit) else {
            throw .invalidArgument(field: "limit", reason: "must be between 1 and \(SemanticSearchRequest.maxLimit)")
        }
        let text = EmbeddingText.collapse(request.query)
        guard !text.isEmpty, text.count <= SemanticSearchRequest.maxQueryCharacters else {
            throw .invalidArgument(
                field: "query", reason: "must hold 1 to \(SemanticSearchRequest.maxQueryCharacters) characters")
        }
        guard let embedder else {
            throw .invalidArgument(field: "query", reason: "semantic search is not enabled on this server")
        }
        guard let embedding = await embedder.embed(text), let unit = VectorMath.normalized(embedding.vector) else {
            throw .invalidArgument(field: "query", reason: "no on-device embedding is available for this text")
        }
        let limit = request.limit
        let accountID = request.accountID
        let scope = scope
        return try await mapServiceErrors {
            try await pool.read { db in
                let best = try Self.scan(
                    unit, model: embedding.model, accountID: accountID, scope: scope, limit: limit, in: db)
                guard !best.isEmpty else { return [] }
                let marks = databaseQuestionMarks(count: best.count)
                let rows = try Row.fetchAll(
                    db, sql: "SELECT \(Self.summaryColumns) FROM messages m WHERE m.rid IN (\(marks))",
                    arguments: StatementArguments(best.map(\.rid)))
                var byRID: [Int64: Row] = [:]
                for row in rows { byRID[row["rid"]] = row }
                let ranked = best.compactMap { hit in byRID[hit.rid].map { ($0, hit.score) } }
                let summaries = try Self.hydrate(ranked.map(\.0), in: db)
                return zip(summaries, ranked).map { ScoredMessage(summary: $0, score: Double($1.1)) }
            }
        }
    }
}
