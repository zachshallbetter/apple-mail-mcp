/// MailParsing: a dependency-free reader for Apple Mail `.emlx` files and RFC 5322 / MIME messages.
///
/// Layers, from the outside in:
/// - ``EmlxFile`` unwraps the `.emlx` envelope (byte-count line, message bytes, property-list trailer).
/// - ``MIMEMessage`` parses RFC 5322 header fields and the MIME entity tree (RFC 2045 to 2049).
/// - ``EncodedWordDecoder`` and the parameter parser decode RFC 2047 and RFC 2231 header text.
/// - ``TransferDecoding`` and ``CharsetDecoder`` turn entity bodies into bytes and text.
/// - ``TextBody`` and ``AttachmentInfo`` give the two summaries a mail client needs.
///
/// The parser never renders or fetches anything: HTML becomes text by stripping tags and decoding
/// entities only (see ``HTMLToText``). Malformed or truncated input yields a result flagged as partial
/// (``MIMEMessage/isPartial``, ``MIMEMessage/issues``) instead of failing. Only input that cannot be
/// parsed at all throws a ``MailParsingError``.

/// Errors thrown when input cannot be parsed at all.
public enum MailParsingError: Error, Sendable, Equatable {
    /// The input has no bytes, or the `.emlx` byte count selects none.
    case emptyInput
    /// The input is larger than the caller's size limit.
    case inputTooLarge(byteCount: Int, limit: Int)
}

/// A recoverable problem found while parsing. Issues never abort parsing; they describe how the
/// result deviates from a well-formed message.
public enum ParseIssue: Sendable, Hashable {
    /// The first `.emlx` line is not a decimal byte count; the whole file was read as RFC 5322 text.
    case emlxByteCountInvalid
    /// The `.emlx` byte count is larger than the data present (a truncated or partially downloaded file).
    case emlxByteCountExceedsFile(declared: Int, available: Int)
    /// A multipart entity ends without its close delimiter (RFC 2046 section 5.1.1).
    case missingCloseBoundary
    /// A multipart entity has no usable `boundary` parameter; its body was kept as plain text.
    case missingBoundaryParameter
    /// A multipart entity has a boundary but no delimiter line occurs in its body; the body was kept as plain text.
    case multipartWithoutDelimiters
    /// Entities nest deeper than the parser's limit; the innermost entity is kept as a leaf.
    case nestingLimitExceeded
    /// The message has more entities than the parser's limit; later entities are kept as leaves.
    case partLimitExceeded

    /// Whether the issue means some of the message's content is missing, as opposed to being malformed.
    public var indicatesPartialContent: Bool {
        switch self {
        case .emlxByteCountExceedsFile, .missingCloseBoundary, .partLimitExceeded: true
        case .emlxByteCountInvalid, .missingBoundaryParameter, .multipartWithoutDelimiters, .nestingLimitExceeded:
            false
        }
    }
}
