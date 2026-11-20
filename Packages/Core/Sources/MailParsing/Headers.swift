/// One RFC 5322 header field.
public struct HeaderField: Sendable, Hashable {
    /// The field name as written (RFC 5322 section 3.6.8 names are case-insensitive).
    public let name: String
    /// The value with folding removed (RFC 5322 section 2.2.3: the line break is deleted, the whitespace
    /// that follows it is kept) and surrounding whitespace trimmed. Encoded words are NOT decoded.
    /// Bytes that are not valid UTF-8 are read as Windows-1252.
    public let rawValue: String

    /// ``rawValue`` with RFC 2047 encoded words decoded. Meaningful for unstructured fields such as
    /// `Subject`; for structured fields use ``Mailbox/parseList(_:)`` or ``ContentType``.
    public var decodedValue: String { EncodedWordDecoder.decode(rawValue) }

    /// Whether the field has this name, ignoring ASCII case.
    public func isNamed(_ other: String) -> Bool { name.lowercased() == other.lowercased() }
}

/// The ordered header fields of one entity.
public struct HeaderFields: Sendable, Hashable {
    /// The fields in message order, including repeats.
    public let all: [HeaderField]

    /// The first field with this name, ignoring ASCII case.
    public func first(named name: String) -> HeaderField? {
        let wanted = name.lowercased()
        return all.first { $0.name.lowercased() == wanted }
    }

    /// Every field with this name, in message order.
    public func values(named name: String) -> [HeaderField] {
        let wanted = name.lowercased()
        return all.filter { $0.name.lowercased() == wanted }
    }
}

enum HeaderParser {
    /// Parses a header block (RFC 5322 section 2.2). Accepts CRLF or bare LF line ends. Lines that are
    /// neither a `name: value` field nor a folded continuation (for example an mbox `From ` line) are skipped.
    static func parse(_ block: ArraySlice<UInt8>) -> [HeaderField] {
        var fields: [HeaderField] = []
        var currentName: [UInt8]?
        var currentValue: [UInt8] = []

        func finish() {
            guard let name = currentName else { return }
            let value = trimmed(currentValue[...])
            fields.append(
                HeaderField(
                    name: String(decoding: name, as: UTF8.self),
                    rawValue: decodeHeaderBytes(Array(value))
                )
            )
            currentName = nil
            currentValue = []
        }

        var lineStart = block.startIndex
        while lineStart < block.endIndex {
            var lineEnd = lineStart
            while lineEnd < block.endIndex, block[lineEnd] != lineFeed { lineEnd += 1 }
            var contentEnd = lineEnd
            if contentEnd > lineStart, block[contentEnd - 1] == carriageReturn { contentEnd -= 1 }
            let line = block[lineStart..<contentEnd]
            lineStart = lineEnd + 1

            if let first = line.first, isLinearWhitespace(first) {
                if currentName != nil { currentValue.append(contentsOf: line) }
            } else if let colon = line.firstIndex(of: 0x3A) {
                finish()
                let name = trimmed(line[line.startIndex..<colon])
                guard !name.isEmpty else { continue }
                currentName = Array(name)
                currentValue = Array(line[(colon + 1)...])
            }
        }
        finish()
        return fields
    }

    private static func decodeHeaderBytes(_ bytes: [UInt8]) -> String {
        if let text = String(validating: bytes, as: UTF8.self) { return text }
        return CharsetDecoder.decodeWindows1252(bytes)
    }
}

/// A mailbox: an address with an optional display name (RFC 5322 section 3.4).
public struct Mailbox: Sendable, Hashable {
    /// The display name, unquoted and RFC 2047 decoded, or the parenthesized comment of an
    /// `addr-spec (comment)` form. Nil if there is none.
    public let name: String?
    /// The address (`local@domain`) without angle brackets.
    public let address: String

