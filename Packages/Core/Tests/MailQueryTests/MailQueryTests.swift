import Testing

@testable import MailQuery

// MARK: - Helpers

private func word(_ text: String) -> QueryNode { .term(.freeText(text)) }
private func date(_ y: Int, _ m: Int, _ d: Int) -> CalendarDate { CalendarDate(year: y, month: m, day: d)! }

private struct ValidCase: Sendable, CustomTestStringConvertible {
    let input: String
    let expected: QueryNode
    /// Expected canonical `description`.
    let canonical: String
    var testDescription: String { input }
}

private struct InvalidCase: Sendable, CustomTestStringConvertible {
    let input: String
    let error: QueryError
    var testDescription: String { input }
}

// MARK: - Valid queries (each operator positive, precedence, quoting)

private let validCases: [ValidCase] = [
    // free text
    ValidCase(input: "invoice", expected: word("invoice"), canonical: "invoice"),
    ValidCase(input: "e-mail", expected: word("e-mail"), canonical: "e-mail"),
    ValidCase(input: "or", expected: word("or"), canonical: "or"),
    // from: to: cc: subject:
    ValidCase(
        input: "from:alice@example.com", expected: .term(.from("alice@example.com")),
        canonical: "from:alice@example.com"),
    ValidCase(input: "FROM:Alice", expected: .term(.from("Alice")), canonical: "from:Alice"),
    ValidCase(input: "to:bob", expected: .term(.to("bob")), canonical: "to:bob"),
    ValidCase(input: "To:bob", expected: .term(.to("bob")), canonical: "to:bob"),
    ValidCase(input: "cc:carol", expected: .term(.cc("carol")), canonical: "cc:carol"),
    ValidCase(input: "CC:carol", expected: .term(.cc("carol")), canonical: "cc:carol"),
    ValidCase(input: "subject:report", expected: .term(.subject("report")), canonical: "subject:report"),
    ValidCase(
        input: "subject:\"quarterly report\"", expected: .term(.subject("quarterly report")),
        canonical: "subject:\"quarterly report\""),
    ValidCase(input: "from:\"Bob Smith\"", expected: .term(.from("Bob Smith")), canonical: "from:\"Bob Smith\""),
    ValidCase(input: "from:\"bob\"", expected: .term(.from("bob")), canonical: "from:bob"),
    // has: is:
    ValidCase(input: "has:attachment", expected: .term(.hasAttachment), canonical: "has:attachment"),
    ValidCase(input: "HAS:Attachment", expected: .term(.hasAttachment), canonical: "has:attachment"),
    ValidCase(input: "is:unread", expected: .term(.isUnread), canonical: "is:unread"),
    ValidCase(input: "is:read", expected: .term(.isRead), canonical: "is:read"),
    ValidCase(input: "Is:Flagged", expected: .term(.isFlagged), canonical: "is:flagged"),
    // in: account:
    ValidCase(input: "in:INBOX", expected: .term(.inMailbox("INBOX")), canonical: "in:INBOX"),
    ValidCase(input: "in:Work/Clients", expected: .term(.inMailbox("Work/Clients")), canonical: "in:Work/Clients"),
    ValidCase(
        input: "in:\"Sent Messages\"", expected: .term(.inMailbox("Sent Messages")),
        canonical: "in:\"Sent Messages\""),
    ValidCase(input: "account:iCloud", expected: .term(.account("iCloud")), canonical: "account:iCloud"),
    ValidCase(
        input: "account:\"Work Gmail\"", expected: .term(.account("Work Gmail")), canonical: "account:\"Work Gmail\""),
    // before: after: both separators, one-digit month and day
    ValidCase(input: "before:2024-03-05", expected: .term(.before(date(2024, 3, 5))), canonical: "before:2024-03-05"),
    ValidCase(input: "before:2024/03/05", expected: .term(.before(date(2024, 3, 5))), canonical: "before:2024-03-05"),
    ValidCase(input: "after:2024-3-5", expected: .term(.after(date(2024, 3, 5))), canonical: "after:2024-03-05"),
    ValidCase(input: "AFTER:2024/12/31", expected: .term(.after(date(2024, 12, 31))), canonical: "after:2024-12-31"),
    ValidCase(input: "after:2024-02-29", expected: .term(.after(date(2024, 2, 29))), canonical: "after:2024-02-29"),
    // larger: smaller: bytes, K, M (1024-based), either case
    ValidCase(input: "larger:500", expected: .term(.larger(500)), canonical: "larger:500"),
    ValidCase(input: "larger:5K", expected: .term(.larger(5_120)), canonical: "larger:5120"),
    ValidCase(input: "larger:5k", expected: .term(.larger(5_120)), canonical: "larger:5120"),
    ValidCase(input: "smaller:2M", expected: .term(.smaller(2_097_152)), canonical: "smaller:2097152"),
    ValidCase(input: "SMALLER:10m", expected: .term(.smaller(10_485_760)), canonical: "smaller:10485760"),
    ValidCase(input: "larger:0", expected: .term(.larger(0)), canonical: "larger:0"),
    // filename: older_than: newer_than: is:junk
    ValidCase(input: "filename:pdf", expected: .term(.filename("pdf")), canonical: "filename:pdf"),
    ValidCase(
        input: "filename:\"Q3 report\"", expected: .term(.filename("Q3 report")), canonical: "filename:\"Q3 report\""),
    ValidCase(
        input: "older_than:7d", expected: .term(.olderThan(Age(count: 7, unit: .day))), canonical: "older_than:7d"),
    ValidCase(
        input: "newer_than:2W", expected: .term(.newerThan(Age(count: 2, unit: .week))), canonical: "newer_than:2w"),
    ValidCase(
        input: "older_than:3m", expected: .term(.olderThan(Age(count: 3, unit: .month))), canonical: "older_than:3m"),
    ValidCase(
        input: "newer_than:1y", expected: .term(.newerThan(Age(count: 1, unit: .year))), canonical: "newer_than:1y"),
    ValidCase(input: "is:junk", expected: .term(.isJunk), canonical: "is:junk"),
    // phrases, quoting, escaping
    ValidCase(input: "\"hello world\"", expected: .term(.phrase("hello world")), canonical: "\"hello world\""),
    ValidCase(input: "\"hello\"", expected: .term(.phrase("hello")), canonical: "\"hello\""),
    ValidCase(input: "\"OR\"", expected: .term(.phrase("OR")), canonical: "\"OR\""),
    ValidCase(input: "\"a:b (c)\"", expected: .term(.phrase("a:b (c)")), canonical: "\"a:b (c)\""),
    ValidCase(input: "\"say \\\"hi\\\"\"", expected: .term(.phrase("say \"hi\"")), canonical: "\"say \\\"hi\\\"\""),
    ValidCase(input: "\"back\\\\slash\"", expected: .term(.phrase("back\\slash")), canonical: "\"back\\\\slash\""),
    ValidCase(input: "\"a\\b\"", expected: .term(.phrase("a\\b")), canonical: "\"a\\\\b\""),
    ValidCase(
        input: "subject:\"a (b) c:d\"", expected: .term(.subject("a (b) c:d")), canonical: "subject:\"a (b) c:d\""),
    ValidCase(input: "\"a\"b", expected: .and([.term(.phrase("a")), word("b")]), canonical: "\"a\" b"),
    // negation
    ValidCase(input: "-spam", expected: .not(word("spam")), canonical: "-spam"),
    ValidCase(input: "-from:bob", expected: .not(.term(.from("bob"))), canonical: "-from:bob"),
    ValidCase(input: "-\"two words\"", expected: .not(.term(.phrase("two words"))), canonical: "-\"two words\""),
    ValidCase(input: "--a", expected: .not(.not(word("a"))), canonical: "--a"),
    ValidCase(input: "-(a b)", expected: .not(.and([word("a"), word("b")])), canonical: "-(a b)"),
    ValidCase(input: "-(a OR b)", expected: .not(.or([word("a"), word("b")])), canonical: "-(a OR b)"),
    ValidCase(input: "-(a)", expected: .not(word("a")), canonical: "-a"),
    // implicit AND, OR, precedence: NOT > AND > OR
    ValidCase(input: "a b c", expected: .and([word("a"), word("b"), word("c")]), canonical: "a b c"),
    ValidCase(input: "a OR b", expected: .or([word("a"), word("b")]), canonical: "a OR b"),
    ValidCase(input: "a OR b OR c", expected: .or([word("a"), word("b"), word("c")]), canonical: "a OR b OR c"),
    ValidCase(input: "a or b", expected: .and([word("a"), word("or"), word("b")]), canonical: "a or b"),
    ValidCase(
        input: "a b OR c d", expected: .or([.and([word("a"), word("b")]), .and([word("c"), word("d")])]),
        canonical: "a b OR c d"),
    ValidCase(input: "-a b", expected: .and([.not(word("a")), word("b")]), canonical: "-a b"),
    ValidCase(input: "a OR -b", expected: .or([word("a"), .not(word("b"))]), canonical: "a OR -b"),
    ValidCase(
        input: "-a OR b c", expected: .or([.not(word("a")), .and([word("b"), word("c")])]), canonical: "-a OR b c"),
    // parentheses
    ValidCase(
        input: "(a OR b) c", expected: .and([.or([word("a"), word("b")]), word("c")]), canonical: "(a OR b) c"),
    ValidCase(
        input: "a OR (b OR c)", expected: .or([word("a"), .or([word("b"), word("c")])]), canonical: "a OR (b OR c)"),
    ValidCase(
        input: "x (a b)", expected: .and([word("x"), .and([word("a"), word("b")])]), canonical: "x (a b)"),
    ValidCase(input: "((a))", expected: word("a"), canonical: "a"),
    ValidCase(input: "(a)(b)", expected: .and([word("a"), word("b")]), canonical: "a b"),
    ValidCase(input: "  a   b  ", expected: .and([word("a"), word("b")]), canonical: "a b"),
    ValidCase(
        input: "from:alice (subject:report OR subject:invoice) -is:read has:attachment after:2024-01-01",
        expected: .and([
            .term(.from("alice")),
            .or([.term(.subject("report")), .term(.subject("invoice"))]),
            .not(.term(.isRead)),
            .term(.hasAttachment),
            .term(.after(date(2024, 1, 1))),
        ]),
        canonical: "from:alice (subject:report OR subject:invoice) -is:read has:attachment after:2024-01-01"),
]

