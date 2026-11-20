import EventKit
import Foundation
import MailModel

/// The user's calendars through EventKit (decision 0025), read only: an event by its iCalendar UID and events in a
/// time range, with title, times, calendar name and the user's answer. Full access is asked for on the first
/// `check_invite` (0018); under the hardened runtime the agent's access is attributed to the app.
struct SystemCalendarDirectory: CalendarDirectory {
    /// How long a first-use prompt may wait for the user before the call answers from mail alone.
    static let promptWait: Duration = .seconds(60)
    static let maxEvents = 200

    func access() -> CalendarAccess {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: .granted
        case .denied, .restricted, .writeOnly: .denied
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
    }

    func requestAccess() async -> CalendarAccess {
        let asked = Task.detached { _ = try? await EKEventStore().requestFullAccessToEvents() }
        let waited = Task.detached {
            try? await Task.sleep(for: Self.promptWait)
            asked.cancel()
        }
        _ = await asked.value
        waited.cancel()
        return access()
    }

    func event(uid: String) async throws(MailServiceError) -> CalendarEventSummary? {
        guard access() == .granted else { throw .permissionMissing(.calendar) }
        let store = EKEventStore()
        let items = store.calendarItems(withExternalIdentifier: uid)
        return items.compactMap { $0 as? EKEvent }.first.map(Self.summary)
    }

    func events(from start: Date, to end: Date) async throws(MailServiceError) -> [CalendarEventSummary] {
        guard access() == .granted else { throw .permissionMissing(.calendar) }
        guard end > start, end.timeIntervalSince(start) <= 366 * 86_400 else { return [] }
        let store = EKEventStore()
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate)
            .filter { event in
                event.status != .canceled
                    && !(event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false)
            }
            .prefix(Self.maxEvents).map(Self.summary)
    }

    private static func summary(_ event: EKEvent) -> CalendarEventSummary {
        let mine = event.attendees?.first { $0.isCurrentUser }
        return CalendarEventSummary(
            title: UntrustedText(String((event.title ?? "").prefix(500))), start: event.startDate, end: event.endDate,
            allDay: event.isAllDay, calendar: String((event.calendar?.title ?? "").prefix(200)),
            yourStatus: mine.map { status($0.participantStatus) })
    }

    private static func status(_ value: EKParticipantStatus) -> InviteStatus {
        switch value {
        case .pending, .unknown: .needsAction
        case .accepted: .accepted
        case .declined: .declined
        case .tentative: .tentative
        case .delegated: .delegated
        case .completed, .inProcess: .other
        @unknown default: .other
        }
    }
}
