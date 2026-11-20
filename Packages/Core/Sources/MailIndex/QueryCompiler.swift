import Foundation
import GRDB
import MailModel
import MailQuery

/// A MailQuery AST compiled to a SQL boolean expression over `messages m`.
///
/// The SQL text is built only from fixed fragments. Every value from the query travels in
/// ``arguments`` and is bound by SQLite. Full-text values are bound as one quoted FTS5 phrase each,
/// so FTS5 query operators in a value are text, not syntax.
struct CompiledQuery: Sendable {
    var whereSQL: String
    var arguments: [DatabaseValue]
    /// FTS5 expression over the positive text terms, used for bm25 ranking. Nil if the query has none.
    var rankMatch: String?
}

struct QueryCompiler: Sendable {
    /// Time zone that decides where `before:` and `after:` days begin.
    var timeZone: TimeZone
    /// The moment `older_than:` and `newer_than:` count back from.
    var now: @Sendable () -> Date = { Date() }

    func compile(_ node: QueryNode) throws(MailServiceError) -> CompiledQuery {
        var arguments: [DatabaseValue] = []
        var rankTerms: [String] = []
        let sql = try render(node, positive: true, arguments: &arguments, rankTerms: &rankTerms)
        return CompiledQuery(
            whereSQL: sql, arguments: arguments,
            rankMatch: rankTerms.isEmpty ? nil : rankTerms.joined(separator: " OR "))
    }

    /// A string as a single FTS5 phrase: quoted, with embedded quotes doubled. FTS5 reads its query as a
    /// C string, so a NUL would end it early and fail the whole search; it separates words like a space.
    static func phrase(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\"", with: "\"\"").replacingOccurrences(of: "\0", with: " ") + "\""
    }

    private func render(
        _ node: QueryNode, positive: Bool, arguments: inout [DatabaseValue], rankTerms: inout [String]
    ) throws(MailServiceError) -> String {
        switch node {
        case .and(let children):
            var parts: [String] = []
            for child in children {
                parts.append(try render(child, positive: positive, arguments: &arguments, rankTerms: &rankTerms))
            }
            return "(" + parts.joined(separator: " AND ") + ")"
        case .or(let children):
            var parts: [String] = []
            for child in children {
                parts.append(try render(child, positive: positive, arguments: &arguments, rankTerms: &rankTerms))
            }
            return "(" + parts.joined(separator: " OR ") + ")"
        case .not(let child):
            return "(NOT "
                + (try render(child, positive: !positive, arguments: &arguments, rankTerms: &rankTerms)) + ")"
        case .term(let term):
            return try render(term, positive: positive, arguments: &arguments, rankTerms: &rankTerms)
        }
    }

    private func render(
        _ term: Term, positive: Bool, arguments: inout [DatabaseValue], rankTerms: inout [String]
    ) throws(MailServiceError) -> String {
        switch term {
        case .freeText(let text), .phrase(let text):
            let match = Self.phrase(text)
            arguments.append(match.databaseValue)
            if positive { rankTerms.append(match) }
            return "m.rid IN (SELECT rowid FROM message_fts WHERE message_fts MATCH ?)"
        case .subject(let text):
            let match = "subject : " + Self.phrase(text)
            arguments.append(match.databaseValue)
            if positive { rankTerms.append(match) }
            return "m.rid IN (SELECT rowid FROM message_fts WHERE message_fts MATCH ?)"
        case .from(let text): return substring(text, column: "from_text", arguments: &arguments)
        case .to(let text): return substring(text, column: "to_text", arguments: &arguments)
        case .cc(let text): return substring(text, column: "cc_text", arguments: &arguments)
        case .hasAttachment: return "m.has_attachments = 1"
        case .isUnread: return "m.read = 0"
        case .isRead: return "m.read = 1"
        case .isFlagged: return "m.flagged = 1"
        case .inMailbox(let value):
            arguments.append(contentsOf: [value.databaseValue, value.databaseValue])
            return """
                EXISTS (SELECT 1 FROM message_mailboxes mm JOIN mailboxes mb ON mb.id = mm.mailbox_id \
                WHERE mm.message_rid = m.rid AND (mb.id = ? OR lower(mb.path) = lower(?)))
                """
        case .account(let value):
            arguments.append(contentsOf: [value.databaseValue, value.databaseValue])
            return "(m.account_id = ? OR m.account_id IN (SELECT id FROM accounts WHERE lower(name) = lower(?)))"
        case .before(let date):
            arguments.append(try startOfDay(date).databaseValue)
            return "m.date_received < ?"
        case .after(let date):
            arguments.append(try startOfDay(date).databaseValue)
            return "m.date_received >= ?"
        case .larger(let bytes):
            arguments.append(bytes.databaseValue)
            return "m.size > ?"
        case .smaller(let bytes):
            arguments.append(bytes.databaseValue)
            return "m.size < ?"
        case .isJunk: return "m.junk = 1"
        case .filename(let text):
            arguments.append(text.databaseValue)
            return "instr(lower(m.attachment_names), lower(?)) > 0"
        case .olderThan(let age):
            arguments.append(try cutoff(age).databaseValue)
            return "m.date_received < ?"
        case .newerThan(let age):
            arguments.append(try cutoff(age).databaseValue)
            return "m.date_received >= ?"
        case .list(let text):
            arguments.append(text.databaseValue)
            return "(m.list_id IS NOT NULL AND instr(m.list_id, lower(?)) > 0)"
        case .isReplied: return "m.replied = 1"
        case .isForwarded: return "m.forwarded = 1"
        case .isUrgent: return "m.urgent = 1"
        case .hasUnsubscribe: return "m.unsubscribe != 'none'"
        case .category(let name):
            arguments.append(name.databaseValue)
            return "m.category = ?"
        case .isImportant: return "m.mail_important = 1"
        case .hasInvite: return "EXISTS (SELECT 1 FROM invites i WHERE i.message_rid = m.rid)"
        }
    }

    /// Case-insensitive substring over an address column: trigram index for 3+ characters, a bound
    /// `instr` scan below that (a trigram index cannot answer shorter strings).
    private func substring(_ text: String, column: String, arguments: inout [DatabaseValue]) -> String {
        if text.count >= 3 {
            arguments.append((column + " : " + Self.phrase(text)).databaseValue)
            return "m.rid IN (SELECT rowid FROM message_trigram WHERE message_trigram MATCH ?)"
        }
        arguments.append(text.databaseValue)
        return "instr(lower(m.\(column)), lower(?)) > 0"
    }

    /// Seconds since 1970 of `now` minus `age`, in calendar units of `timeZone` (a month back from 31 March is the
    /// last day of February).
    private func cutoff(_ age: Age) throws(MailServiceError) -> Int64 {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let component: Calendar.Component =
            switch age.unit {
            case .day: .day
            case .week: .weekOfYear
            case .month: .month
            case .year: .year
            }
        guard let date = calendar.date(byAdding: component, value: -age.count, to: now()) else {
            throw .invalidArgument(field: "query", reason: "the age \(age) is out of range")
        }
        return Int64(date.timeIntervalSince1970.rounded(.down))
    }

    private func startOfDay(_ date: CalendarDate) throws(MailServiceError) -> Int64 {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard
            let start = calendar.date(
                from: DateComponents(
                    timeZone: timeZone, year: date.year, month: date.month, day: date.day, hour: 0, minute: 0, second: 0
                ))
        else { throw .invalidArgument(field: "query", reason: "date \(date) does not exist in the time zone") }
        return epochSeconds(start)
    }
}
