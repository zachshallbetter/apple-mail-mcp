/// RFC 2047 encoded-word decoding for unstructured header text.
public enum EncodedWordDecoder {
    /// Decodes every valid `=?charset?B|Q?text?=` word in `text` (RFC 2047 section 2).
    ///
    /// - Whitespace between two adjacent encoded words is dropped (section 6.2). Adjacent words with the
    ///   same charset are joined before decoding, so a multibyte character split across words survives.
    /// - A `*language` suffix on the charset is ignored (RFC 2231 section 5).
    /// - A malformed word (no terminator, characters outside the base64 alphabet, a bad `=XX` escape in
    ///   `Q` text, or an unknown encoding letter) is kept as literal text and never dropped.
    /// - An unknown charset decodes through ``CharsetDecoder``'s fallback.
    public static func decode(_ text: String) -> String {
        let input = Array(text.utf8)
        guard input.contains(0x3D) else { return text }
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        var pending: (charset: String, bytes: [UInt8])?
        var whitespace: [UInt8] = []

        func flush() {
            guard let word = pending else { return }
            output.append(contentsOf: CharsetDecoder.decode(word.bytes, charset: word.charset).text.utf8)
            pending = nil
        }

        var index = 0
        while index < input.count {
            let byte = input[index]
            if byte == 0x3D, let word = parseWord(input, at: index) {
                if pending != nil, pending?.charset.lowercased() == word.charset.lowercased() {
                    pending?.bytes.append(contentsOf: word.bytes)
                } else if pending != nil {
                    flush()
                    pending = (word.charset, word.bytes)
                } else {
                    output.append(contentsOf: whitespace)
                    pending = (word.charset, word.bytes)
                }
                whitespace.removeAll(keepingCapacity: true)
                index = word.end
            } else if isLinearWhitespace(byte) {
                whitespace.append(byte)
                index += 1
            } else {
                flush()
                output.append(contentsOf: whitespace)
                whitespace.removeAll(keepingCapacity: true)
                output.append(byte)
                index += 1
            }
        }
        flush()
        output.append(contentsOf: whitespace)
        return String(decoding: output, as: UTF8.self)
    }

    /// Parses one encoded word starting at `start` (which holds `=`), or nil if it is not a valid one.
    private static func parseWord(_ input: [UInt8], at start: Int) -> (charset: String, bytes: [UInt8], end: Int)? {
        let count = input.count
        guard start + 1 < count, input[start + 1] == 0x3F else { return nil }
        var cursor = start + 2
        let charsetStart = cursor
        while cursor < count, input[cursor] != 0x3F {
            if isLinearWhitespace(input[cursor]) || input[cursor] == carriageReturn || input[cursor] == lineFeed {
                return nil
            }
            cursor += 1
        }
        guard cursor < count, cursor > charsetStart else { return nil }
        var charsetBytes = input[charsetStart..<cursor]
        if let star = charsetBytes.firstIndex(of: 0x2A) { charsetBytes = charsetBytes[charsetBytes.startIndex..<star] }
        cursor += 1
        guard cursor + 1 < count, input[cursor + 1] == 0x3F else { return nil }
        let encoding = asciiLowercased(input[cursor])
        cursor += 2
        let textStart = cursor
        while cursor + 1 < count, input[cursor] != 0x3F {
            if isLinearWhitespace(input[cursor]) || input[cursor] == carriageReturn || input[cursor] == lineFeed {
                return nil
            }
            cursor += 1
        }
        guard cursor + 1 < count, input[cursor] == 0x3F, input[cursor + 1] == 0x3D else { return nil }
        let text = Array(input[textStart..<cursor])
        let decoded: [UInt8]
        switch encoding {
        case 0x62:
            guard isValidBase64Text(text) else { return nil }
            decoded = TransferDecoding.base64(text)
        case 0x71:
            guard isValidQText(text) else { return nil }
            decoded = TransferDecoding.decodeQuotedPrintable(text, underscoreIsSpace: true)
        default:
            return nil
        }
        return (String(decoding: charsetBytes, as: UTF8.self), decoded, cursor + 2)
    }

    /// Standard-alphabet base64, `=` only as trailing padding. Missing padding is accepted; a lone
    /// trailing character (6 bits) cannot encode a byte and is rejected.
    private static func isValidBase64Text(_ text: [UInt8]) -> Bool {
        var padding = 0
        var data = 0
        for byte in text {
            if byte == 0x3D {
                padding += 1
            } else if padding > 0 {
                return false
            } else if isStandardBase64(byte) {
                data += 1
            } else {
                return false
            }
        }
        return padding <= 2 && data % 4 != 1
    }

    private static func isStandardBase64(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2B, 0x2F: true
        default: false
        }
    }

    /// Every `=` must start a two-digit hex escape (RFC 2047 section 4.2 rule 1).
    private static func isValidQText(_ text: [UInt8]) -> Bool {
        var index = 0
        while index < text.count {
            if text[index] == 0x3D {
                guard index + 2 < text.count, hexValue(text[index + 1]) != nil, hexValue(text[index + 2]) != nil
                else { return false }
                index += 3
            } else {
                index += 1
            }
        }
        return true
    }
}
