import CryptoKit
import Foundation

/// The only producer of hash input for message, thread and mailbox identity
/// (decision 0004: "One serializer function, with golden-vector tests, is the only producer").
///
/// Wire format (0004: "length-prefixed UTF-8 encoding, in this fixed order"):
/// for each field, in the order given, a 4-byte unsigned big-endian count of the
/// field's UTF-8 bytes, followed by those bytes. No separators, no terminator, no
/// field count. Strings are encoded as UTF-8 exactly as given, with no Unicode
/// normalization. Detail not fixed by 0004: the prefix width and byte order.
public enum CanonicalSerializer {
    /// Largest field the 32-bit length prefix can describe.
    static let maximumFieldByteCount = Int(UInt32.max)

    /// Serializes `fields` in order. Throws `MailIdentityError.fieldTooLong` if a field exceeds the prefix range.
    public static func serialize(_ fields: [String]) throws -> [UInt8] {
        var output: [UInt8] = []
        for field in fields {
            let bytes = Array(field.utf8)
            guard bytes.count <= maximumFieldByteCount else {
                throw MailIdentityError.fieldTooLong
            }
            let count = UInt32(bytes.count)
            output.append(UInt8(truncatingIfNeeded: count >> 24))
            output.append(UInt8(truncatingIfNeeded: count >> 16))
            output.append(UInt8(truncatingIfNeeded: count >> 8))
            output.append(UInt8(truncatingIfNeeded: count))
            output.append(contentsOf: bytes)
        }
        return output
    }

    /// `prefix` + first 26 characters of the lowercase, unpadded base32 (RFC 4648) of
    /// SHA-256 over the canonical bytes (0004: "`msg_` + base32(SHA-256(canonical bytes))[0..26]").
    static func identifier(prefix: String, fields: [String]) throws -> String {
        let digest = SHA256.hash(data: try serialize(fields))
        return prefix + String(Base32.encode(Array(digest)).prefix(identifierLength))
    }

    /// Number of base32 characters kept from the digest (0004).
    static let identifierLength = 26
}

/// RFC 4648 base32, lowercase alphabet, no padding (0004).
enum Base32 {
    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)

    static func encode(_ bytes: [UInt8]) -> String {
        var output: [UInt8] = []
        var buffer: UInt32 = 0
        var bits = 0
        for byte in bytes {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                output.append(alphabet[Int((buffer >> UInt32(bits - 5)) & 0x1F)])
                bits -= 5
            }
            buffer &= (1 << UInt32(bits)) - 1
        }
        if bits > 0 {
            output.append(alphabet[Int((buffer << UInt32(5 - bits)) & 0x1F)])
        }
        return String(decoding: output, as: UTF8.self)
    }
}
