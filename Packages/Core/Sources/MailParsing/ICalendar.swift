import Foundation

// iCalendar (RFC 5545) as invites carry it (iTIP RFC 5546, iMIP RFC 6047): enough to read one event and the user's
// answer. Every value is untrusted text. Input is bounded; anything this parser doesn't
// understand is left out, never guessed.

/// One property line after unfolding: `NAME;PARAM=VALUE:value`.
public struct ICalendarProperty: Sendable, Hashable {
    /// Upper-cased.
    public let name: String
    /// Parameter names upper-cased; values unquoted.
    public let parameters: [String: String]
    /// The raw value, still escaped.
    public let value: String
    /// The unfolded line as it appeared.
    public let line: String

    public func parameter(_ name: String) -> String? { parameters[name.uppercased()] }

    /// The value with TEXT escapes undone (RFC 5545 section 3.3.11).
    public var text: String {
        var out = ""
        var escaping = false
        for character in value {
            if escaping {
                switch character {
                case "n", "N": out.append("\n")
                default: out.append(character)
                }
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                out.append(character)
            }
        }
        return out
    }
}

/// A `BEGIN:X` … `END:X` block with its properties and nested blocks.
public struct ICalendarComponent: Sendable, Hashable {
    /// Upper-cased.
    public let name: String
    public let properties: [ICalendarProperty]
    public let components: [ICalendarComponent]

    public func first(_ name: String) -> ICalendarProperty? { properties.first { $0.name == name } }
    public func all(_ name: String) -> [ICalendarProperty] { properties.filter { $0.name == name } }
    public func children(_ name: String) -> [ICalendarComponent] { components.filter { $0.name == name } }

}

public enum ICalendarLimits {
    public static let maxBytes = 1_048_576
    public static let maxLines = 20_000
    public static let maxDepth = 8
    public static let maxAttendees = 500
}

public enum ICalendarParser {
    /// The top-level `VCALENDAR`, or nil when the input isn't one or exceeds the limits.
    public static func parse(_ bytes: [UInt8]) -> ICalendarComponent? {
        guard !bytes.isEmpty, bytes.count <= ICalendarLimits.maxBytes else { return nil }
        let text = String(decoding: bytes, as: UTF8.self)
        var lines: [String] = []
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            var line = String(raw)
            if line.hasSuffix("\r") { line.removeLast() }
            if let first = line.first, first == " " || first == "\t", !lines.isEmpty {
                lines[lines.count - 1] += line.dropFirst()
            } else if !line.isEmpty {
                lines.append(line)
            }
            guard lines.count <= ICalendarLimits.maxLines else { return nil }
        }
        var index = 0
        guard let first = lines.first, first.uppercased() == "BEGIN:VCALENDAR" else { return nil }
        index = 1
        return component(named: "VCALENDAR", lines: lines, index: &index, depth: 1)
    }

    private static func component(named name: String, lines: [String], index: inout Int, depth: Int)
        -> ICalendarComponent?
    {
        guard depth <= ICalendarLimits.maxDepth else { return nil }
        var properties: [ICalendarProperty] = []
        var components: [ICalendarComponent] = []
        while index < lines.count {
            let line = lines[index]
            index += 1
            let upper = line.uppercased()
            if upper.hasPrefix("BEGIN:") {
                let child = String(upper.dropFirst(6))
                guard let nested = component(named: child, lines: lines, index: &index, depth: depth + 1) else {
                    return nil
                }
                components.append(nested)
            } else if upper.hasPrefix("END:") {
                return String(upper.dropFirst(4)) == name
                    ? ICalendarComponent(name: name, properties: properties, components: components) : nil
            } else if let property = property(line) {
                properties.append(property)
            }
        }
        return nil
    }

    /// Splits `NAME;P=V;P="a:b":value`, honouring quotes in parameter values.
    static func property(_ line: String) -> ICalendarProperty? {
        var name = ""
        var parameters: [String: String] = [:]
        var key = ""
        var current = ""
        var quoted = false
        var stage = 0  // 0 name, 1 parameter name, 2 parameter value
        var valueStart: String.Index?
        var i = line.startIndex
        while i < line.endIndex {
            let c = line[i]
            if quoted {
                if c == "\"" { quoted = false } else { current.append(c) }
            } else if c == "\"" && stage == 2 {
                quoted = true
            } else if c == ";" || c == ":" {
                switch stage {
                case 0: name = current
                case 1: key = current
                default: parameters[key.uppercased()] = current
                }
                current = ""
                if c == ":" {
                    valueStart = line.index(after: i)
                    break
                }
                stage = 1
            } else if c == "=" && stage == 1 {
                key = current
                current = ""
                stage = 2
            } else {
                current.append(c)
            }
            i = line.index(after: i)
        }
        guard let valueStart, !name.isEmpty else { return nil }
        return ICalendarProperty(
            name: name.uppercased(), parameters: parameters, value: String(line[valueStart...]), line: line)
    }
}

