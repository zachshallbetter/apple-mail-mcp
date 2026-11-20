/// HTML to plain text by tag stripping and entity decoding. Nothing is rendered, and nothing is
/// fetched: images, stylesheets, scripts and links are never loaded or followed.
///
/// Rules:
/// - Tags are dropped. `<script>` and `<style>` elements are dropped with their content, and so are
///   comments, doctypes and processing instructions. A `<title>` element is dropped when it is closed.
/// - `<br>` ends a line; paragraph, heading, list, table and quote boundaries end a block; `<div>`, `<tr>`,
///   `<li>` and similar end a line; table cells are separated by a space. `<pre>` keeps its whitespace.
/// - Elsewhere runs of whitespace collapse to one space, and no leading or trailing whitespace remains.
/// - Character references are decoded: decimal and hexadecimal numeric references, and the named
///   entities in ``namedEntities``. An unrecognized reference is left as written.
/// - A `<` that does not begin a tag is kept as text. Tag attributes are not parsed, so a `>` inside a
///   quoted attribute value ends the tag early.
/// - Time is linear in the input size.
public enum HTMLToText {
    /// Converts HTML source to plain text.
    public static func convert(_ html: String) -> String {
        var converter = Converter(Array(html.unicodeScalars))
        converter.run()
        return String(converter.output)
    }

    /// The named character references decoded by ``convert(_:)`` (a subset of the HTML 5 table).
    public static let namedEntities: [String: UInt32] = [
        "amp": 0x26, "lt": 0x3C, "gt": 0x3E, "quot": 0x22, "apos": 0x27, "nbsp": 0x20, "copy": 0xA9,
        "reg": 0xAE, "trade": 0x2122, "hellip": 0x2026, "mdash": 0x2014, "ndash": 0x2013, "lsquo": 0x2018,
        "rsquo": 0x2019, "ldquo": 0x201C, "rdquo": 0x201D, "sbquo": 0x201A, "bdquo": 0x201E, "bull": 0x2022,
        "middot": 0xB7, "euro": 0x20AC, "pound": 0xA3, "yen": 0xA5, "cent": 0xA2, "sect": 0xA7, "deg": 0xB0,
        "plusmn": 0xB1, "times": 0xD7, "divide": 0xF7, "laquo": 0xAB, "raquo": 0xBB, "iexcl": 0xA1,
        "iquest": 0xBF, "para": 0xB6, "frac12": 0xBD, "frac14": 0xBC, "frac34": 0xBE, "larr": 0x2190,
        "rarr": 0x2192, "uarr": 0x2191, "darr": 0x2193, "check": 0x2713, "dagger": 0x2020, "ensp": 0x20,
        "emsp": 0x20, "thinsp": 0x20, "zwnj": 0x200C, "zwj": 0x200D, "shy": 0xAD, "agrave": 0xE0,
        "aacute": 0xE1, "acirc": 0xE2, "atilde": 0xE3, "auml": 0xE4, "aring": 0xE5, "aelig": 0xE6,
        "ccedil": 0xE7, "egrave": 0xE8, "eacute": 0xE9, "ecirc": 0xEA, "euml": 0xEB, "igrave": 0xEC,
        "iacute": 0xED, "icirc": 0xEE, "iuml": 0xEF, "ntilde": 0xF1, "ograve": 0xF2, "oacute": 0xF3,
        "ocirc": 0xF4, "otilde": 0xF5, "ouml": 0xF6, "oslash": 0xF8, "ugrave": 0xF9, "uacute": 0xFA,
        "ucirc": 0xFB, "uuml": 0xFC, "yacute": 0xFD, "szlig": 0xDF, "Agrave": 0xC0, "Aacute": 0xC1,
        "Acirc": 0xC2, "Atilde": 0xC3, "Auml": 0xC4, "Aring": 0xC5, "AElig": 0xC6, "Ccedil": 0xC7,
        "Egrave": 0xC8, "Eacute": 0xC9, "Ecirc": 0xCA, "Euml": 0xCB, "Igrave": 0xCC, "Iacute": 0xCD,
        "Icirc": 0xCE, "Iuml": 0xCF, "Ntilde": 0xD1, "Ograve": 0xD2, "Oacute": 0xD3, "Ocirc": 0xD4,
        "Otilde": 0xD5, "Ouml": 0xD6, "Oslash": 0xD8, "Ugrave": 0xD9, "Uacute": 0xDA, "Ucirc": 0xDB,
        "Uuml": 0xDC, "Yacute": 0xDD,
    ]

