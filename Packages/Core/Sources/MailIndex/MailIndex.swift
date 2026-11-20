/// MailIndex: the project's own SQLite/FTS5 index of Apple Mail (decision 0005).
///
/// - ``MailIndexStore`` owns the database (GRDB `DatabasePool`, versioned migrations) and is the only writer.
/// - ``EnvelopeIndexAdapter`` reads Mail's Envelope Index read-only and yields ``SourceMessage`` records.
/// - ``MailIndexStore/ingest(_:)`` combines a source record with a parsed message (MailParsing) into rows.
///   Each message is prepared on its own; a failure is quarantined with its reason and never aborts the batch.
/// - ``MailIndexService`` implements `MailReadService` over the index. Searches compile the MailQuery AST
///   into parameterized SQL; no query value is ever interpolated.
public enum MailIndexModule {
    public static let name = "MailIndex"
}

/// Limits that bound what the index stores and returns.
public enum MailIndexLimits {
    /// Body text kept per message, in characters. Longer bodies are cut; the message is not quarantined.
    public static let maxBodyCharacters = 1_000_000
    /// Characters of body kept as the search-result snippet.
    public static let snippetCharacters = 200
    /// Attachments recorded per message.
    public static let maxAttachments = 500
}
