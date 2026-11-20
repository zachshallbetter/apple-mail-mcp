import Foundation

/// A `Content-Transfer-Encoding` value (RFC 2045 section 6.1).
public enum TransferEncoding: Sendable, Hashable {
    case sevenBit
    case eightBit
    case binary
    case base64
    case quotedPrintable
    /// A value that is not one of the six defined mechanisms; its body is passed through unchanged.
    case other(String)

    /// Parses a header value. The mechanism name is case-insensitive (RFC 2045 section 6.1); an empty
    /// or absent value means 7bit (section 6.1).
    public init(headerValue: String?) {
        let value = (headerValue ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        switch value {
        case "", "7bit": self = .sevenBit
        case "8bit": self = .eightBit
        case "binary": self = .binary
        case "base64": self = .base64
        case "quoted-printable": self = .quotedPrintable
        default: self = .other(value)
        }
    }
}

/// Content-transfer-encoding decoders, tolerant of the damage found in real mail.
public enum TransferDecoding {
    /// Decodes a body according to its transfer encoding.
    public static func decode(_ bytes: [UInt8], as encoding: TransferEncoding) -> [UInt8] {
        switch encoding {
        case .base64: base64(bytes)
        case .quotedPrintable: quotedPrintable(bytes)
        case .sevenBit, .eightBit, .binary, .other: bytes
        }
    }

    /// Decodes base64 (RFC 2045 section 6.8, RFC 4648 section 4).
    ///
    /// Lenient by design: bytes outside the alphabet (line breaks, spaces, garbage) are skipped, the
    /// URL-safe characters `-` and `_` are accepted, and missing `=` padding is tolerated, so a final
    /// partial quantum still yields its bytes.
    public static func base64(_ bytes: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count / 4 * 3)
        var accumulator: UInt32 = 0
        var bits = 0
        for byte in bytes {
            guard let value = base64Value(byte) else { continue }
            accumulator = (accumulator << 6) | UInt32(value)
            bits += 6
            if bits >= 8 {
                bits -= 8
                output.append(UInt8((accumulator >> UInt32(bits)) & 0xFF))
            }
        }
        return output
    }

    /// Decodes quoted-printable (RFC 2045 section 6.7).
    ///
    /// `=XX` becomes the byte (either hex case), `=` followed by optional whitespace and a line break is a
    /// soft break, and an `=` that starts neither (RFC 2045 section 6.7, rule 1 violation) stays literal.
    /// Raw 8-bit bytes pass through.
    public static func quotedPrintable(_ bytes: [UInt8]) -> [UInt8] {
        decodeQuotedPrintable(bytes, underscoreIsSpace: false)
    }

    static func base64Value(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x41...0x5A: byte - 0x41
        case 0x61...0x7A: byte - 0x61 + 26
        case 0x30...0x39: byte - 0x30 + 52
        case 0x2B, 0x2D: 62
        case 0x2F, 0x5F: 63
        default: nil
        }
    }

    /// QP decoding shared by bodies and RFC 2047 "Q" text (where `_` means space, RFC 2047 section 4.2).
    static func decodeQuotedPrintable(_ bytes: [UInt8], underscoreIsSpace: Bool) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        let count = bytes.count
        while index < count {
            let byte = bytes[index]
            if byte == 0x3D {
                if index + 2 < count, let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2]) {
                    output.append(high << 4 | low)
                    index += 3
                    continue
                }
                var cursor = index + 1
                while cursor < count, isLinearWhitespace(bytes[cursor]) { cursor += 1 }
                if cursor >= count {
                    index = cursor
                    continue
                }
                if bytes[cursor] == lineFeed {
                    index = cursor + 1
                    continue
                }
                if bytes[cursor] == carriageReturn, cursor + 1 < count, bytes[cursor + 1] == lineFeed {
                    index = cursor + 2
                    continue
                }
                output.append(byte)
                index += 1
            } else if underscoreIsSpace, byte == 0x5F {
                output.append(space)
                index += 1
            } else {
                output.append(byte)
                index += 1
            }
        }
        return output
    }
}