    private struct Converter {
        let input: [Unicode.Scalar]
        var output = String.UnicodeScalarView()
        var index = 0
        var pendingSpace = false
        var pendingNewlines = 0
        var preDepth = 0
        var nextGreaterThan: Int?
        var greaterThanScanned = 0
        var titleHasNoClose = false

        init(_ input: [Unicode.Scalar]) { self.input = input }

        mutating func run() {
            while index < input.count {
                let scalar = input[index]
                switch scalar {
                case "<":
                    if !consumeTag() {
                        emit("<")
                        index += 1
                    }
                case "&":
                    consumeReference()
                case " ", "\t", "\n", "\r", "\u{0C}":
                    index += 1
                    if preDepth > 0 {
                        if scalar != "\r" { emit(scalar) }
                    } else {
                        pendingSpace = true
                    }
                default:
                    emit(scalar)
                    index += 1
                }
            }
        }

        mutating func emit(_ scalar: Unicode.Scalar) {
            if !output.isEmpty {
                if pendingNewlines > 0 {
                    for _ in 0..<min(pendingNewlines, 2) { output.append("\n") }
                } else if pendingSpace {
                    output.append(" ")
                }
            }
            pendingNewlines = 0
            pendingSpace = false
            output.append(scalar)
        }

        mutating func breakBlock(_ lines: Int) {
            pendingNewlines = max(pendingNewlines, lines)
            pendingSpace = false
        }

        /// The index of the first `>` at or after `from`. Monotonic, so total scanning is linear.
        mutating func firstGreaterThan(from: Int) -> Int? {
            if let known = nextGreaterThan, known >= from { return known }
            if greaterThanScanned > input.count { return nil }
            var cursor = max(from, greaterThanScanned)
            while cursor < input.count {
                if input[cursor] == ">" {
                    nextGreaterThan = cursor
                    greaterThanScanned = cursor
                    return cursor
                }
                cursor += 1
            }
            greaterThanScanned = input.count + 1
            nextGreaterThan = nil
            return nil
        }

        /// Handles input at a `<`. Returns false if it is not markup, so the caller keeps it as text.
        mutating func consumeTag() -> Bool {
            let count = input.count
            var cursor = index + 1
            guard cursor < count else { return false }
            if input[cursor] == "!" {
                if matches("<!--", at: index) {
                    index = find("-->", from: index + 4).map { $0 + 3 } ?? count
                    return true
                }
                return skipToGreaterThan()
            }
            if input[cursor] == "?" { return skipToGreaterThan() }
            var closing = false
            if input[cursor] == "/" {
                closing = true
                cursor += 1
            }
            guard cursor < count, isLetter(input[cursor]) else { return false }
            var name = ""
            while cursor < count, isLetter(input[cursor]) || isDigit(input[cursor]) {
                name.unicodeScalars.append(lowercased(input[cursor]))
                cursor += 1
            }
            guard let end = firstGreaterThan(from: cursor) else { return false }
            index = end + 1
            apply(tag: name, closing: closing)
            return true
        }

        mutating func skipToGreaterThan() -> Bool {
            guard let end = firstGreaterThan(from: index + 1) else { return false }
            index = end + 1
            return true
        }

        mutating func apply(tag name: String, closing: Bool) {
            switch name {
            case "script", "style":
                if !closing { skipElement(name, dropRestIfUnclosed: true) }
            case "title":
                if !closing, !titleHasNoClose {
                    if !skipElement(name, dropRestIfUnclosed: false) { titleHasNoClose = true }
                }
            case "br":
                pendingNewlines = min(pendingNewlines + 1, 2)
                pendingSpace = false
            case "p", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "table", "blockquote", "hr", "section":
                breakBlock(2)
            case "pre":
                breakBlock(2)
                preDepth = closing ? max(0, preDepth - 1) : preDepth + 1
            case "div", "tr", "li", "dt", "dd", "header", "footer", "article", "form", "address":
                breakBlock(1)
            case "td", "th":
                if !closing { pendingSpace = true }
            default:
                break
            }
        }

