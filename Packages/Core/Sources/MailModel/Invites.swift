import Foundation

// Calendar invites (decision 0025). Invites are read from the calendar parts of messages; Calendar is asked for on
// first use (0018) to check an invite against the user's events. Answering is left to the user: Mail's scripting
// can't send a reply organizers accept (NR-imip-reply-content-type).

public enum InviteKind: String, Codable, Sendable, Hashable, CaseIterable {
    case request, cancel, reply, publish, counter, other
}

public enum InviteStatus: String, Codable, Sendable, Hashable, CaseIterable {
    case needsAction = "needs_action"
    case accepted, declined, tentative, delegated, other
}

/// Where an invite stands among the messages with its UID.
public enum InviteState: String, Codable, Sendable, Hashable, CaseIterable {
    /// The newest request for this event.
    case current
    /// A newer request (higher SEQUENCE) or a cancellation for the same event exists.
    case superseded
    /// This message cancels the event, or the event is marked cancelled.
    case cancelled
}

public struct InvitePerson: Codable, Sendable, Hashable {
    public var email: String
    public var name: UntrustedText?
    public var status: InviteStatus
    public var rsvp: Bool

    public init(email: String, name: UntrustedText?, status: InviteStatus, rsvp: Bool) {
        self.email = email
        self.name = name
        self.status = status
        self.rsvp = rsvp
    }
}

/// One invite message.
public struct InviteSummary: Codable, Sendable, Hashable {
    public var messageID: String
    public var accountID: String
    public var uid: String
    public var kind: InviteKind
    public var sequence: Int
    public var state: InviteState
    public var summary: UntrustedText
    public var location: UntrustedText?
    /// Start and end as instants; nil for an all-day event or one whose time couldn't be placed.
    public var start: Date?
    public var end: Date?
    public var allDay: Bool
    /// `YYYY-MM-DD` for an all-day event, or the raw local time when unresolved.
    public var startText: String?
    public var timeZone: String?
    /// The time zone couldn't be resolved; `start_text` holds the time as written.
    public var timeUnresolved: Bool
    public var recurring: Bool
    public var organizer: InvitePerson?
    /// The user's own answer, when one of the user's addresses is an attendee.
    public var yourStatus: InviteStatus?
    public var dateReceived: Date

    public init(
        messageID: String, accountID: String, uid: String, kind: InviteKind, sequence: Int, state: InviteState,
        summary: UntrustedText, location: UntrustedText?, start: Date?, end: Date?, allDay: Bool, startText: String?,
        timeZone: String?, timeUnresolved: Bool, recurring: Bool, organizer: InvitePerson?, yourStatus: InviteStatus?,
        dateReceived: Date
    ) {
        self.messageID = messageID
        self.accountID = accountID
        self.uid = uid
        self.kind = kind
        self.sequence = sequence
        self.state = state
        self.summary = summary
        self.location = location
        self.start = start
        self.end = end
        self.allDay = allDay
        self.startText = startText
        self.timeZone = timeZone
        self.timeUnresolved = timeUnresolved
        self.recurring = recurring
        self.organizer = organizer
        self.yourStatus = yourStatus
        self.dateReceived = dateReceived
    }
}

public struct InviteDetail: Codable, Sendable, Hashable {
    public static let maxAttendees = 100
    public var invite: InviteSummary
    /// Up to `maxAttendees`.
    public var attendees: [InvitePerson]
    public var attendeeCount: Int
    /// The calendar text as received, capped at 64 KiB.
    public var raw: UntrustedText

    public init(invite: InviteSummary, attendees: [InvitePerson], attendeeCount: Int, raw: UntrustedText) {
        self.invite = invite
        self.attendees = attendees
        self.attendeeCount = attendeeCount
        self.raw = raw
    }
}

public struct InvitesRequest: Codable, Sendable, Hashable {
    public static let maxLimit = 100
    public var accountID: String?
    /// Also list events that have ended.
    public var includePast: Bool
    public var limit: Int

    public init(accountID: String? = nil, includePast: Bool = false, limit: Int = 25) {
        self.accountID = accountID
        self.includePast = includePast
        self.limit = limit
    }
}

// MARK: Calendar

public enum CalendarAccess: String, Codable, Sendable, Hashable, CaseIterable {
    case granted, denied
    case notDetermined = "not_determined"
    /// This server has no calendar (tests, or a host without one).
    case unavailable
}

/// One event on the user's calendar.
public struct CalendarEventSummary: Codable, Sendable, Hashable {
    /// Event titles can come from other people's invites: untrusted.
    public var title: UntrustedText
    public var start: Date
    public var end: Date
    public var allDay: Bool
    public var calendar: String
    /// The user's answer on this event, when it has attendees.
    public var yourStatus: InviteStatus?

    public init(
        title: UntrustedText, start: Date, end: Date, allDay: Bool, calendar: String, yourStatus: InviteStatus?
    ) {
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.calendar = calendar
        self.yourStatus = yourStatus
    }
}

/// The user's calendar, read through EventKit when the user allows it.
public protocol CalendarDirectory: Sendable {
    func access() -> CalendarAccess
    /// Shows the system prompt when not yet asked; returns the result.
    func requestAccess() async -> CalendarAccess
    /// The event with this iCalendar UID, if it is on the user's calendar.
    func event(uid: String) async throws(MailServiceError) -> CalendarEventSummary?
    /// Events overlapping the range, the user's declined ones left out.
    func events(from start: Date, to end: Date) async throws(MailServiceError) -> [CalendarEventSummary]
}

/// `check_invite`: whether the event is on the calendar, and what overlaps it.
public struct InviteCheck: Codable, Sendable, Hashable {
    public static let maxConflicts = 20
    public var invite: InviteSummary
    public var calendar: CalendarAccess
    /// The event as it is on the user's calendar, matched by UID.
    public var onCalendar: CalendarEventSummary?
    /// Other events overlapping it, up to `maxConflicts`. Empty when the time is unknown or access is missing.
    public var conflicts: [CalendarEventSummary]

    public init(
        invite: InviteSummary, calendar: CalendarAccess, onCalendar: CalendarEventSummary?,
        conflicts: [CalendarEventSummary]
    ) {
        self.invite = invite
        self.calendar = calendar
        self.onCalendar = onCalendar
        self.conflicts = conflicts
    }
}