// MARK: Invites

public enum InviteMethod: String, Sendable, Hashable, CaseIterable, Codable {
    case request, cancel, reply, publish, counter
    /// METHOD missing or one this server doesn't act on (ADD, REFRESH, DECLINECOUNTER).
    case other
}

public enum ParticipationStatus: String, Sendable, Hashable, CaseIterable, Codable {
    case needsAction = "needs_action"
    case accepted, declined, tentative, delegated
    /// Any other PARTSTAT value.
    case other

    init(_ raw: String?) {
        switch raw?.uppercased() {
        case nil, "NEEDS-ACTION": self = .needsAction
        case "ACCEPTED": self = .accepted
        case "DECLINED": self = .declined
        case "TENTATIVE": self = .tentative
        case "DELEGATED": self = .delegated
        default: self = .other
        }
    }
}

public struct InviteParticipant: Sendable, Hashable {
    /// Lower-cased address from a `mailto:` value.
    public let email: String
    public let name: String?
    public let status: ParticipationStatus
    public let rsvp: Bool
}

/// When an event starts or ends.
public enum InviteTime: Sendable, Hashable {
    /// A definite instant (UTC, an IANA zone, or resolved from the file's VTIMEZONE).
    case instant(Date, timeZone: String?)
    /// A whole day, `VALUE=DATE`, as year, month and day.
    case day(year: Int, month: Int, day: Int)
    /// Local time this server couldn't place: floating, or a zone it can't resolve. The raw value is kept.
    case unresolved(String, timeZone: String?)
}

/// The event an invite carries, read from its first VEVENT without RECURRENCE-ID (or the first VEVENT).
public struct CalendarInvite: Sendable, Hashable {
    public let method: InviteMethod
    public let uid: String
    public let sequence: Int
    public let summary: String
    public let location: String?
    public let start: InviteTime?
    public let end: InviteTime?
    public let recurring: Bool
    /// STATUS:CANCELLED on the event.
    public let cancelled: Bool
    public let organizer: InviteParticipant?
    public let attendees: [InviteParticipant]
    /// The whole calendar as parsed.
    public let calendar: ICalendarComponent