@Test(arguments: validCases)
private func parsesValidQuery(_ testCase: ValidCase) throws {
    let node = try QueryParser.parse(testCase.input)
    #expect(node == testCase.expected)
    #expect(node.description == testCase.canonical)
}

@Test(arguments: validCases)
private func descriptionRoundTrips(_ testCase: ValidCase) throws {
    #expect(try QueryParser.parse(testCase.expected.description) == testCase.expected)
}

// MARK: - Invalid queries (each operator negative, structure errors)

private let invalidCases: [InvalidCase] = [
    // empty
    InvalidCase(input: "", error: .emptyQuery),
    InvalidCase(input: "   \t\n", error: .emptyQuery),
    // unknown operator: never free text
    InvalidCase(input: "foo:bar", error: .unknownOperator(name: "foo", position: 0)),
    InvalidCase(input: "older_than:7", error: .invalidAge(value: "7", position: 11)),
    InvalidCase(input: "older_than:d", error: .invalidAge(value: "d", position: 11)),
    InvalidCase(input: "newer_than:0d", error: .invalidAge(value: "0d", position: 11)),
    InvalidCase(input: "newer_than:7h", error: .invalidAge(value: "7h", position: 11)),
    InvalidCase(input: "newer_than:12345d", error: .invalidAge(value: "12345d", position: 11)),
    InvalidCase(input: "a Bar:x", error: .unknownOperator(name: "Bar", position: 2)),
    InvalidCase(input: "-label:work", error: .unknownOperator(name: "label", position: 1)),
    InvalidCase(input: ":x", error: .unknownOperator(name: "", position: 0)),
    InvalidCase(input: "10:30", error: .unknownOperator(name: "10", position: 0)),
    InvalidCase(input: "unread:true", error: .unknownOperator(name: "unread", position: 0)),
    // empty values
    InvalidCase(input: "from:", error: .emptyValue(operatorName: "from", position: 5)),
    InvalidCase(input: "To:", error: .emptyValue(operatorName: "to", position: 3)),
    InvalidCase(input: "a cc:", error: .emptyValue(operatorName: "cc", position: 5)),
    InvalidCase(input: "subject:\"\"", error: .emptyValue(operatorName: "subject", position: 8)),
    InvalidCase(input: "from: bob", error: .emptyValue(operatorName: "from", position: 5)),
    InvalidCase(input: "in:", error: .emptyValue(operatorName: "in", position: 3)),
    InvalidCase(input: "account:", error: .emptyValue(operatorName: "account", position: 8)),
    InvalidCase(input: "has:", error: .emptyValue(operatorName: "has", position: 4)),
    InvalidCase(input: "is:", error: .emptyValue(operatorName: "is", position: 3)),
    InvalidCase(input: "before:", error: .emptyValue(operatorName: "before", position: 7)),
    InvalidCase(input: "larger:", error: .emptyValue(operatorName: "larger", position: 7)),
    InvalidCase(input: "\"\"", error: .emptyValue(operatorName: nil, position: 0)),
    // has: is: invalid values
    InvalidCase(input: "has:video", error: .invalidValue(operatorName: "has", value: "video", position: 4)),
    InvalidCase(input: "is:starred", error: .invalidValue(operatorName: "is", value: "starred", position: 3)),
    InvalidCase(input: "x is:unreadd", error: .invalidValue(operatorName: "is", value: "unreadd", position: 5)),
    // dates
    InvalidCase(input: "before:2024-13-01", error: .invalidDate(value: "2024-13-01", position: 7)),
    InvalidCase(input: "before:2024-02-30", error: .invalidDate(value: "2024-02-30", position: 7)),
    InvalidCase(input: "after:2023-02-29", error: .invalidDate(value: "2023-02-29", position: 6)),
    InvalidCase(input: "after:1900-02-29", error: .invalidDate(value: "1900-02-29", position: 6)),
    InvalidCase(input: "after:2024-00-10", error: .invalidDate(value: "2024-00-10", position: 6)),
    InvalidCase(input: "after:20240101", error: .invalidDate(value: "20240101", position: 6)),
    InvalidCase(input: "after:24-01-01", error: .invalidDate(value: "24-01-01", position: 6)),
    InvalidCase(input: "after:2024/03-05", error: .invalidDate(value: "2024/03-05", position: 6)),
    InvalidCase(input: "after:2024-03", error: .invalidDate(value: "2024-03", position: 6)),
    InvalidCase(input: "after:2024-03-05-01", error: .invalidDate(value: "2024-03-05-01", position: 6)),
    InvalidCase(input: "before:yesterday", error: .invalidDate(value: "yesterday", position: 7)),
    InvalidCase(input: "before:\"2024-03-05 10:00\"", error: .invalidDate(value: "2024-03-05 10:00", position: 7)),
    // sizes
    InvalidCase(input: "larger:abc", error: .invalidSize(value: "abc", position: 7)),
    InvalidCase(input: "larger:K", error: .invalidSize(value: "K", position: 7)),
    InvalidCase(input: "larger:-5", error: .invalidSize(value: "-5", position: 7)),
    InvalidCase(input: "larger:1.5M", error: .invalidSize(value: "1.5M", position: 7)),
    InvalidCase(input: "smaller:5G", error: .invalidSize(value: "5G", position: 8)),
    InvalidCase(input: "smaller:5KB", error: .invalidSize(value: "5KB", position: 8)),
    InvalidCase(
        input: "larger:99999999999999999999",
        error: .invalidSize(value: "99999999999999999999", position: 7)),
    InvalidCase(
        input: "larger:9223372036854775807K",
        error: .invalidSize(value: "9223372036854775807K", position: 7)),
    // quotes
    InvalidCase(input: "\"abc", error: .unterminatedQuote(position: 0)),
    InvalidCase(input: "a from:\"abc", error: .unterminatedQuote(position: 7)),
    InvalidCase(input: "\"abc\\\"", error: .unterminatedQuote(position: 0)),
    // parentheses
    InvalidCase(input: "(a", error: .unbalancedParenthesis(position: 0)),
    InvalidCase(input: "((a)", error: .unbalancedParenthesis(position: 0)),
    InvalidCase(input: "a)", error: .unbalancedParenthesis(position: 1)),
    InvalidCase(input: ")(", error: .unbalancedParenthesis(position: 0)),
    InvalidCase(input: "(a))", error: .unbalancedParenthesis(position: 3)),
    // missing operands
    InvalidCase(input: "-", error: .missingOperand(position: 1)),
    InvalidCase(input: "a -", error: .missingOperand(position: 3)),
    InvalidCase(input: "- a", error: .missingOperand(position: 1)),
    InvalidCase(input: "-)", error: .missingOperand(position: 1)),
    InvalidCase(input: "a OR", error: .missingOperand(position: 4)),
    InvalidCase(input: "OR a", error: .missingOperand(position: 0)),
    InvalidCase(input: "a OR OR b", error: .missingOperand(position: 5)),
    InvalidCase(input: "(a OR)", error: .missingOperand(position: 5)),
    InvalidCase(input: "()", error: .missingOperand(position: 1)),
    InvalidCase(input: "a ( )", error: .missingOperand(position: 4)),
]

