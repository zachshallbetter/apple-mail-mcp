struct Token: Equatable {
    enum Kind: Equatable {
        case leftParen
        case rightParen
        case minus
        case or
        case term(Term)
    }

    let kind: Kind
    let position: Int
}

/// Splits query text into tokens and builds terms. All value validation happens here.
struct QueryLexer {
    private let chars: [Character]

    init(_ text: String) {
        chars = Array(text)
    }

    func tokenize() throws(QueryError) -> [Token] {
        var tokens: [Token] = []
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace {
                i += 1
            } else if c == "(" {
                tokens.append(Token(kind: .leftParen, position: i))
                i += 1
            } else if c == ")" {
                tokens.append(Token(kind: .rightParen, position: i))
                i += 1
            } else if c == "-" {
                // A leading `-` negates the next token; it must touch it.
                guard i + 1 < chars.count, !chars[i + 1].isWhitespace else {
                    throw QueryError.missingOperand(position: i + 1)
                }
                tokens.append(Token(kind: .minus, position: i))
                i += 1
            } else if c == "\"" {
                let (text, next) = try readQuoted(at: i)
                guard !text.isEmpty else { throw QueryError.emptyValue(operatorName: nil, position: i) }
                tokens.append(Token(kind: .term(.phrase(text)), position: i))
                i = next
            } else {
                let (token, next) = try readWord(at: i)
                tokens.append(token)
                i = next
            }
        }
        return tokens
    }

    private func isDelimiter(_ c: Character) -> Bool {
        c.isWhitespace || c == "(" || c == ")" || c == "\""
    }

    /// Reads a quoted string starting at the opening quote. `\"` and `\\` are escapes; any other
    /// backslash is literal. Returns the text and the offset after the closing quote.
    private func readQuoted(at start: Int) throws(QueryError) -> (String, Int) {
        var text = ""
        var j = start + 1
        while j < chars.count {
            let c = chars[j]
            if c == "\\", j + 1 < chars.count, chars[j + 1] == "\"" || chars[j + 1] == "\\" {
                text.append(chars[j + 1])
                j += 2
            } else if c == "\"" {
                return (text, j + 1)
            } else {
                text.append(c)
                j += 1
            }
        }
        throw QueryError.unterminatedQuote(position: start)
    }

    private func readWord(at start: Int) throws(QueryError) -> (Token, Int) {
        var j = start
        while j < chars.count, !isDelimiter(chars[j]) { j += 1 }
        let word = Array(chars[start..<j])

        guard let colon = word.firstIndex(of: ":") else {
            let text = String(word)
            // `OR` is an operator only in upper case, as in Gmail; `or` is free text.
            return (Token(kind: text == "OR" ? .or : .term(.freeText(text)), position: start), j)
        }

        let name = String(word[..<colon])
        let key = name.lowercased()
        guard Self.operators.contains(key) else {
            throw QueryError.unknownOperator(name: name, position: start)
        }

        let value: String
        let valuePosition: Int
        var next = j
        if colon == word.count - 1, j < chars.count, chars[j] == "\"" {
            (value, next) = try readQuoted(at: j)
            valuePosition = j
        } else {
            value = String(word[(colon + 1)...])
            valuePosition = start + colon + 1
        }
        guard !value.isEmpty else {
            throw QueryError.emptyValue(operatorName: key, position: valuePosition)
        }
        let term = try Self.makeTerm(operatorName: key, value: value, position: valuePosition)
        return (Token(kind: .term(term), position: start), next)
    }

    private static let operators: Set<String> = [
        "from", "to", "cc", "subject", "has", "is", "in", "account", "before", "after", "larger", "smaller",
        "filename", "older_than", "newer_than", "list", "category",
    ]

    /// Mail's category names, as `category:` takes them.
    static let categories: Set<String> = ["primary", "transactions", "updates", "promotions"]

    private static func makeTerm(operatorName: String, value: String, position: Int) throws(QueryError) -> Term {
        switch operatorName {
        case "from": return .from(value)
        case "to": return .to(value)
        case "cc": return .cc(value)
        case "subject": return .subject(value)
        case "in": return .inMailbox(value)
        case "account": return .account(value)
        case "has":
            switch value.lowercased() {
            case "attachment": return .hasAttachment
            case "unsubscribe": return .hasUnsubscribe
            case "invite": return .hasInvite
            default: throw QueryError.invalidValue(operatorName: operatorName, value: value, position: position)
            }
        case "is":
            switch value.lowercased() {
            case "unread": return .isUnread
            case "read": return .isRead
            case "flagged": return .isFlagged
            case "junk": return .isJunk
            case "replied": return .isReplied
            case "forwarded": return .isForwarded
            case "urgent": return .isUrgent
            case "important": return .isImportant
            default:
                throw QueryError.invalidValue(operatorName: operatorName, value: value, position: position)
            }
        case "before": return .before(try parseDate(value, position: position))
        case "after": return .after(try parseDate(value, position: position))
        case "larger": return .larger(try parseSize(value, position: position))
        case "smaller": return .smaller(try parseSize(value, position: position))
        case "filename": return .filename(value)
        case "list": return .list(value)
        case "category":
            guard categories.contains(value.lowercased()) else {
                throw QueryError.invalidValue(operatorName: operatorName, value: value, position: position)
            }
            return .category(value.lowercased())
        case "older_than": return .olderThan(try parseAge(value, position: position))
        case "newer_than": return .newerThan(try parseAge(value, position: position))
        default:
            throw QueryError.unknownOperator(name: operatorName, position: position)
        }
    }

    private static func isASCIIDigit(_ c: Character) -> Bool {
        guard let v = c.asciiValue else { return false }
        return v >= 48 && v <= 57
    }

    /// `YYYY-MM-DD` or `YYYY/MM/DD` (one separator style per date); month and day may be one digit.
    private static func parseDate(_ value: String, position: Int) throws(QueryError) -> CalendarDate {
        let separator: Character = value.contains("-") ? "-" : "/"
        let parts = value.split(separator: separator, omittingEmptySubsequences: false)
        guard !(value.contains("-") && value.contains("/")),
            parts.count == 3,
            parts[0].count == 4,
            (1...2).contains(parts[1].count), (1...2).contains(parts[2].count),
            parts.allSatisfy({ $0.allSatisfy(isASCIIDigit) }),
            let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
            let date = CalendarDate(year: year, month: month, day: day)
        else {
            throw QueryError.invalidDate(value: value, position: position)
        }
        return date
    }

    /// Digits and one unit, `d` `w` `m` (months) or `y`, either case: `7d`, `2W`. At most 9999 of a unit.
    private static func parseAge(_ value: String, position: Int) throws(QueryError) -> Age {
        guard let last = value.last, let unit = Age.Unit(rawValue: Character(last.lowercased())) else {
            throw QueryError.invalidAge(value: value, position: position)
        }
        let digits = value.dropLast()
        guard !digits.isEmpty, digits.count <= 4, digits.allSatisfy(isASCIIDigit), let count = Int(digits), count > 0
        else { throw QueryError.invalidAge(value: value, position: position) }
        return Age(count: count, unit: unit)
    }

    /// Digits with an optional `K` or `M` suffix, 1024-based: `5K` is 5,120 bytes, `2M` is 2,097,152.
    private static func parseSize(_ value: String, position: Int) throws(QueryError) -> Int {
        var digits = Substring(value)
        var multiplier = 1
        if let last = value.last, last == "k" || last == "K" {
            multiplier = 1024
            digits = digits.dropLast()
        } else if let last = value.last, last == "m" || last == "M" {
            multiplier = 1_048_576
            digits = digits.dropLast()
        }
        guard !digits.isEmpty, digits.allSatisfy(isASCIIDigit), let base = Int(digits) else {
            throw QueryError.invalidSize(value: value, position: position)
        }
        let (bytes, overflow) = base.multipliedReportingOverflow(by: multiplier)
        guard !overflow else { throw QueryError.invalidSize(value: value, position: position) }
        return bytes
    }
}
