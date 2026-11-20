/// A header value followed by `;`-separated parameters, parsed per RFC 2045 section 5.1 with RFC 2231
/// extensions (parameter value continuations in section 3, charset and language in section 4).
struct ParameterList: Sendable, Equatable {
    /// The text before the first `;`, trimmed and lowercased (for example `text/plain` or `attachment`).
    let value: String
    /// Parameters keyed by lowercased name, values fully decoded. The first occurrence of a name wins.
    let parameters: [String: String]

    init(parsing header: String) {
        let input = Array(header.utf8)
        let count = input.count
        var index = 0
        while index < count, input[index] != 0x3B { index += 1 }
        value = String(decoding: trimmed(input[0..<index]), as: UTF8.self).lowercased()

        var raw: [(name: String, value: [UInt8])] = []
        while index < count {
            index += 1
            while index < count, isLinearWhitespace(input[index]) { index += 1 }
            let nameStart = index
            while index < count, input[index] != 0x3D, input[index] != 0x3B { index += 1 }
            guard index < count, input[index] == 0x3D else { continue }
            let name = String(decoding: trimmed(input[nameStart..<index]), as: UTF8.self).lowercased()
            index += 1
            while index < count, isLinearWhitespace(input[index]) { index += 1 }
            var bytes: [UInt8] = []
            if index < count, input[index] == 0x22 {
                index += 1
                while index < count, input[index] != 0x22 {
                    if input[index] == 0x5C, index + 1 < count { index += 1 }
                    bytes.append(input[index])
                    index += 1
                }
                index += 1
                while index < count, input[index] != 0x3B { index += 1 }
            } else {
                let valueStart = index
                while index < count, input[index] != 0x3B { index += 1 }
                bytes = Array(trimmed(input[valueStart..<index]))
            }
            raw.append((name, bytes))
        }
        parameters = Self.resolve(raw)
    }

    private struct Segment {
        var index: Int
        var isExtended: Bool
        var bytes: [UInt8]
    }

    private static let maxSegmentIndex = 1_000

    private static func resolve(_ raw: [(name: String, value: [UInt8])]) -> [String: String] {
        var plain: [String: String] = [:]
        var segments: [String: [Segment]] = [:]
        for (name, bytes) in raw {
            if let star = name.firstIndex(of: "*") {
                let base = String(name[..<star])
                var rest = String(name[name.index(after: star)...])
                var isExtended = false
                if rest.hasSuffix("*") {
                    isExtended = true
                    rest.removeLast()
                }
                if rest.isEmpty {
                    segments[base, default: []].append(Segment(index: 0, isExtended: true, bytes: bytes))
                } else if let number = Int(rest), number >= 0, number <= maxSegmentIndex {
                    segments[base, default: []].append(Segment(index: number, isExtended: isExtended, bytes: bytes))
                }
            } else if plain[name] == nil {
                plain[name] = EncodedWordDecoder.decode(String(decoding: bytes, as: UTF8.self))
            }
        }
        var result = plain
        for (base, list) in segments {
            var charset: String?
            var joined: [UInt8] = []
            for segment in list.sorted(by: { $0.index < $1.index }) {
                var bytes = segment.bytes[...]
                if segment.isExtended {
                    if segment.index == 0, let first = bytes.firstIndex(of: 0x27),
                        let second = bytes[(first + 1)...].firstIndex(of: 0x27)
                    {
                        charset = String(decoding: bytes[bytes.startIndex..<first], as: UTF8.self)
                        bytes = bytes[(second + 1)...]
                    }
                    joined.append(contentsOf: percentDecode(bytes))
                } else {
                    joined.append(contentsOf: bytes)
                }
            }
            result[base] = CharsetDecoder.decode(joined, charset: charset).text
        }
        return result
    }

    /// RFC 2231 section 4 percent-decoding; a `%` without two hex digits stays literal.
    private static func percentDecode(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var output: [UInt8] = []
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if bytes[index] == 0x25, index + 2 < bytes.endIndex, let high = hexValue(bytes[index + 1]),
                let low = hexValue(bytes[index + 2])
            {
                output.append(high << 4 | low)
                index += 3
            } else {
                output.append(bytes[index])
                index += 1
            }
        }
        return output
    }
}

/// A parsed `Content-Type` header (RFC 2045 section 5.1).
public struct ContentType: Sendable, Hashable {
    /// The top-level type, lowercased (`text`, `multipart`, `message`, ...).
    public let type: String
    /// The subtype, lowercased.
    public let subtype: String
    /// Parameters keyed by lowercased name, with RFC 2231 continuations and encodings resolved.
    public let parameters: [String: String]

    /// `type/subtype`, lowercased.
    public var mimeType: String { "\(type)/\(subtype)" }
    /// The `charset` parameter, if present.
    public var charset: String? { parameters["charset"] }
    /// The `boundary` parameter, if present.
    public var boundary: String? { parameters["boundary"] }
    /// The deprecated `name` parameter, if present (RFC 2045 section 5.1 example; still common).
    public var name: String? { parameters["name"] }
    public var isMultipart: Bool { type == "multipart" }

    /// Parses a header value. A missing header, or a value that is not `type/subtype`, yields the
    /// default `text/plain` (RFC 2045 section 5.2); parameters are kept.
    public init(parsing headerValue: String?) {
        let list = ParameterList(parsing: headerValue ?? "")
        parameters = list.parameters
        let pieces = list.value.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        if pieces.count == 2, !pieces[0].isEmpty, !pieces[1].isEmpty, !list.value.contains(where: \.isWhitespace) {
            type = String(pieces[0])
            subtype = String(pieces[1])
        } else {
            type = "text"
            subtype = "plain"
        }
    }

    /// The RFC 2045 default for entities without a valid `Content-Type`.
    public static let textPlain = ContentType(parsing: nil)
}

/// A parsed `Content-Disposition` header (RFC 2183).
public struct ContentDisposition: Sendable, Hashable {
    /// The disposition type (RFC 2183 section 2).
    public enum Kind: Sendable, Hashable {
        case inline
        case attachment
        /// An extension disposition type, lowercased.
        case other(String)
    }

    public let kind: Kind
    /// Parameters keyed by lowercased name, with RFC 2231 continuations and encodings resolved.
    public let parameters: [String: String]
    /// The `filename` parameter (RFC 2183 section 2.3). Untrusted text: it may contain path separators
    /// or control characters, and callers must sanitize it before using it as a file name.
    public var filename: String? { parameters["filename"] }

    public init(parsing headerValue: String) {
        let list = ParameterList(parsing: headerValue)
        parameters = list.parameters
        switch list.value {
        case "inline": kind = .inline
        case "attachment": kind = .attachment
        default: kind = .other(list.value)
        }
    }
}
