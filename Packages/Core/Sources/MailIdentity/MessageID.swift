import CryptoKit

/// Scheme version for message IDs (0004: first field `"m1"`).
public let messageIDScheme = "m1"

/// Normalizes a raw Message-ID header value (0004: "angle brackets removed, trimmed, case kept").
///
/// Trims surrounding whitespace, removes one pair of enclosing angle brackets, then trims
/// again. Case is kept. An empty result means the Message-ID is missing (nomid path).
/// Detail not fixed by 0004: whitespace is the Unicode `isWhitespace` set, and inner
/// whitespace is trimmed after bracket removal.
public func normalizeMessageID(_ raw: String) -> String {
    var value = raw.trimmingWhitespace()
    if value.hasPrefix("<"), value.hasSuffix(">"), value.count >= 2 {
        value = String(value.dropFirst().dropLast())
    }
    return value.trimmingWhitespace()
}

/// The header values used by the nomid fallback (0004: "Date, From, To, Subject in that order, unfolded").
public struct NomidHeaders: Sendable, Equatable {
    public var date: String
    public var from: String
    public var to: String
    public var subject: String

    /// Pass each header's value as stored (the text after the colon); a missing header is the empty string.
    public init(date: String, from: String, to: String, subject: String) {
        self.date = date
        self.from = from
        self.to = to
        self.subject = subject
    }

    /// The header block that is hashed. Detail not fixed by 0004: the exact bytes.
    ///
    /// Each value is unfolded (RFC 5322: every CR and LF is removed, which keeps the
    /// space or tab that begins each continuation line), trimmed of
    /// surrounding whitespace, and written as `Name: value` plus a single LF, for Date, From, To,
    /// Subject in that order. The block is UTF-8. Header names are fixed text, not taken from the message.
    var headerBlock: String {
        let lines = [("Date", date), ("From", from), ("To", to), ("Subject", subject)]
        return lines.map { "\($0.0): \(Self.unfold($0.1))\n" }.joined()
    }

    static func unfold(_ value: String) -> String {
        String(value.filter { $0 != "\r" && $0 != "\n" && $0 != "\r\n" }).trimmingWhitespace()
    }
}

/// `msg_` identifier (0004). The mailbox is not part of the ID, so a message keeps its ID when moved.
public struct MessageID: Sendable, Hashable, CustomStringConvertible {
    public static let prefix = "msg_"
    public let rawValue: String
    public var description: String { rawValue }

    /// Fields: `"m1"`, account identifier, normalized Message-ID (0004).
    /// If the Message-ID is nil or empty after normalization, field 3 is
    /// `"nomid:"` + lowercase hex SHA-256 of the UTF-8 `NomidHeaders.headerBlock`.
    /// Detail not fixed by 0004: lowercase hex encoding of that digest.
    public init(accountID: String, messageIDHeader: String?, fallbackHeaders: NomidHeaders?) throws {
        guard !accountID.isEmpty else { throw MailIdentityError.emptyAccountID }
        let normalized = messageIDHeader.map(normalizeMessageID) ?? ""
        let third: String
        if !normalized.isEmpty {
            third = normalized
        } else if let headers = fallbackHeaders {
            let digest = SHA256.hash(data: Array(headers.headerBlock.utf8))
            third = "nomid:" + digest.map { String(format: "%02x", $0) }.joined()
        } else {
            throw MailIdentityError.missingMessageIDAndHeaders
        }
        rawValue = try CanonicalSerializer.identifier(
            prefix: Self.prefix, fields: [messageIDScheme, accountID, third])
    }
}

extension String {
    fileprivate func trimmingWhitespace() -> String {
        var scalars = Substring(self)
        while let first = scalars.first, first.isWhitespace { scalars = scalars.dropFirst() }
        while let last = scalars.last, last.isWhitespace { scalars = scalars.dropLast() }
        return String(scalars)
    }
}