    /// Parses an address-list header value such as `From`, `To` or `Cc`.
    ///
    /// Commas inside quoted strings, angle brackets and comments do not split the list. Group syntax
    /// (`Team: a@x, b@y;`) contributes its members and drops the group name. Segments with no address
    /// are skipped. Quoted-pair escapes in display names are removed; encoded words are decoded even
    /// inside a quoted string, which RFC 2047 section 5 forbids but senders produce.
    public static func parseList(_ headerValue: String) -> [Mailbox] {
        split(Array(headerValue.utf8)).compactMap(parseMailbox)
    }

    private static func split(_ input: [UInt8]) -> [[UInt8]] {
        var segments: [[UInt8]] = []
        var current: [UInt8] = []
        var inQuote = false
        var angle = 0
        var comment = 0
        var inLiteral = false
        var index = 0
        while index < input.count {
            let byte = input[index]
            if inQuote {
                current.append(byte)
                if byte == 0x5C, index + 1 < input.count {
                    index += 1
                    current.append(input[index])
                } else if byte == 0x22 {
                    inQuote = false
                }
            } else if comment > 0 {
                current.append(byte)
                if byte == 0x5C, index + 1 < input.count {
                    index += 1
                    current.append(input[index])
                } else if byte == 0x28 {
                    comment += 1
                } else if byte == 0x29 {
                    comment -= 1
                }
            } else {
                switch byte {
                case 0x22:
                    inQuote = true
                    current.append(byte)
                case 0x28:
                    comment = 1
                    current.append(byte)
                case 0x3C:
                    angle += 1
                    current.append(byte)
                case 0x3E:
                    angle = max(0, angle - 1)
                    current.append(byte)
                case 0x5B:
                    inLiteral = true
                    current.append(byte)
                case 0x5D:
                    inLiteral = false
                    current.append(byte)
                case 0x3A where angle == 0 && !inLiteral:
                    current.removeAll(keepingCapacity: true)
                case 0x2C where angle == 0, 0x3B where angle == 0:
                    segments.append(current)
                    current.removeAll(keepingCapacity: true)
                default:
                    current.append(byte)
                }
            }
            index += 1
        }
        segments.append(current)
        return segments
    }

    private static func parseMailbox(_ segment: [UInt8]) -> Mailbox? {
        var inQuote = false
        var open: Int?
        var close: Int?
        var index = 0
        while index < segment.count {
            let byte = segment[index]
            if inQuote {
                if byte == 0x5C {
                    index += 1
                } else if byte == 0x22 {
                    inQuote = false
                }
            } else if byte == 0x22 {
                inQuote = true
            } else if byte == 0x3C, open == nil {
                open = index
            } else if byte == 0x3E, open != nil, close == nil {
                close = index
            }
            index += 1
        }
        if let open, let close, close > open {
            let address = String(decoding: trimmed(segment[(open + 1)..<close]), as: UTF8.self)
            guard !address.isEmpty else { return nil }
            let name = displayName(trimmed(segment[0..<open]))
            return Mailbox(name: name, address: address)
        }
        var spec = segment[...]
        var comment: String?
        if let openParen = segment.firstIndex(of: 0x28), let closeParen = segment.lastIndex(of: 0x29),
            openParen < closeParen
        {
            let text = String(decoding: segment[(openParen + 1)..<closeParen], as: UTF8.self)
            comment = EncodedWordDecoder.decode(text)
            spec = segment[0..<openParen]
        }
        let address = String(decoding: trimmed(spec), as: UTF8.self)
        return address.isEmpty ? nil : Mailbox(name: comment, address: address)
    }

    private static func displayName(_ raw: ArraySlice<UInt8>) -> String? {
        var bytes = Array(raw)
        if bytes.first == 0x22, let last = bytes.lastIndex(of: 0x22), last > 0 {
            var inner: [UInt8] = []
            var escaped = false
            for byte in bytes[1..<last] {
                if escaped {
                    inner.append(byte)
                    escaped = false
                } else if byte == 0x5C {
                    escaped = true
                } else {
                    inner.append(byte)
                }
            }
            bytes = inner
        }
        guard !bytes.isEmpty else { return nil }
        return EncodedWordDecoder.decode(String(decoding: bytes, as: UTF8.self))
    }
}
