/// Scheme version for thread IDs (0004: `"t1"`).
public let threadIDScheme = "t1"

/// `thr_` identifier (0004: hashes `"t1"`, the account ID and the root Message-ID of the conversation).
public struct ThreadID: Sendable, Hashable, CustomStringConvertible {
    public static let prefix = "thr_"
    public let rawValue: String
    public var description: String { rawValue }

    /// The root Message-ID is normalized like a message's. Detail not fixed by 0004: an empty
    /// root Message-ID throws `emptyRootMessageID` (no nomid fallback for threads).
    public init(accountID: String, rootMessageID: String) throws {
        guard !accountID.isEmpty else { throw MailIdentityError.emptyAccountID }
        let root = normalizeMessageID(rootMessageID)
        guard !root.isEmpty else { throw MailIdentityError.emptyRootMessageID }
        rawValue = try CanonicalSerializer.identifier(
            prefix: Self.prefix, fields: [threadIDScheme, accountID, root])
    }
}