    public init?(_ calendar: ICalendarComponent) {
        let events = calendar.children("VEVENT")
        guard let event = events.first(where: { $0.first("RECURRENCE-ID") == nil }) ?? events.first,
            let uid = event.first("UID")?.value.trimmingCharacters(in: .whitespaces), !uid.isEmpty, uid.count <= 1_024
        else { return nil }
        self.calendar = calendar
        self.uid = uid
        method = InviteMethod(rawValue: calendar.first("METHOD")?.value.lowercased() ?? "") ?? .other
        sequence = Int(event.first("SEQUENCE")?.value.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
        summary = String((event.first("SUMMARY")?.text ?? "").prefix(1_000))
        location = event.first("LOCATION").map { String($0.text.prefix(1_000)) }.flatMap { $0.isEmpty ? nil : $0 }
        recurring = event.first("RRULE") != nil || event.first("RDATE") != nil
        cancelled = event.first("STATUS")?.value.uppercased() == "CANCELLED"
        organizer = event.first("ORGANIZER").flatMap(Self.participant)
        attendees = Array(event.all("ATTENDEE").compactMap(Self.participant).prefix(ICalendarLimits.maxAttendees))
        let zones = calendar.children("VTIMEZONE")
        let startProperty = event.first("DTSTART")
        start = startProperty.flatMap { Self.time($0, zones: zones) }
        if let endProperty = event.first("DTEND") {
            end = Self.time(endProperty, zones: zones)
        } else if let duration = event.first("DURATION").flatMap({ Self.seconds($0.value) }),
            case .instant(let date, let zone) = start
        {
            end = .instant(date.addingTimeInterval(duration), timeZone: zone)
        } else {
            end = nil
        }
    }

    /// Parses `bytes` and reads its invite.
    public init?(parsing bytes: [UInt8]) {
        guard let calendar = ICalendarParser.parse(bytes) else { return nil }
        self.init(calendar)
    }

    static func participant(_ property: ICalendarProperty) -> InviteParticipant? {
        let value = property.value.trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("mailto:") else { return nil }
        let email = String(value.dropFirst(7)).lowercased()
        guard email.contains("@"), email.count <= 320 else { return nil }
        let name = property.parameter("CN").flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
        return InviteParticipant(
            email: email, name: name, status: ParticipationStatus(property.parameter("PARTSTAT")),
            rsvp: property.parameter("RSVP")?.uppercased() == "TRUE")
    }

    // MARK: Time

    static func time(_ property: ICalendarProperty, zones: [ICalendarComponent]) -> InviteTime? {
        let value = property.value.trimmingCharacters(in: .whitespaces)
        let zone = property.parameter("TZID")
        if property.parameter("VALUE")?.uppercased() == "DATE" || value.count == 8 {
            guard let parts = digits(value, [4, 2, 2]) else { return nil }
            return .day(year: parts[0], month: parts[1], day: parts[2])
        }
        guard let local = LocalTime(value) else { return nil }
        if value.hasSuffix("Z") {
            return local.date(offset: 0).map { .instant($0, timeZone: "UTC") }
        }
        guard let zone else { return .unresolved(value, timeZone: nil) }
        if let named = TimeZone(identifier: zone), let date = local.date(in: named) {
            return .instant(date, timeZone: zone)
        }
        if let definition = zones.first(where: { $0.first("TZID")?.value == zone }),
            let offset = VTimeZone.offset(at: local, in: definition), let date = local.date(offset: offset)
        {
            return .instant(date, timeZone: zone)
        }
        return .unresolved(value, timeZone: zone)
    }

    /// Seconds in an ISO 8601 duration as RFC 5545 writes it (`PT1H30M`, `P1D`, `P1W`); nil otherwise.
    static func seconds(_ value: String) -> TimeInterval? {
        var text = Substring(value.trimmingCharacters(in: .whitespaces).uppercased())
        var sign = 1.0
        if text.first == "-" {
            sign = -1
            text = text.dropFirst()
        } else if text.first == "+" {
            text = text.dropFirst()
        }
        guard text.first == "P" else { return nil }
        text = text.dropFirst()
        var total = 0.0
        var number = ""
        var inTime = false
        for c in text {
            if c.isNumber {
                number.append(c)
                continue
            }
            if c == "T" {
                inTime = true
                continue
            }
            guard let n = Double(number) else { return nil }
            number = ""
            switch (c, inTime) {
            case ("W", false): total += n * 604_800
            case ("D", false): total += n * 86_400
            case ("H", true): total += n * 3_600
            case ("M", true): total += n * 60
            case ("S", true): total += n
            default: return nil
            }
        }
        return number.isEmpty ? sign * total : nil
    }

    static func digits(_ text: some StringProtocol, _ widths: [Int]) -> [Int]? {
        var out: [Int] = []
        var index = text.startIndex
        for width in widths {
            guard let end = text.index(index, offsetBy: width, limitedBy: text.endIndex),
                let number = Int(text[index..<end])
            else { return nil }
            out.append(number)
            index = end
        }
        return out
    }
}

/// A wall-clock date and time with no zone, `YYYYMMDDTHHMMSS[Z]`.
struct LocalTime: Comparable, Hashable {
    var year, month, day, hour, minute, second: Int

    init(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) {
        (self.year, self.month, self.day, self.hour, self.minute, self.second) = (
            year, month, day, hour, minute, second
        )
    }

    init?(_ value: String) {
        let text = value.hasSuffix("Z") ? value.dropLast() : Substring(value)
        guard text.count == 15, text[text.index(text.startIndex, offsetBy: 8)] == "T",
            let date = CalendarInvite.digits(text.prefix(8), [4, 2, 2]),
            let time = CalendarInvite.digits(text.suffix(6), [2, 2, 2]),
            (1...12).contains(date[1]), (1...31).contains(date[2]), time[0] < 24, time[1] < 60, time[2] < 61
        else { return nil }
        self.init(year: date[0], month: date[1], day: date[2], hour: time[0], minute: time[1], second: time[2])
    }

    private var key: [Int] { [year, month, day, hour, minute, second] }
    static func < (a: LocalTime, b: LocalTime) -> Bool { a.key.lexicographicallyPrecedes(b.key) }

    private var components: DateComponents {
        DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    }

    func date(offset seconds: Int) -> Date? {
        guard let zone = TimeZone(secondsFromGMT: seconds) else { return nil }
        return date(in: zone)
    }

