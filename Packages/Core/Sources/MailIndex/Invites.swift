import Foundation
import GRDB
import MailModel

// Calendar invites in the index (decision 0025). One invite per message, from its first calendar part with an event.
// Among messages with the same UID in one account, the highest SEQUENCE is current and a cancellation at or above it
// supersedes it. The user's answer is the attendee entry for one of the user's addresses: Mail's account addresses
// when known (0016), and the From of messages in Sent.

extension MailIndexService {
    public func listInvites(_ request: InvitesRequest) async throws(MailServiceError) -> [InviteSummary] {
        guard (1...InvitesRequest.maxLimit).contains(request.limit) else {
            throw .invalidArgument(field: "limit", reason: "must be between 1 and \(InvitesRequest.maxLimit)")
        }
        let own = await ownAddresses()
        let scope = scope
        let now = epochSeconds(Date())
        return try await mapServiceErrors {
            try await pool.read { db in
                let allowed = scope.condition("m.account_id", firstIndex: 5)
                // The newest request or cancellation per account and UID.
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT \(Self.inviteColumns) FROM invites i JOIN messages m ON m.rid = i.message_rid
                        WHERE i.method IN ('request', 'cancel') AND (?1 IS NULL OR m.account_id = ?1) AND \(allowed.sql)
                          AND NOT EXISTS (
                            SELECT 1 FROM invites j JOIN messages n ON n.rid = j.message_rid
                            WHERE j.uid = i.uid AND n.account_id = m.account_id AND j.method IN ('request', 'cancel')
                              AND (j.sequence > i.sequence
                                   OR (j.sequence = i.sequence AND (n.date_received > m.date_received
                                       OR (n.date_received = m.date_received AND n.rid > m.rid)))))
                          AND (?2 = 1 OR i.recurring = 1 OR i.time_unresolved = 1
                               OR COALESCE(i.ends_at, i.starts_at, ?3) >= ?3)
                        ORDER BY i.starts_at IS NULL, i.starts_at, m.rid LIMIT ?4
                        """,
                    arguments: StatementArguments(
                        [
                            request.accountID.databaseValue, request.includePast.databaseValue, now.databaseValue,
                            request.limit.databaseValue,
                        ] + allowed.arguments))
                let mine = own.union(try Self.sentFromAddresses(db))
                return try rows.map { try Self.inviteSummary($0, own: mine, db: db) }
            }
        }
    }

    public func getInvite(messageID: String) async throws(MailServiceError) -> InviteDetail {
        let own = await ownAddresses()
        let scope = scope
        return try await mapServiceErrors {
            try await pool.read { db in
                guard
                    let row = try Row.fetchOne(
                        db,
                        sql: """
                            SELECT \(Self.inviteColumns), i.raw AS raw FROM invites i
                            JOIN messages m ON m.rid = i.message_rid WHERE m.id = ?
                            """,
                        arguments: [messageID]),
                    scope.permits(row["account_id"])
                else { throw MailServiceError.notFound(id: messageID) }
                let mine = own.union(try Self.sentFromAddresses(db))
                let summary = try Self.inviteSummary(row, own: mine, db: db)
                let rid: Int64 = row["rid"]
                let count =
                    try Int.fetchOne(
                        db, sql: "SELECT COUNT(*) FROM invite_attendees WHERE message_rid = ?", arguments: [rid]) ?? 0
                let attendees = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT email, name, status, rsvp FROM invite_attendees WHERE message_rid = ?
                        ORDER BY position LIMIT ?
                        """,
                    arguments: [rid, InviteDetail.maxAttendees]
                ).map(Self.person)
                return InviteDetail(
                    invite: summary, attendees: try attendees.map { try $0.get() }, attendeeCount: count,
                    raw: UntrustedText(row["raw"]))
            }
        }
    }

    /// The invite against the user's calendar: the event matched by UID, and other events overlapping its time.
    /// Calendar access is asked for the first time (decision 0018); without it the answer comes from mail alone.
    public func checkInvite(messageID: String) async throws(MailServiceError) -> InviteCheck {
        let invite = try await getInvite(messageID: messageID).invite
        guard let calendar else {
            return InviteCheck(invite: invite, calendar: .unavailable, onCalendar: nil, conflicts: [])
        }
        var access = calendar.access()
        if access == .notDetermined { access = await calendar.requestAccess() }
        guard access == .granted else {
            return InviteCheck(invite: invite, calendar: access, onCalendar: nil, conflicts: [])
        }
        let onCalendar = try await calendar.event(uid: invite.uid)
        var conflicts: [CalendarEventSummary] = []
        if let range = Self.range(of: invite) {
            conflicts = try await calendar.events(from: range.start, to: range.end).filter { event in
                event != onCalendar && event.end > range.start && event.start < range.end
            }
        }
        return InviteCheck(
            invite: invite, calendar: access, onCalendar: onCalendar,
            conflicts: Array(conflicts.prefix(InviteCheck.maxConflicts)))
    }

    /// The span an invite occupies: its instants, or its day in the local time zone; nil when unknown.
    static func range(of invite: InviteSummary) -> (start: Date, end: Date)? {
        if let start = invite.start {
            let end = invite.end ?? start.addingTimeInterval(3_600)
            return end > start ? (start, end) : nil
        }
        guard invite.allDay, let text = invite.startText,
            let parts = Optional(text.split(separator: "-").compactMap { Int($0) }), parts.count == 3,
            let day = Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
            let next = Calendar.current.date(byAdding: .day, value: 1, to: day)
        else { return nil }
        return (day, next)
    }

    // MARK: Shared

    static let inviteColumns = """
        i.message_rid AS rid, m.id AS id, m.account_id AS account_id, m.date_received AS date_received, \
        i.uid AS uid, i.method AS method, i.sequence AS sequence, i.summary AS summary, i.location AS location, \
        i.starts_at AS starts_at, i.ends_at AS ends_at, i.all_day AS all_day, i.time_zone AS time_zone, \
        i.time_unresolved AS time_unresolved, i.start_text AS start_text, i.recurring AS recurring, \
        i.cancelled AS cancelled, i.organizer_email AS organizer_email, i.organizer_name AS organizer_name
        """

    /// From addresses of messages in Sent mailboxes, lower-cased.
    static func sentFromAddresses(_ db: Database) throws -> Set<String> {
        Set(
            try String.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT lower(a.email) FROM addresses a
                    WHERE a.kind = 'from' AND EXISTS (
                        SELECT 1 FROM message_mailboxes mm JOIN mailboxes mb ON mb.id = mm.mailbox_id
                        WHERE mm.message_rid = a.message_rid AND mb.role = 'sent')
                    """))
    }

    static func inviteState(_ row: Row, db: Database) throws -> InviteState {
        let method: String = row["method"]
        if method == "cancel" || (row["cancelled"] as Bool) { return .cancelled }
        let newer =
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS (
                        SELECT 1 FROM invites j JOIN messages n ON n.rid = j.message_rid
                        WHERE j.uid = ? AND n.account_id = ? AND j.message_rid != ?
                          AND ((j.method = 'request' AND j.sequence > ?) OR (j.method = 'cancel' AND j.sequence >= ?)))
                    """,
                arguments: [row["uid"], row["account_id"], row["rid"], row["sequence"], row["sequence"]]) ?? false
        return newer ? .superseded : .current
    }

    static func inviteSummary(_ row: Row, own: Set<String>, db: Database) throws -> InviteSummary {
        let method: String = row["method"]
        guard let kind = InviteKind(rawValue: method) else {
            throw MailServiceError.internalError(reason: "unknown stored invite method")
        }
        let rid: Int64 = row["rid"]
        var yourStatus: InviteStatus?
        if !own.isEmpty {
            let marks = databaseQuestionMarks(count: own.count)
            if let stored = try String.fetchOne(
                db,
                sql: """
                    SELECT status FROM invite_attendees WHERE message_rid = ? AND email IN (\(marks))
                    ORDER BY position LIMIT 1
                    """,
                arguments: StatementArguments([rid.databaseValue] + own.sorted().map(\.databaseValue)))
            {
                guard let status = InviteStatus(rawValue: stored) else {
                    throw MailServiceError.internalError(reason: "unknown stored invite status")
                }
                yourStatus = status
            }
        }
        let organizer: InvitePerson? = (row["organizer_email"] as String?).map { email in
            let name: String? = row["organizer_name"]
            return InvitePerson(email: email, name: name.map(UntrustedText.init), status: .accepted, rsvp: false)
        }
        let location: String? = row["location"]
        func date(_ key: String) -> Date? { (row[key] as Int64?).map { Date(timeIntervalSince1970: Double($0)) } }
        let allDay: Bool = row["all_day"]
        return InviteSummary(
            messageID: row["id"], accountID: row["account_id"], uid: row["uid"], kind: kind, sequence: row["sequence"],
            state: try inviteState(row, db: db), summary: UntrustedText(row["summary"]),
            location: location.map(UntrustedText.init), start: allDay ? nil : date("starts_at"),
            end: allDay ? nil : date("ends_at"), allDay: allDay, startText: row["start_text"],
            timeZone: row["time_zone"], timeUnresolved: row["time_unresolved"], recurring: row["recurring"],
            organizer: organizer, yourStatus: yourStatus,
            dateReceived: date("date_received") ?? Date(timeIntervalSince1970: 0))
    }

    static func person(_ row: Row) -> Result<InvitePerson, MailServiceError> {
        let stored: String = row["status"]
        guard let status = InviteStatus(rawValue: stored) else {
            return .failure(.internalError(reason: "unknown stored invite status"))
        }
        let name: String? = row["name"]
        return .success(
            InvitePerson(email: row["email"], name: name.map(UntrustedText.init), status: status, rsvp: row["rsvp"]))
    }
}

