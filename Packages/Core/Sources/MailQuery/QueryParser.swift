/// Parses the Gmail-style query language (docs/PRD.md section 5) into a `QueryNode`.
///
/// Grammar, loosest binding first:
///
///     query := and ( "OR" and )*
///     and   := unary+                       implicit AND
///     unary := "-" unary | "(" query ")" | term
///
/// Decisions worth knowing:
/// - Operator names are case-insensitive; values keep their case. `OR` is an operator only in upper case.
/// - A word containing a colon must start with a known operator; `foo:bar` is `unknownOperator`, never free
///   text. Quote it (`"foo:bar"`) to search for it literally.
/// - The value must follow the colon directly (`from:bob`, `from:"Bob Smith"`); `from: bob` is `emptyValue`.
/// - A `-` negates only when it touches the next token. A bare `-` is `missingOperand`.
/// - Inside quotes, `\"` and `\\` are escapes; any other backslash is literal.
/// - An empty or whitespace-only query is `QueryError.emptyQuery`.
public enum QueryParser {
    public static func parse(_ text: String) throws(QueryError) -> QueryNode {
        let lexer = QueryLexer(text)
        let length = text.count
        guard length <= QueryLimits.maxLength else {
            throw QueryError.queryTooLong(length: length, limit: QueryLimits.maxLength)
        }
        let tokens = try lexer.tokenize()
        guard !tokens.isEmpty else { throw QueryError.emptyQuery }

        var state = ParserState(tokens: tokens, endPosition: length)
        let node = try state.parseOr(depth: 0)
        if let stray = state.peek {
            throw QueryError.unbalancedParenthesis(position: stray.position)
        }
        return node
    }
}

private struct ParserState {
    let tokens: [Token]
    let endPosition: Int
    var index = 0

    init(tokens: [Token], endPosition: Int) {
        self.tokens = tokens
        self.endPosition = endPosition
    }

    var peek: Token? { index < tokens.count ? tokens[index] : nil }

    /// `depth` counts the enclosing groups and negations; zero means top level.
    mutating func parseOr(depth: Int) throws(QueryError) -> QueryNode {
        var parts = [try parseAnd(depth: depth)]
        while peek?.kind == .or {
            index += 1
            parts.append(try parseAnd(depth: depth))
        }
        return parts.count == 1 ? parts[0] : .or(parts)
    }

    private mutating func parseAnd(depth: Int) throws(QueryError) -> QueryNode {
        var parts: [QueryNode] = []
        while let token = peek, token.kind != .or, token.kind != .rightParen {
            parts.append(try parseUnary(depth: depth))
        }
        if parts.isEmpty {
            if let token = peek, token.kind == .rightParen, depth == 0 {
                throw QueryError.unbalancedParenthesis(position: token.position)
            }
            throw QueryError.missingOperand(position: peek?.position ?? endPosition)
        }
        return parts.count == 1 ? parts[0] : .and(parts)
    }

    private mutating func parseUnary(depth: Int) throws(QueryError) -> QueryNode {
        guard let token = peek, token.kind != .or, token.kind != .rightParen else {
            throw QueryError.missingOperand(position: peek?.position ?? endPosition)
        }
        index += 1
        switch token.kind {
        case .minus:
            try checkDepth(depth, at: token)
            return .not(try parseUnary(depth: depth + 1))
        case .leftParen:
            try checkDepth(depth, at: token)
            let inner = try parseOr(depth: depth + 1)
            guard let close = peek, close.kind == .rightParen else {
                throw QueryError.unbalancedParenthesis(position: token.position)
            }
            index += 1
            return inner
        case .term(let term):
            return .term(term)
        case .or, .rightParen:
            throw QueryError.missingOperand(position: token.position)
        }
    }

    private func checkDepth(_ depth: Int, at token: Token) throws(QueryError) {
        guard depth < QueryLimits.maxDepth else {
            throw QueryError.nestingTooDeep(position: token.position, limit: QueryLimits.maxDepth)
        }
    }
}
