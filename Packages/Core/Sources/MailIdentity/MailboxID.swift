/// Scheme version for mailbox IDs (0004: `"b1"`).
public let mailboxIDScheme = "b1"

/// Normalizes a Mail mailbox URL (0004: "the normalized mailbox URL").
///
/// Detail not fixed by 0004. Rules, applied by string handling only:
/// - must contain `://`, with a non-empty scheme and non-empty authority, else `invalidMailboxURL`;
/// - scheme lowercased;
/// - authority: the host (after the last `@`) lowercased; user info and port kept as given;
/// - percent escapes: valid `%XX` escapes of unreserved characters (A-Z a-z 0-9 - . _ ~) are
///   decoded, all other valid escapes get uppercase hex digits; malformed `%` is kept as is;
/// - path, query and fragment case is kept; no trailing-slash or dot-segment handling.
public func normalizeMailboxURL(_ url: String) throws -> String {
    guard let separator = url.range(of: "://") else { throw MailIdentityError.invalidMailboxURL }
    let scheme = String(url[..<separator.lowerBound]).lowercased()
    let remainder = url[separator.upperBound...]
    let authorityEnd = remainder.firstIndex { "/?#".contains($0) } ?? remainder.endIndex
    let authority = String(remainder[..<authorityEnd])
    let rest = String(remainder[authorityEnd...])
    guard !scheme.isEmpty, !authority.isEmpty else { throw MailIdentityError.invalidMailboxURL }

    let normalizedAuthority: String
    if let at = authority.lastIndex(of: "@") {
        let host = authority[authority.index(after: at)...]
        normalizedAuthority = String(authority[...at]) + host.lowercased()
    } else {
        normalizedAuthority = authority.lowercased()
    }
    return scheme + "://" + normalizePercentEscapes(normalizedAuthority + rest)
}

private func normalizePercentEscapes(_ input: String) -> String {
    let bytes = Array(input.utf8)
    var output: [UInt8] = []
    var index = 0
    func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
    func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E: return true
        default: return false
        }
    }
    let upperHex = Array("0123456789ABCDEF".utf8)
    while index < bytes.count {
        if bytes[index] == 0x25, index + 2 < bytes.count,
            let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2])
        {
            let value = high << 4 | low
            if isUnreserved(value) {
                output.append(value)
            } else {
                output.append(contentsOf: [0x25, upperHex[Int(high)], upperHex[Int(low)]])
            }
            index += 3
        } else {
            output.append(bytes[index])
            index += 1
        }
    }
    return String(decoding: output, as: UTF8.self)
}

/// `mbx_` identifier (0004: hashes `"b1"`, the account ID and the normalized mailbox URL).
public struct MailboxID: Sendable, Hashable, CustomStringConvertible {
    public static let prefix = "mbx_"
    public let rawValue: String
    public var description: String { rawValue }

    public init(accountID: String, mailboxURL: String) throws {
        guard !accountID.isEmpty else { throw MailIdentityError.emptyAccountID }
        let normalized = try normalizeMailboxURL(mailboxURL)
        rawValue = try CanonicalSerializer.identifier(
            prefix: Self.prefix, fields: [mailboxIDScheme, accountID, normalized])
    }
}
