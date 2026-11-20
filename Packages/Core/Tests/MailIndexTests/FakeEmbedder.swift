import Foundation

@testable import MailIndex

/// Deterministic embedder: one axis per topic word, so cosine similarity is predictable. A text with no topic
/// word has no vector. `model` is configurable to test stale-model handling.
struct FakeEmbedder: EmbeddingProvider {
    static let topics = ["invoice", "payment", "holiday", "flight", "meeting", "agenda"]
    var model = "fake-1"

    func currentModelIDs() async -> Set<String> { [model] }

    func embed(_ text: String) async -> TextEmbedding? {
        let words = text.lowercased().split { !$0.isLetter }
        var vector = [Float](repeating: 0, count: Self.topics.count)
        for word in words {
            if let axis = Self.topics.firstIndex(of: String(word)) { vector[axis] += 1 }
        }
        guard vector.contains(where: { $0 > 0 }) else { return nil }
        return TextEmbedding(model: model, vector: vector)
    }
}
