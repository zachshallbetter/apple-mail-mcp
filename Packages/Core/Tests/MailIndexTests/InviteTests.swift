import Foundation
import MailModel
import Synchronization
import Testing

@testable import MailIndex

/// A calendar that answers from a fixed list, with a fixed answer to the first-use prompt.
final class FakeCalendar: CalendarDirectory {
    let state: Mutex<CalendarAccess>
    let answer: CalendarAccess
    let byUID: [String: CalendarEventSummary]
    let all: [CalendarEventSummary]
    let requests = Mutex(0)

    init(
        _ state: CalendarAccess, answer: CalendarAccess = .granted, byUID: [String: CalendarEventSummary] = [:],
        all: [CalendarEventSummary] = []
    ) {
        self.state = Mutex(state)
        self.answer = answer
        self.byUID = byUID
        self.all = all
    }

    func access() -> CalendarAccess { state.withLock { $0 } }

    func requestAccess() async -> CalendarAccess {
        requests.withLock { $0 += 1 }
        return state.withLock { value in
            if value == .notDetermined { value = answer }
            return value
        }
    }

    func event(uid: String) async throws(MailServiceError) -> CalendarEventSummary? { byUID[uid] }

    func events(from start: Date, to end: Date) async throws(MailServiceError) -> [CalendarEventSummary] {
        all.filter { $0.end > start && $0.start < end }
    }
}

/// Decision 0025: invites indexed from calendar parts, their state per UID, the user's answer, and Calendar checks.
@Suite struct InviteIndexTests {
    static let me = "me@alpha.test"

    static func calendar(
        method: String, uid: String, sequence: Int, start: String, status: String = "NEEDS-ACTION",
        extra: [String] = []
    ) -> String {
        ([
            "BEGIN:VCALENDAR", "METHOD:\(method)", "BEGIN:VEVENT", "UID:\(uid)", "SEQUENCE:\(sequence)",
            "DTSTART:\(start)", "DURATION:PT1H", "SUMMARY:Planning \(uid)",
            "ORGANIZER;CN=Org:mailto:org@example.com",
            "ATTENDEE;PARTSTAT=\(status);RSVP=TRUE:mailto:\(me)",
            "ATTENDEE;PARTSTAT=ACCEPTED:mailto:other@example.com",
        ] + extra + ["END:VEVENT", "END:VCALENDAR"]).joined(separator: "\r\n")
    }

    /// A message with the calendar inline (as Google sends it) or, with `onDisk`, only in Mail's Attachments folder.
    static func item(
        _ row: Int64, _ mailbox: String = alphaInbox, from: String = "org@example.com", subject: String,
        calendar: String?, onDisk: Bool = false, hoursAgo: Double = 2
    ) -> IngestItem {
        var lines = [
            "Message-ID: <inv\(row)@x>", "From: \(from)", "To: \(me)", "Subject: \(subject)", "MIME-Version: 1.0",
        ]
        if let calendar, !onDisk {
            lines += [
                "Content-Type: multipart/alternative; boundary=\"B\"", "", "--B",
                "Content-Type: text/plain; charset=utf-8", "", "Invitation", "--B",
                "Content-Type: text/calendar; charset=utf-8; method=REQUEST", "", calendar, "--B--", "",
            ]
        } else {
            lines += ["Content-Type: text/plain; charset=utf-8", "", "Invitation", ""]
        }
        let source = SourceMessage(
            rowID: row, mailboxURL: mailbox, messageIDHeader: "<inv\(row)@x>", subject: subject,
            from: Address(name: nil, email: from), to: [Address(name: nil, email: me)],
            dateReceived: Date().addingTimeInterval(-hoursAgo * 3_600), read: false,
            conversationRootMessageID: "<inv\(row)@x>")
        return IngestItem(
            source: source, payload: .rfc822(Array(lines.joined(separator: "\r\n").utf8)),
            calendarParts: onDisk ? calendar.map { [Array($0.utf8)] } ?? [] : [])
    }

