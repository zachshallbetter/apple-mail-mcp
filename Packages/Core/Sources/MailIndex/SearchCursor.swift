import CryptoKit
import Foundation
import MailModel

/// Opaque keyset position (base64url JSON). It is bound to the query text and sort that produced it, so
/// a cursor replayed against a different search is rejected instead of silently paging the wrong list.
struct SearchCursor: Codable, Sendable, Equatable {
    var version: Int
    var sort: String
    var queryHash: String
    var date: Int64
    var rid: Int64
    /// bm25 score as the hex of its IEEE 754 bit pattern (relevance sort only), so it survives exactly.
    var score: String?

    static func hash(of query: String) -> String {
        SHA256.hash(data: Array(query.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    func encoded() throws(MailServiceError) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(self)
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        } catch {
            throw .internalError(reason: "cursor encoding")
        }
    }

    static func decode(_ text: String, sort: SearchSort, query: String) throws(MailServiceError) -> SearchCursor {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64),
            let cursor = try? JSONDecoder().decode(SearchCursor.self, from: data), cursor.version == 1
        else { throw .invalidArgument(field: "cursor", reason: "not a cursor issued by this index") }
        guard cursor.sort == sort.rawValue, cursor.queryHash == hash(of: query) else {
            throw .invalidArgument(field: "cursor", reason: "cursor belongs to a different query or sort")
        }
        if sort == .relevance {
            guard let score = cursor.score, UInt64(score, radix: 16) != nil else {
                throw .invalidArgument(field: "cursor", reason: "cursor is missing its score")
            }
        }
        return cursor
    }
}