    func date(in zone: TimeZone) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: components)
    }
}

/// Offsets from a VTIMEZONE block: each STANDARD or DAYLIGHT part starts at its DTSTART and, with a yearly RRULE of
/// one BYMONTH and one BYDAY (`2SU`, `-1SU`), again each year; the latest start at or before the time wins. Any other
/// rule gives nil.
enum VTimeZone {
    static func offset(at time: LocalTime, in zone: ICalendarComponent) -> Int? {
        var best: (start: LocalTime, offset: Int)?
        for part in zone.components where part.name == "STANDARD" || part.name == "DAYLIGHT" {
            guard let startValue = part.first("DTSTART")?.value, let first = LocalTime(startValue),
                let offset = part.first("TZOFFSETTO").flatMap({ parseOffset($0.value) })
            else { return nil }
            var onset: LocalTime?
            if let rule = part.first("RRULE") {
                guard let yearly = onsetBefore(time, first: first, rule: rule.value) else { return nil }
                onset = yearly
            } else if first <= time {
                onset = first
            }
            if let onset, best.map({ onset > $0.start }) ?? true { best = (onset, offset) }
        }
        return best?.offset
    }

    /// `+HHMM` or `-HHMM[SS]` in seconds.
    static func parseOffset(_ value: String) -> Int? {
        let text = value.trimmingCharacters(in: .whitespaces)
        guard let sign = text.first, sign == "+" || sign == "-", text.count == 5 || text.count == 7,
            let parts = CalendarInvite.digits(text.dropFirst(), text.count == 7 ? [2, 2, 2] : [2, 2])
        else { return nil }
        let seconds = parts[0] * 3_600 + parts[1] * 60 + (parts.count == 3 ? parts[2] : 0)
        return sign == "-" ? -seconds : seconds
    }

    /// The latest yearly onset at or before `time` (this year's or last year's), not before `first`. Nil when the
    /// rule isn't one this reads; `.some(nil)` when no onset has happened yet.
    static func onsetBefore(_ time: LocalTime, first: LocalTime, rule: String) -> LocalTime?? {
        var fields: [String: String] = [:]
        for pair in rule.split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { return nil }
            fields[kv[0].uppercased()] = String(kv[1]).uppercased()
        }
        let allowed: Set<String> = ["FREQ", "BYMONTH", "BYDAY", "UNTIL", "INTERVAL", "WKST"]
        guard fields["FREQ"] == "YEARLY", Set(fields.keys).isSubset(of: allowed),
            fields["INTERVAL"].map({ $0 == "1" }) ?? true, let month = fields["BYMONTH"].flatMap({ Int($0) }),
            (1...12).contains(month), let byday = fields["BYDAY"], let (ordinal, weekday) = weekdayRule(byday)
        else { return nil }
        let until = fields["UNTIL"].flatMap { LocalTime($0.count == 8 ? $0 + "T235959" : $0) }
        for year in [time.year, time.year - 1] {
            guard year >= first.year, let day = nthWeekday(year: year, month: month, ordinal: ordinal, weekday: weekday)
            else { continue }
            let onset = LocalTime(
                year: year, month: month, day: day, hour: first.hour, minute: first.minute, second: first.second)
            if onset <= time, onset >= first, until.map({ onset <= $0 }) ?? true { return .some(onset) }
        }
        return .some(nil)
    }

    /// `2SU` → (2, 1), `-1SU` → (-1, 1); weekday 1 = Sunday … 7 = Saturday.
    static func weekdayRule(_ text: String) -> (Int, Int)? {
        let names = ["SU": 1, "MO": 2, "TU": 3, "WE": 4, "TH": 5, "FR": 6, "SA": 7]
        guard text.count >= 3, let weekday = names[String(text.suffix(2))], let ordinal = Int(text.dropLast(2)),
            ordinal != 0, (-5...5).contains(ordinal)
        else { return nil }
        return (ordinal, weekday)
    }

    static func nthWeekday(year: Int, month: Int, ordinal: Int, weekday: Int) -> Int? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
            let days = calendar.range(of: .day, in: .month, for: first)?.count
        else { return nil }
        let firstWeekday = calendar.component(.weekday, from: first)
        let firstMatch = 1 + (weekday - firstWeekday + 7) % 7
        let matches = Array(stride(from: firstMatch, through: days, by: 7))
        if ordinal > 0 { return ordinal <= matches.count ? matches[ordinal - 1] : nil }
        return -ordinal <= matches.count ? matches[matches.count + ordinal] : nil
    }
}