    static func stamp(daysFromNow: Double) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: Date().addingTimeInterval(daysFromNow * 86_400))
    }

    /// u1: requested at sequence 0, then re-sent at 1 (current). u2: requested, then cancelled. u3: from Mail's
    /// Attachments folder. u4: over. A message in Sent makes `me` the user's address.
    private func seeded(_ dir: URL) async throws -> MailIndexStore {
        let store = try makeStore(in: dir)
        let soon = Self.stamp(daysFromNow: 3)
        _ = try await store.ingest([
            Self.item(1, alphaSent, from: Self.me, subject: "Hello", calendar: nil, hoursAgo: 48),
            Self.item(
                2, subject: "Invite u1",
                calendar: Self.calendar(method: "REQUEST", uid: "u1", sequence: 0, start: soon), hoursAgo: 10),
            Self.item(
                3, subject: "Updated u1",
                calendar: Self.calendar(method: "REQUEST", uid: "u1", sequence: 1, start: soon), hoursAgo: 5),
            Self.item(
                4, subject: "Invite u2",
                calendar: Self.calendar(method: "REQUEST", uid: "u2", sequence: 0, start: soon), hoursAgo: 9),
            Self.item(
                5, subject: "Cancelled u2",
                calendar: Self.calendar(method: "CANCEL", uid: "u2", sequence: 1, start: soon), hoursAgo: 4),
            Self.item(
                6, subject: "Invite u3",
                calendar: Self.calendar(method: "REQUEST", uid: "u3", sequence: 0, start: soon, status: "ACCEPTED"),
                onDisk: true, hoursAgo: 3),
            Self.item(
                7, subject: "Invite u4",
                calendar: Self.calendar(method: "REQUEST", uid: "u4", sequence: 0, start: Self.stamp(daysFromNow: -2)),
                hoursAgo: 60),
        ])
        return store
    }

    private func service(_ store: MailIndexStore, calendar: (any CalendarDirectory)? = nil) -> MailIndexService {
        MailIndexService(store: store, timeZone: utc, calendar: calendar)
    }

    @Test func invitesAreIndexedAndSearchable() async throws {
        try await withTemporaryDirectory { dir in
            let service = service(try await seeded(dir))
            #expect(
                Set(try await subjects(service, "has:invite"))
                    == ["Invite u1", "Updated u1", "Invite u2", "Cancelled u2", "Invite u3", "Invite u4"])
            #expect(try await subjects(service, "has:invite from:nobody").isEmpty)
        }
    }

    @Test func listShowsTheNewestPerEventAndHidesPastOnes() async throws {
        try await withTemporaryDirectory { dir in
            let service = service(try await seeded(dir))
            let upcoming = try await service.listInvites(InvitesRequest())
            #expect(Set(upcoming.map(\.uid)) == ["u1", "u2", "u3"])
            let u1 = try #require(upcoming.first { $0.uid == "u1" })
            #expect(u1.sequence == 1 && u1.state == .current && u1.yourStatus == .needsAction)
            #expect(u1.summary.text == "Planning u1" && u1.organizer?.email == "org@example.com")
            #expect(u1.end.map { $0.timeIntervalSince(u1.start!) } == 3_600)
            #expect(upcoming.first { $0.uid == "u2" }?.state == .cancelled)
            #expect(upcoming.first { $0.uid == "u3" }?.yourStatus == .accepted)
            let all = try await service.listInvites(InvitesRequest(includePast: true))
            #expect(Set(all.map(\.uid)) == ["u1", "u2", "u3", "u4"])
        }
    }

    @Test func getInviteGivesAttendeesStateAndText() async throws {
        try await withTemporaryDirectory { dir in
            let store = try await seeded(dir)
            let service = service(store)
            let older = try await service.search(SearchRequest(query: "subject:\"Invite u1\"", limit: 1))
            let detail = try await service.getInvite(messageID: try #require(older.items.first?.id))
            #expect(detail.invite.state == .superseded && detail.attendeeCount == 2)
            #expect(detail.attendees.map(\.status) == [.needsAction, .accepted])
            #expect(detail.raw.text.hasPrefix("BEGIN:VCALENDAR"))
            let plain = try await service.search(SearchRequest(query: "subject:Hello", limit: 1))
            await #expect(throws: MailServiceError.self) {
                _ = try await service.getInvite(messageID: plain.items[0].id)
            }
        }
    }

    @Test func triageSeesInvitesWaitingOnTheUser() async throws {
        try await withTemporaryDirectory { dir in
            let resolver = MailResolver(store: try await seeded(dir))
            let found = try await resolver.triageCandidates(
                accountID: nil, since: Date().addingTimeInterval(-72 * 3_600), includeRead: true, limit: 50,
                allowedAccounts: nil)
            let pending = Set(found.candidates.filter(\.pendingInvite).map(\.summary.subject.text))
            // Superseded, cancelled, already answered and past invites aren't waiting.
            #expect(pending == ["Updated u1"])
        }
    }

    @Test func checkAsksForCalendarOnceAndListsConflicts() async throws {
        try await withTemporaryDirectory { dir in
            let store = try await seeded(dir)
            let current = try await service(store).listInvites(InvitesRequest()).first { $0.uid == "u1" }!
            let start = try #require(current.start)
            let mine = CalendarEventSummary(
                title: UntrustedText("Planning u1"), start: start, end: start.addingTimeInterval(3_600),
                allDay: false, calendar: "Work", yourStatus: .needsAction)
            let clash = CalendarEventSummary(
                title: UntrustedText("Dentist"), start: start.addingTimeInterval(1_800),
                end: start.addingTimeInterval(5_400), allDay: false, calendar: "Home", yourStatus: nil)
            let later = CalendarEventSummary(
                title: UntrustedText("Later"), start: start.addingTimeInterval(7_200),
                end: start.addingTimeInterval(9_000), allDay: false, calendar: "Home", yourStatus: nil)
            let calendar = FakeCalendar(.notDetermined, byUID: ["u1": mine], all: [mine, clash, later])
            let checked = try await service(store, calendar: calendar).checkInvite(messageID: current.messageID)
            #expect(checked.calendar == .granted && calendar.requests.withLock { $0 } == 1)
            #expect(checked.onCalendar == mine && checked.conflicts == [clash])
            _ = try await service(store, calendar: calendar).checkInvite(messageID: current.messageID)
            #expect(calendar.requests.withLock { $0 } == 1)

            let refused = FakeCalendar(.notDetermined, answer: .denied, all: [clash])
            let denied = try await service(store, calendar: refused).checkInvite(messageID: current.messageID)
            #expect(denied.calendar == .denied && denied.conflicts.isEmpty && denied.invite.uid == "u1")
            let none = try await service(store).checkInvite(messageID: current.messageID)
            #expect(none.calendar == .unavailable)
        }
    }
}