@Test(arguments: invalidCases)
private func rejectsInvalidQuery(_ testCase: InvalidCase) {
    do {
        let node = try QueryParser.parse(testCase.input)
        Issue.record("expected \(testCase.error), parsed \(node)")
    } catch {
        #expect(error == testCase.error)
    }
}

// MARK: - Limits

@Test func acceptsQueryAtLengthLimit() throws {
    let query = String(repeating: "a", count: QueryLimits.maxLength)
    #expect(try QueryParser.parse(query) == word(query))
}

@Test func rejectsQueryOverLengthLimit() {
    let query = String(repeating: "a", count: QueryLimits.maxLength + 1)
    #expect(throws: QueryError.queryTooLong(length: 2_001, limit: 2_000)) {
        try QueryParser.parse(query)
    }
}

@Test func lengthLimitCountsCharactersNotBytes() throws {
    let query = String(repeating: "é", count: QueryLimits.maxLength)
    #expect(try QueryParser.parse(query) == word(query))
}

@Test func acceptsGroupNestingAtLimit() throws {
    let depth = QueryLimits.maxDepth
    let query = String(repeating: "(", count: depth) + "a" + String(repeating: ")", count: depth)
    #expect(try QueryParser.parse(query) == word("a"))
}

@Test func rejectsGroupNestingOverLimit() {
    let depth = QueryLimits.maxDepth + 1
    let query = String(repeating: "(", count: depth) + "a" + String(repeating: ")", count: depth)
    #expect(throws: QueryError.nestingTooDeep(position: 32, limit: 32)) {
        try QueryParser.parse(query)
    }
}

