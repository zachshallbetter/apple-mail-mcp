import Foundation
import NaturalLanguage

/// A sentence vector and the model that made it. Vectors from different models are never compared.
public struct TextEmbedding: Sendable, Hashable {
    public var model: String
    public var vector: [Float]

    public init(model: String, vector: [Float]) {
        self.model = model
        self.vector = vector
    }
}

/// Turns text into a vector, on device.
public protocol EmbeddingProvider: Sendable {
    /// Identifiers of the models whose vectors are current. A stored vector from any other model is replaced.
    /// Empty when nothing can be embedded on this host.
    func currentModelIDs() async -> Set<String>

    /// Nil when no vector can be made for `text` (no usable text, or no model for it).
    func embed(_ text: String) async -> TextEmbedding?
}

/// What is embedded for a message and for a query.
public enum EmbeddingText {
    /// Characters of message text sent to the model.
    public static let maxCharacters = 400

    /// Subject then snippet, whitespace-collapsed and cut to `maxCharacters`. Empty when both are empty.
    public static func message(subject: String, snippet: String) -> String {
        let parts = [subject, snippet].map(collapse).filter { !$0.isEmpty }
        return String(parts.joined(separator: ". ").prefix(maxCharacters))
    }

    static func collapse(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Apple's NaturalLanguage sentence embeddings, in the text's dominant language (English when that language has
/// no sentence model). Vectors of different languages live in different spaces, so each language is its own model.
///
/// `NLEmbedding` is not thread-safe: every use is confined to this actor.
public actor NLSentenceEmbedder: EmbeddingProvider {
    /// Languages Apple ships sentence embeddings for.
    static let languages: [NLLanguage] = [
        .english, .spanish, .french, .german, .italian, .portuguese, .simplifiedChinese,
    ]

    private var loaded: [NLLanguage: (embedding: NLEmbedding, revision: Int)] = [:]
    private let recognizer = NLLanguageRecognizer()

    public init() {}

    static func modelID(_ language: NLLanguage, revision: Int) -> String {
        "nl-sentence-\(language.rawValue)-\(revision)"
    }

    public func currentModelIDs() -> Set<String> {
        Set(
            Self.languages.compactMap { language in
                let revision = NLEmbedding.currentSentenceEmbeddingRevision(for: language)
                return revision > 0 ? Self.modelID(language, revision: revision) : nil
            })
    }

    public func embed(_ text: String) -> TextEmbedding? {
        let text = String(EmbeddingText.collapse(text).prefix(EmbeddingText.maxCharacters))
        guard !text.isEmpty else { return nil }
        recognizer.reset()
        recognizer.processString(text)
        var language = recognizer.dominantLanguage ?? .english
        if !Self.languages.contains(language) { language = .english }
        guard let model = model(for: language), let values = model.embedding.vector(for: text), !values.isEmpty
        else { return nil }
        return TextEmbedding(
            model: Self.modelID(language, revision: model.revision), vector: values.map { Float($0) })
    }

    private func model(for language: NLLanguage) -> (embedding: NLEmbedding, revision: Int)? {
        if let model = loaded[language] { return model }
        let revision = NLEmbedding.currentSentenceEmbeddingRevision(for: language)
        guard revision > 0, let embedding = NLEmbedding.sentenceEmbedding(for: language, revision: revision)
        else { return nil }
        loaded[language] = (embedding, revision)
        return (embedding, revision)
    }
}