extension MailResolver {
    /// Message IDs among `rids` whose invite is a current request waiting on one of the user's addresses (From of
    /// a Sent message) and not over.
    static func pendingInvites(_ db: Database, rids: [Int64], now: Int64) throws -> Set<Int64> {
        guard !rids.isEmpty else { return [] }
        let own = try MailIndexService.sentFromAddresses(db)
        guard !own.isEmpty else { return [] }
        var pending: Set<Int64> = []
        for row in try Row.fetchAll(
            db,
            sql: """
                SELECT \(MailIndexService.inviteColumns) FROM invites i JOIN messages m ON m.rid = i.message_rid
                WHERE i.message_rid IN (\(databaseQuestionMarks(count: rids.count))) AND i.method = 'request'
                  AND (i.recurring = 1 OR i.time_unresolved = 1 OR COALESCE(i.ends_at, i.starts_at, ?) >= ?)
                """,
            arguments: StatementArguments(rids.map(\.databaseValue) + [now.databaseValue, now.databaseValue]))
        {
            guard try MailIndexService.inviteState(row, db: db) == .current else { continue }
            let rid: Int64 = row["rid"]
            let waiting =
                try Bool.fetchOne(
                    db,
                    sql: """
                        SELECT EXISTS (SELECT 1 FROM invite_attendees WHERE message_rid = ? AND status = 'needs_action'
                                       AND email IN (\(databaseQuestionMarks(count: own.count))))
                        """,
                    arguments: StatementArguments([rid.databaseValue] + own.sorted().map(\.databaseValue))) ?? false
            if waiting { pending.insert(rid) }
        }
        return pending
    }
}