@Test func negationCountsTowardNestingLimit() throws {
    var expected = word("a")
    for _ in 0..<QueryLimits.maxDepth { expected = .not(expected) }
    #expect(try QueryParser.parse(String(repeating: "-", count: QueryLimits.maxDepth) + "a") == expected)
    #expect(throws: QueryError.nestingTooDeep(position: 32, limit: 32)) {
        try QueryParser.parse(String(repeating: "-", count: QueryLimits.maxDepth + 1) + "a")
    }
    // 16 groups + 16 negations = 32 is allowed; one more is not.
    let mixed = String(repeating: "-(", count: 16) + "a" + String(repeating: ")", count: 16)
    #expect(throws: Never.self) { try QueryParser.parse(mixed) }
    #expect(throws: QueryError.nestingTooDeep(position: 32, limit: 32)) {
        try QueryParser.parse("-" + mixed)
    }
}

// MARK: - CalendarDate

@Test(arguments: [(2024, 2, 29), (2000, 2, 29), (1, 1, 1), (9999, 12, 31)])
private func calendarDateAcceptsRealDates(_ parts: (Int, Int, Int)) {
    #expect(CalendarDate(year: parts.0, month: parts.1, day: parts.2) != nil)
}

@Test(arguments: [(2023, 2, 29), (1900, 2, 29), (2024, 4, 31), (2024, 0, 1), (2024, 13, 1), (0, 1, 1), (10_000, 1, 1)])
private func calendarDateRejectsImpossibleDates(_ parts: (Int, Int, Int)) {
    #expect(CalendarDate(year: parts.0, month: parts.1, day: parts.2) == nil)
}

