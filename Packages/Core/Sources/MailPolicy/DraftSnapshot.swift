import CryptoKit
import Foundation
import MailIdentity
import MailModel

/// An attachment as the confirmation sees it: its file name, its size in bytes and the SHA-256 of its bytes.
public struct AttachmentSnapshot: Sendable, Hashable {
    public var name: String
    public var size: UInt64
    /// Lower-case hex SHA-256 of the file bytes (64 characters), from `AttachmentHasher`.
    public var sha256: String

    public init(name: String, size: UInt64, sha256: String) {
        self.name = name
        self.size = size
        self.sha256 = sha256
    }
}

/// The exact draft a send confirmation covers (decision 0003), read back from Mail.
public struct DraftSnapshot: Sendable, Hashable {
    /// Identifies the draft; not part of the digest (the digest covers content only).
    public var draftID: String
    public var accountID: String?
    public var from: String?
    public var to: [Address]
    public var cc: [Address]
    public var bcc: [Address]
    public var subject: String
    public var body: String
    public var attachments: [AttachmentSnapshot]

    public init(
        draftID: String, accountID: String? = nil, from: String? = nil, to: [Address] = [], cc: [Address] = [],
        bcc: [Address] = [], subject: String = "", body: String = "", attachments: [AttachmentSnapshot] = []
    ) {
        self.draftID = draftID
        self.accountID = accountID
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.attachments = attachments
    }

    /// Scheme version of the digest layout. Changing the layout needs a new value and equivalence evidence.
    public static let digestScheme = "d2"

    /// The fields hashed, in fixed order, as `CanonicalSerializer` input (each becomes a 4-byte big-endian length
    /// plus its UTF-8 bytes):
    ///
    /// 1. `"d2"`
    /// 2. account ID (`""` when nil)
    /// 3. from (`""` when nil)
    /// 4. for each of to, cc, bcc in that order: the address count in decimal, then per address its display name
    ///    (`""` when nil) and its email, both exactly as given
    /// 5. subject
    /// 6. body
    /// 7. the attachment count in decimal, then per attachment its name, its size in decimal and the
    ///    lower-case hex SHA-256 of its bytes (64 characters)
    ///
    /// Counts keep list boundaries unambiguous. Order within a list is significant. No JSON, time or randomness.
    func canonicalFields() -> [String] {
        var fields: [String] = [Self.digestScheme, accountID ?? "", from ?? ""]
        for list in [to, cc, bcc] {
            fields.append(String(list.count))
            for address in list {
                fields.append(address.name ?? "")
                fields.append(address.email)
            }
        }
        fields.append(subject)
        fields.append(body)
        fields.append(String(attachments.count))
        for attachment in attachments {
            fields.append(attachment.name)
            fields.append(String(attachment.size))
            fields.append(attachment.sha256)
        }
        return fields
    }

    /// Lower-case hex SHA-256 (64 characters) of the canonical bytes.
    public func digest() throws(PolicyError) -> String {
        let bytes: [UInt8]
        do {
            bytes = try CanonicalSerializer.serialize(canonicalFields())
        } catch {
            throw .digestUnavailable
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    var recipients: [Address] { to + cc + bcc }
}
