import Foundation
import Testing

@testable import MailParsing

/// Decision 0025: invites as Google, Microsoft and Apple send them. All names and addresses are made up.
@Suite struct ICalendarTests {
    static func ics(_ lines: [String]) -> [UInt8] { Array(lines.joined(separator: "\r\n").utf8) }

    static let google = ics([
        "BEGIN:VCALENDAR", "PRODID:-//Google Inc//Google Calendar 70.9054//EN", "VERSION:2.0", "METHOD:REQUEST",
        "BEGIN:VEVENT",
        "DTSTART;TZID=America/Los_Angeles:20270115T090000", "DTEND;TZID=America/Los_Angeles:20270115T093000",
        "RRULE:FREQ=WEEKLY;BYDAY=FR", "DTSTAMP:20261118T170000Z",
        "ORGANIZER;CN=Org Person:mailto:org@example.com", "UID:abc123@google.com",
        "ATTENDEE;CUTYPE=INDIVIDUAL;ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=",
        " TRUE;CN=\"Me, Myself\";X-NUM-GUESTS=0:mailto:Me@Example.com",
        "ATTENDEE;PARTSTAT=ACCEPTED;CN=org@example.com:mailto:org@example.com",
        "SEQUENCE:2", "SUMMARY:Weekly sync\\, planning", "LOCATION:Room 4\\; east wing",
        "DESCRIPTION:Line one\\nLine two", "STATUS:CONFIRMED",
        "END:VEVENT", "END:VCALENDAR",
    ])

    @Test func readsAGoogleInvite() throws {
        let invite = try #require(CalendarInvite(parsing: Self.google))
        #expect(invite.method == .request && invite.uid == "abc123@google.com" && invite.sequence == 2)
        #expect(invite.summary == "Weekly sync, planning" && invite.location == "Room 4; east wing")
        #expect(invite.recurring && !invite.cancelled)
        #expect(invite.organizer?.email == "org@example.com" && invite.organizer?.name == "Org Person")
        #expect(invite.attendees.count == 2)
        let me = invite.attendees[0]
        #expect(me.email == "me@example.com" && me.name == "Me, Myself" && me.status == .needsAction && me.rsvp)
        #expect(invite.attendees[1].status == .accepted)
        // 09:00 in Los Angeles in January is 17:00 UTC.
        #expect(invite.start == .instant(Date(timeIntervalSince1970: 1_800_032_400), timeZone: "America/Los_Angeles"))
        #expect(invite.end == .instant(Date(timeIntervalSince1970: 1_800_034_200), timeZone: "America/Los_Angeles"))
    }

    static func microsoft(start: String) -> [UInt8] {
        ics([
            "BEGIN:VCALENDAR", "METHOD:REQUEST", "PRODID:Microsoft Exchange Server 2010", "VERSION:2.0",
            "BEGIN:VTIMEZONE", "TZID:Pacific Standard Time",
            "BEGIN:STANDARD", "DTSTART:16010101T020000", "TZOFFSETFROM:-0700", "TZOFFSETTO:-0800",
            "RRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=1SU;BYMONTH=11", "END:STANDARD",
            "BEGIN:DAYLIGHT", "DTSTART:16010101T020000", "TZOFFSETFROM:-0800", "TZOFFSETTO:-0700",
            "RRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=2SU;BYMONTH=3", "END:DAYLIGHT",
            "END:VTIMEZONE",
            "BEGIN:VEVENT", "ORGANIZER;CN=Org:mailto:org@example.org",
            "ATTENDEE;ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=TRUE;CN=Me:mailto:me@example.com",
            "SUMMARY;LANGUAGE=en-US:Budget review", "DTSTART;TZID=Pacific Standard Time:\(start)",
            "DURATION:PT45M", "UID:040000008200E00074C5B7101A82E008", "SEQUENCE:0", "END:VEVENT",
            "END:VCALENDAR",
        ])
    }

