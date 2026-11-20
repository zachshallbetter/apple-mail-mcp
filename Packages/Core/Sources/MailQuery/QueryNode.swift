/// A calendar date with no time zone: year, month and day exactly as written in the query.
public struct CalendarDate: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int

    /// Returns nil unless the date exists in the proleptic Gregorian calendar (year 1...9999).
    public init?(year: Int, month: Int, day: Int) {
        guard (1...9999).contains(year), (1...12).contains(month), day >= 1,
            day <= Self.daysInMonth(month, year: year)
        else { return nil }
        self.year = year
        self.month = month
        self.day = day
    }

    public static func < (lhs: CalendarDate, rhs: CalendarDate) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }

    /// Canonical form: `YYYY-MM-DD`.
    public var description: String {
        Self.pad(year, width: 4) + "-" + Self.pad(month, width: 2) + "-" + Self.pad(day, width: 2)
    }

    private static func daysInMonth(_ month: Int, year: Int) -> Int {
        switch month {
        case 2:
            let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
            return leap ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    private static func pad(_ value: Int, width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}

/// One search condition. Every operator in the query language maps to exactly one case.
public enum Term: Sendable, Hashable {
    /// A bare word with no operator. Never contains whitespace, parentheses, quotes or a colon.
    case freeText(String)
    /// A quoted phrase.
    case phrase(String)
    case from(String)
    case to(String)
    case cc(String)
    case subject(String)
    case hasAttachment
    case isUnread
    case isRead
    case isFlagged
    case inMailbox(String)
    case account(String)
    /// `before:`: messages dated before this calendar date.
    case before(CalendarDate)
    /// `after:`: messages dated after this calendar date.
    case after(CalendarDate)
    /// `larger:`: size in bytes.
    case larger(Int)
    /// `smaller:`: size in bytes.
    case smaller(Int)
    /// `is:junk`: marked as junk.
    case isJunk
    /// `filename:`: an attachment whose file name contains this text (case-insensitive).
    case filename(String)
    /// `older_than:`: received more than this long before now.
    case olderThan(Age)
    /// `newer_than:`: received within this long before now.
    case newerThan(Age)
    /// `list:`: mail from a mailing list whose `List-Id` contains this text (decision 0019).
    case list(String)
    /// `is:replied`, `is:forwarded`: Mail's marks for messages answered or forwarded.
    case isReplied
    case isForwarded
    /// `is:urgent`: Mail's own urgency mark.
    case isUrgent
    /// `has:unsubscribe`: the message offers a way to unsubscribe.
    case hasUnsubscribe
    /// `category:`: Mail's category, one of `primary`, `transactions`, `updates`, `promotions` (decision 0024).
    case category(String)
    /// `is:important`: Mail marked the message important.
    case isImportant
    /// `has:invite`: the message carries a calendar invite (decision 0025).
    case hasInvite
}

/// A length of time back from now, as `older_than:` and `newer_than:` write it: `7d`, `2w`, `3m` (months), `1y`.
public struct Age: Sendable, Hashable, CustomStringConvertible {
    public enum Unit: Character, Sendable, Hashable {
        case day = "d"
        case week = "w"
        case month = "m"
        case year = "y"
    }
    public var count: Int
    public var unit: Unit

    public init(count: Int, unit: Unit) {
        self.count = count
        self.unit = unit
    }

    public var description: String { "\(count)\(unit.rawValue)" }
}

/// The parsed query. Precedence, tightest first: `-` (not), implicit and, `OR`.
///
/// The parser never produces an `and` or `or` with fewer than two children.
public indirect enum QueryNode: Sendable, Hashable {
    case and([QueryNode])
    case or([QueryNode])
    case not(QueryNode)
    case term(Term)
}

/// Limits that bound the work done on any single query.
public enum QueryLimits {
    /// Maximum query length in characters.
    public static let maxLength = 2_000
    /// Maximum nesting of parenthesized groups and negations.
    public static let maxDepth = 32
}