@Test func calendarDateDescriptionIsPaddedAndOrdered() {
    #expect(date(5, 3, 7).description == "0005-03-07")
    #expect(date(2024, 3, 5) < date(2024, 3, 6))
    #expect(date(2023, 12, 31) < date(2024, 1, 1))
}

// MARK: - Round-trip property over generated trees

private struct SeededGenerator {
    var state: UInt64

    mutating func next(_ bound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(bound))
    }
}

private let awkwardValues = [
    "alice", "bob smith", "a\"b", "x(y)", "c:d", "back\\slash", " lead", "OR", "-dash", "tab\there", "ünï", "trail\\",
    "a\\\"b",
]
private let bareWords = ["invoice", "e-mail", "report2024", "ünïcode", "or", "a"]

private func generate(_ rng: inout SeededGenerator, depth: Int) -> QueryNode {
    let kind = depth <= 0 ? 2 : rng.next(4)
    switch kind {
    case 0:
        let count = 2 + rng.next(3)
        return .and((0..<count).map { _ in generate(&rng, depth: depth - 1) })
    case 1:
        let count = 2 + rng.next(3)
        return .or((0..<count).map { _ in generate(&rng, depth: depth - 1) })
    case 3:
        return .not(generate(&rng, depth: depth - 1))
    default:
        return .term(generateTerm(&rng))
    }
}