    @Test func resolvesWindowsTimeZoneNamesFromTheFilesRules() throws {
        // 10 March 2027 is before the second Sunday of March (the 14th): standard time, UTC-8.
        let winter = try #require(CalendarInvite(parsing: Self.microsoft(start: "20270310T100000")))
        #expect(winter.start == .instant(Date(timeIntervalSince1970: 1_804_701_600), timeZone: "Pacific Standard Time"))
        // 15 March 2027 is after 14 March: daylight time, UTC-7.
        let spring = try #require(CalendarInvite(parsing: Self.microsoft(start: "20270315T100000")))
        #expect(spring.start == .instant(Date(timeIntervalSince1970: 1_805_130_000), timeZone: "Pacific Standard Time"))
        #expect(spring.end == .instant(Date(timeIntervalSince1970: 1_805_132_700), timeZone: "Pacific Standard Time"))
        #expect(spring.method == .request && spring.sequence == 0 && !spring.recurring)
    }

    @Test func utcAllDayFloatingAndUnknownZones() throws {
        func event(_ start: String) -> [UInt8] {
            Self.ics([
                "BEGIN:VCALENDAR", "METHOD:CANCEL", "BEGIN:VEVENT", "UID:u1", start, "STATUS:CANCELLED", "END:VEVENT",
                "END:VCALENDAR",
            ])
        }
        let utc = try #require(CalendarInvite(parsing: event("DTSTART:20270115T170000Z")))
        #expect(utc.start == .instant(Date(timeIntervalSince1970: 1_800_032_400), timeZone: "UTC"))
        #expect(utc.method == .cancel && utc.cancelled)
        let day = try #require(CalendarInvite(parsing: event("DTSTART;VALUE=DATE:20270115")))
        #expect(day.start == .day(year: 2027, month: 1, day: 15))
        let floating = try #require(CalendarInvite(parsing: event("DTSTART:20270115T170000")))
        #expect(floating.start == .unresolved("20270115T170000", timeZone: nil))
        let unknown = try #require(CalendarInvite(parsing: event("DTSTART;TZID=Nowhere Standard:20270115T170000")))
        #expect(unknown.start == .unresolved("20270115T170000", timeZone: "Nowhere Standard"))
    }

    @Test func malformedOrOversizedInputIsRefused() {
        #expect(CalendarInvite(parsing: []) == nil)
        #expect(CalendarInvite(parsing: Array("not a calendar".utf8)) == nil)
        // No UID.
        #expect(
            CalendarInvite(parsing: Self.ics(["BEGIN:VCALENDAR", "BEGIN:VEVENT", "END:VEVENT", "END:VCALENDAR"])) == nil
        )
        // Unbalanced blocks.
        #expect(
            CalendarInvite(parsing: Self.ics(["BEGIN:VCALENDAR", "BEGIN:VEVENT", "UID:x", "END:VCALENDAR"])) == nil)
        // Too deep.
        let deep =
            ["BEGIN:VCALENDAR"] + (0..<10).map { _ in "BEGIN:X" } + (0..<10).map { _ in "END:X" }
            + ["BEGIN:VEVENT", "UID:x", "END:VEVENT", "END:VCALENDAR"]
        #expect(CalendarInvite(parsing: Self.ics(deep)) == nil)
        #expect(CalendarInvite(parsing: [UInt8](repeating: 65, count: ICalendarLimits.maxBytes + 1)) == nil)
    }

    @Test func durationsAndOffsets() {
        #expect(CalendarInvite.seconds("PT1H30M") == 5_400)
        #expect(CalendarInvite.seconds("P1DT2H") == 93_600)
        #expect(CalendarInvite.seconds("P1W") == 604_800)
        #expect(CalendarInvite.seconds("-PT15M") == -900)
        #expect(CalendarInvite.seconds("1H") == nil)
        #expect(VTimeZone.parseOffset("-0800") == -28_800)
        #expect(VTimeZone.parseOffset("+053000") == 19_800)
        #expect(VTimeZone.parseOffset("0800") == nil)
        #expect(VTimeZone.nthWeekday(year: 2027, month: 3, ordinal: 2, weekday: 1) == 14)
        #expect(VTimeZone.nthWeekday(year: 2027, month: 10, ordinal: -1, weekday: 1) == 31)
    }

    @Test func propertiesKeepTheirLineAndParameters() throws {
        let calendar = try #require(ICalendarParser.parse(Self.google))
        let event = try #require(calendar.children("VEVENT").first)
        #expect(event.first("DTSTART")?.line == "DTSTART;TZID=America/Los_Angeles:20270115T090000")
        #expect(event.all("ATTENDEE")[0].parameter("cn") == "Me, Myself")
    }
}
