import Foundation

/// Text decoded from bytes, with how the charset was resolved.
public struct DecodedText: Sendable, Equatable {
    /// The decoded text.
    public let text: String
    /// The charset actually used: `utf-8`, `windows-1252`, or the label that was recognized.
    public let charset: String
    /// True when the declared charset was unknown or the bytes were invalid in it, so a fallback was used.
    public let usedFallback: Bool
}

/// Charset decoding for message bodies and header text.
///
/// Resolution order:
/// 1. No label: strict UTF-8, otherwise Windows-1252 (flagged as a fallback).
/// 2. `us-ascii`, `iso-8859-1` and their aliases, and `windows-1252`: decoded as Windows-1252. This
///    follows the WHATWG Encoding Standard label table. RFC 2045 section 5.1 says `iso-8859-1` is a
///    distinct charset, but mail in the wild labels Windows-1252 text that way, and the two agree on
///    every byte that Latin-1 assigns a printable character.
/// 3. `utf-8`: strict, otherwise lossy with U+FFFD (flagged).
/// 4. Any other label known to CoreFoundation's IANA charset table (RFC 2978 names): decoded with it.
/// 5. Unknown label, or bytes invalid in the labelled charset: strict UTF-8, otherwise Windows-1252
///    (flagged).
public enum CharsetDecoder {
    /// Decodes `bytes` using the declared charset label (for example from a `charset` parameter).
    public static func decode(_ bytes: [UInt8], charset label: String?) -> DecodedText {
        let name = normalize(label)
        if name.isEmpty { return unlabelled(bytes, flagged: false) }
        if windows1252Labels.contains(name) {
            return DecodedText(text: decodeWindows1252(bytes), charset: "windows-1252", usedFallback: false)
        }
        if name == "utf-8" || name == "utf8" {
            if let text = String(validating: bytes, as: UTF8.self) {
                return DecodedText(text: text, charset: "utf-8", usedFallback: false)
            }
            return DecodedText(text: String(decoding: bytes, as: UTF8.self), charset: "utf-8", usedFallback: true)
        }
        if let encoding = stringEncoding(for: name), let text = String(data: Data(bytes), encoding: encoding) {
            return DecodedText(text: text, charset: name, usedFallback: false)
        }
        return unlabelled(bytes, flagged: true)
    }

    /// Decodes bytes as Windows-1252 (WHATWG index): every byte maps to a scalar, and the five bytes
    /// Windows leaves undefined (0x81, 0x8D, 0x8F, 0x90, 0x9D) map to the C1 control of the same value.
    public static func decodeWindows1252(_ bytes: [UInt8]) -> String {
        var scalars = String.UnicodeScalarView()
        for byte in bytes {
            if byte >= 0x80, byte <= 0x9F {
                scalars.append(Unicode.Scalar(windows1252C1[Int(byte) - 0x80]) ?? "\u{FFFD}")
            } else {
                scalars.append(Unicode.Scalar(byte))
            }
        }
        return String(scalars)
    }

    private static func unlabelled(_ bytes: [UInt8], flagged: Bool) -> DecodedText {
        if let text = String(validating: bytes, as: UTF8.self) {
            return DecodedText(text: text, charset: "utf-8", usedFallback: flagged)
        }
        return DecodedText(text: decodeWindows1252(bytes), charset: "windows-1252", usedFallback: true)
    }

    private static func normalize(_ label: String?) -> String {
        guard let label else { return "" }
        return label.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\"'")).lowercased()
    }

    private static func stringEncoding(for name: String) -> String.Encoding? {
        let canonical = labelAliases[name] ?? name
        let encoding = CFStringConvertIANACharSetNameToEncoding(canonical as CFString)
        if encoding == kCFStringEncodingInvalidId { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
    }

    private static let windows1252Labels: Set<String> = [
        "us-ascii", "ascii", "ansi_x3.4-1968", "iso-8859-1", "iso8859-1", "iso_8859-1", "iso_8859-1:1987",
        "iso-ir-100", "latin1", "l1", "cp819", "ibm819", "csisolatin1", "windows-1252", "cp1252", "x-cp1252",
    ]

    /// Labels whose CoreFoundation mapping is a subset of what mail in the wild uses.
    private static let labelAliases: [String: String] = [
        "gb2312": "gb18030", "gbk": "gb18030", "x-gbk": "gb18030", "gb_2312-80": "gb18030",
    ]

    private static let windows1252C1: [UInt32] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152,
        0x008D, 0x017D, 0x008F, 0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122,
        0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    ]
}