private func generateTerm(_ rng: inout SeededGenerator) -> Term {
    let value = awkwardValues[rng.next(awkwardValues.count)]
    switch rng.next(16) {
    case 0: return .freeText(bareWords[rng.next(bareWords.count)])
    case 1: return .phrase(value)
    case 2: return .from(value)
    case 3: return .to(value)
    case 4: return .cc(value)
    case 5: return .subject(value)
    case 6: return .hasAttachment
    case 7: return .isUnread
    case 8: return .isRead
    case 9: return .isFlagged
    case 10: return .inMailbox(value)
    case 11: return .account(value)
    case 12: return .before(date(1 + rng.next(9999), 1 + rng.next(12), 1 + rng.next(28)))
    case 13: return .after(date(1 + rng.next(9999), 1 + rng.next(12), 1 + rng.next(28)))
    case 14: return .larger(rng.next(1_000_000_000))
    default: return .smaller(rng.next(1_000_000_000))
    }
}

@Test func descriptionRoundTripsForGeneratedTrees() throws {
    var rng = SeededGenerator(state: 42)
    for _ in 0..<2_000 {
        let node = generate(&rng, depth: 4)
        let text = node.description
        #expect(try QueryParser.parse(text) == node, "text: \(text)")
    }
}

@Test func descriptionIsStableAcrossReparse() throws {
    var rng = SeededGenerator(state: 7)
    for _ in 0..<500 {
        let text = generate(&rng, depth: 4).description
        #expect(try QueryParser.parse(text).description == text)
    }
}