        /// Skips from just after an opening tag past its closing tag. Returns false if no closing tag exists;
        /// the input is then consumed to its end if `dropRestIfUnclosed`, and left in place otherwise.
        @discardableResult
        mutating func skipElement(_ name: String, dropRestIfUnclosed: Bool) -> Bool {
            if let close = find("</\(name)", from: index, caseInsensitive: true) {
                index = firstGreaterThan(from: close).map { $0 + 1 } ?? input.count
                return true
            }
            if dropRestIfUnclosed { index = input.count }
            return false
        }

        mutating func consumeReference() {
            let count = input.count
            let limit = min(count, index + 34)
            var cursor = index + 1
            while cursor < limit, input[cursor] != ";", input[cursor] != "&", input[cursor] != "<",
                !input[cursor].properties.isWhitespace
            {
                cursor += 1
            }
            guard cursor < limit, input[cursor] == ";", cursor > index + 1,
                let scalar = decodeReference(input[(index + 1)..<cursor])
            else {
                emit("&")
                index += 1
                return
            }
            emit(scalar)
            index = cursor + 1
        }

        func decodeReference(_ body: ArraySlice<Unicode.Scalar>) -> Unicode.Scalar? {
            if body.first == "#" {
                var digits = body.dropFirst()
                var radix: UInt32 = 10
                if let first = digits.first, first == "x" || first == "X" {
                    radix = 16
                    digits = digits.dropFirst()
                }
                guard !digits.isEmpty, digits.count <= 8 else { return nil }
                var value: UInt32 = 0
                for digit in digits {
                    guard let number = Self.digitValue(digit), number < radix else { return nil }
                    value = value * radix + number
                }
                if value >= 0x80, value <= 0x9F { return Unicode.Scalar(Self.c1Replacement[Int(value) - 0x80]) }
                return Unicode.Scalar(value) ?? "\u{FFFD}"
            }
            var name = ""
            name.unicodeScalars.append(contentsOf: body)
            return HTMLToText.namedEntities[name].flatMap { Unicode.Scalar($0) }
        }

        static func digitValue(_ scalar: Unicode.Scalar) -> UInt32? {
            switch scalar.value {
            case 0x30...0x39: scalar.value - 0x30
            case 0x41...0x46: scalar.value - 0x41 + 10
            case 0x61...0x66: scalar.value - 0x61 + 10
            default: nil
            }
        }

        /// HTML maps numeric references 0x80-0x9F to Windows-1252 characters.
        static let c1Replacement: [UInt32] = [
            0x20AC, 0x81, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152,
            0x8D, 0x017D, 0x8F, 0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122,
            0x0161, 0x203A, 0x0153, 0x9D, 0x017E, 0x0178,
        ]

        func isLetter(_ scalar: Unicode.Scalar) -> Bool {
            (scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A)
        }

        func isDigit(_ scalar: Unicode.Scalar) -> Bool { scalar.value >= 0x30 && scalar.value <= 0x39 }

        func lowercased(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
            scalar.value >= 0x41 && scalar.value <= 0x5A ? Unicode.Scalar(scalar.value + 0x20) ?? scalar : scalar
        }

        func matches(_ pattern: String, at start: Int, caseInsensitive: Bool = false) -> Bool {
            var cursor = start
            for expected in pattern.unicodeScalars {
                guard cursor < input.count else { return false }
                let actual = caseInsensitive ? lowercased(input[cursor]) : input[cursor]
                if actual != expected { return false }
                cursor += 1
            }
            return true
        }

        func find(_ pattern: String, from start: Int, caseInsensitive: Bool = false) -> Int? {
            let first = pattern.unicodeScalars.first
            var cursor = start
            while cursor < input.count {
                if (caseInsensitive ? lowercased(input[cursor]) : input[cursor]) == first,
                    matches(pattern, at: cursor, caseInsensitive: caseInsensitive)
                {
                    return cursor
                }
                cursor += 1
            }
            return nil
        }
    }
}
