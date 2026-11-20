/// Typed failures of identity derivation. Unknown input is a hard error, never a guess.
public enum MailIdentityError: Error, Equatable, Sendable {
    /// The account identifier is empty (0004 field 2).
    case emptyAccountID
    /// A message has neither a usable Message-ID nor header fields for the nomid fallback.
    case missingMessageIDAndHeaders
    /// The thread root Message-ID is empty after normalization.
    case emptyRootMessageID
    /// The mailbox URL is not of the form `scheme://authority...`, or the scheme or authority is empty.
    case invalidMailboxURL
    /// A field is longer than the 32-bit length prefix can describe.
    case fieldTooLong
}
