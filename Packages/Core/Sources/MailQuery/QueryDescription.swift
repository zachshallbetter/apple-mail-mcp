extension QueryNode: CustomStringConvertible {
    /// Canonical query text. For any node the parser produces, `parse(node.description) == node`.
    ///
    /// Hand-built nodes that the parser cannot produce (an `and` or `or` with fewer than two children, a
    /// `freeText` that is not a bare word) are rendered as valid text but do not round-trip to themselves.
    public var description: String {
        render(in: .top)
    }

    private enum Context {
        case top
        case inAnd
        case inOr
        case inNot
    }

    private func render(in context: Context) -> String {
        switch self {
        case .term(let term):
            return term.description
        case .not(let node):
            return "-" + node.render(in: .inNot)
        case .and(let nodes):
            let text = nodes.map { $0.render(in: .inAnd) }.joined(separator: " ")
            return context == .inAnd || context == .inNot ? "(" + text + ")" : text
        case .or(let nodes):
            let text = nodes.map { $0.render(in: .inOr) }.joined(separator: " OR ")
            return context == .top ? text : "(" + text + ")"
        }
    }
}

extension Term: CustomStringConvertible {
    public var description: String {
        switch self {
        case .freeText(let text): return Self.isBareWord(text) ? text : Self.quoted(text)
        case .phrase(let text): return Self.quoted(text)
        case .from(let value): return "from:" + Self.value(value)
        case .to(let value): return "to:" + Self.value(value)
        case .cc(let value): return "cc:" + Self.value(value)
        case .subject(let value): return "subject:" + Self.value(value)
        case .hasAttachment: return "has:attachment"
        case .isUnread: return "is:unread"
        case .isRead: return "is:read"
        case .isFlagged: return "is:flagged"
        case .inMailbox(let value): return "in:" + Self.value(value)
        case .account(let value): return "account:" + Self.value(value)
        case .before(let date): return "before:" + date.description
        case .after(let date): return "after:" + date.description
        case .larger(let bytes): return "larger:" + String(bytes)
        case .smaller(let bytes): return "smaller:" + String(bytes)
        case .isJunk: return "is:junk"
        case .filename(let value): return "filename:" + Self.value(value)
        case .olderThan(let age): return "older_than:" + age.description
        case .newerThan(let age): return "newer_than:" + age.description
        case .list(let value): return "list:" + Self.value(value)
        case .isReplied: return "is:replied"
        case .isForwarded: return "is:forwarded"
        case .isUrgent: return "is:urgent"
        case .hasUnsubscribe: return "has:unsubscribe"
        case .category(let value): return "category:" + value
        case .isImportant: return "is:important"
        case .hasInvite: return "has:invite"
        }
    }

    private static func needsQuotes(_ text: String) -> Bool {
        text.isEmpty || text.contains { $0.isWhitespace || $0 == "(" || $0 == ")" || $0 == "\"" }
    }

    private static func value(_ text: String) -> String {
        needsQuotes(text) ? quoted(text) : text
    }

    private static func isBareWord(_ text: String) -> Bool {
        !needsQuotes(text) && !text.contains(":") && !text.hasPrefix("-") && text != "OR"
    }

    private static func quoted(_ text: String) -> String {
        var out = "\""
        for c in text {
            if c == "\"" || c == "\\" { out.append("\\") }
            out.append(c)
        }
        return out + "\""
    }
}
