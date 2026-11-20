import CryptoKit
import Foundation
import MailIdentity
import MailIndex
import MailModel
import MailPolicy
import MailScripting

// Follow-up and snooze (decision 0022). A follow-up is a row the agent keeps and, on request, a reminder in Reminders;
// it changes no mail. A snooze is confirmed in the host app, moves the messages to a Snoozed mailbox in their account,
// and `returnDueSnoozes` moves them back to the Inbox, unread, when their time comes.

/// One snooze request, from request to outcome.
struct SnoozeRecord: Sendable {
    /// Each message and the mailbox it was in when the user was asked.
    var targets: [(id: String, mailboxID: String, accountID: String)]
    var until: Date
    var prompt: SnoozePrompt
    var state: SnoozeRequestState
    var deadline: Date
    var outcomes: [WriteOutcome] = []
    var error: MailServiceError?
}

extension AppleMailWriteService {
    static let snoozedMailboxName = "Snoozed"
    static let maxRetainedSnoozeRequests = 256

    // MARK: Follow-ups

    public func setFollowUp(_ request: FollowUpRequest) async throws(MailServiceError) -> FollowUp {
        let store = try requireTimedActions()
        let now = clock.now()
        guard request.due > now, request.due <= now.addingTimeInterval(Double(FollowUpRequest.maxDaysAhead) * 86_400)
        else {
            throw .invalidArgument(field: "due", reason: "in the future, within \(FollowUpRequest.maxDaysAhead) days")
        }
        let note = request.note?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let note, note.count > FollowUpRequest.maxNoteCharacters || TextSafety.containsInvisibleOrControl(note) {
            throw .invalidArgument(
                field: "note", reason: "up to \(FollowUpRequest.maxNoteCharacters) characters, no control characters")
        }
        let thread = try await resolver.threadActivity(id: request.threadID)
        let id = Self.randomID(prefix: "fup_")
        if let reason = decide(.setFollowUp, [thread.accountID]) {
            try await record(.setFollowUp, .denied, ids: [id, thread.threadID], reason: Self.auditReason(reason))
            throw .policyDenied(reason: reason.rawValue)
        }
        var reminderID: String?
        if request.remind {
            do throws(MailServiceError) {
                reminderID = try await bridge.createReminder(
                    name: "Follow up: " + TextSafety.displayLine(thread.subject, limit: 120),
                    body: Self.reminderBody(header: thread.newestHeader, note: note?.isEmpty == false ? note : nil),
                    secondsFromNow: max(1, Int(request.due.timeIntervalSince(now))))
            } catch {
                try await record(.setFollowUp, .failed, ids: [id, thread.threadID], reason: .verificationFailed)
                throw error
            }
        }
        let row = TimedActionStore.FollowUpRow(
            id: id, threadID: thread.threadID, messageID: thread.newestMessageID, accountID: thread.accountID,
            setAt: now, due: request.due, note: note?.isEmpty == false ? note : nil, reminderID: reminderID)
        try await store.addFollowUp(row)
        // Reminders' IDs are URLs the audit log doesn't take; the follow-up row keeps it.
        try await record(.setFollowUp, .verified, ids: [id, thread.threadID])
        return Self.followUp(row, thread: thread, now: now)
    }

    public func listFollowUps() async throws(MailServiceError) -> FollowUpList {
        let store = try requireTimedActions()
        if let reason = decide(.listFollowUps, []) { throw .policyDenied(reason: reason.rawValue) }
        let now = clock.now()
        var followUps: [FollowUp] = []
        for row in try await store.followUps() where settings.accountAllowlist?.contains(row.accountID) ?? true {
            let thread: ThreadActivity?
            do throws(MailServiceError) {
                thread = try await resolver.threadActivity(id: row.threadID)
            } catch .notFound {
                thread = nil  // The thread left the index (deleted, or the index was rebuilt); keep the follow-up.
            }
            followUps.append(Self.followUp(row, thread: thread, now: now))
        }
        let awaiting = try await reader.findAwaitingReply(AwaitingReplyRequest())
        return FollowUpList(followUps: followUps, awaitingReply: awaiting)
    }

    public func cancelFollowUp(id: String) async throws(MailServiceError) -> WriteOutcome {
        let store = try requireTimedActions()
        guard let row = try await store.followUps().first(where: { $0.id == id }) else { throw .notFound(id: id) }
        if let reason = decide(.cancelFollowUp, [row.accountID]) {
            try await record(.cancelFollowUp, .denied, ids: [id], reason: Self.auditReason(reason))
            throw .policyDenied(reason: reason.rawValue)
        }
        // The reminder first: if Reminders refuses, the follow-up stays and the call can be repeated.
        if let reminderID = row.reminderID {
            do throws(MailServiceError) {
                try await bridge.deleteReminder(id: reminderID)
            } catch {
                try await record(.cancelFollowUp, .failed, ids: [id], reason: .verificationFailed)
                throw error
            }
        }
        _ = try await store.removeFollowUp(id: id)
        try await record(.cancelFollowUp, .verified, ids: [id])
        return WriteOutcome(id: id, status: .verified)
    }

    // MARK: Snooze

    public func requestSnooze(_ request: SnoozeRequest) async throws(MailServiceError) -> SnoozeStatus {
        _ = try requireTimedActions()
        guard (1...SnoozeRequest.maxIDs).contains(request.ids.count), Set(request.ids).count == request.ids.count else {
            throw .invalidArgument(field: "ids", reason: "1 to \(SnoozeRequest.maxIDs) distinct IDs")
        }
        let now = clock.now()
        guard request.until >= now.addingTimeInterval(SnoozeRequest.minSeconds),
            request.until <= now.addingTimeInterval(Double(SnoozeRequest.maxDaysAhead) * 86_400)
        else {
            throw .invalidArgument(
                field: "until", reason: "at least a minute ahead, within \(SnoozeRequest.maxDaysAhead) days")
        }
        var targets: [(id: String, mailboxID: String, accountID: String)] = []
        for id in request.ids {
            let message = try await snoozeCopy(id)
            targets.append((message.id, message.mailbox.id, message.accountID))
        }
        let confirmationID = Self.randomID(prefix: "snz_")
        let accounts = Set(targets.map(\.accountID)).sorted()
        if let reason = decide(.snoozeMessages, accounts) {
            try await record(.snoozeMessages, .denied, ids: [confirmationID], reason: Self.auditReason(reason))
            throw .policyDenied(reason: reason.rawValue)
        }
        var lines: [String] = []
        for start in stride(from: 0, to: request.ids.count, by: MailLimits.maxBatchIDs) {
            let chunk = Array(request.ids[start..<min(start + MailLimits.maxBatchIDs, request.ids.count)])
            for detail in try await reader.getMessages(ids: chunk) {
                let sender =
                    detail.summary.from.map { $0.name?.isEmpty == false ? $0.name! : $0.email } ?? "(no sender)"
                lines.append(
                    TextSafety.displayLine(sender, limit: 60) + " — "
                        + TextSafety.displayLine(detail.summary.subject.text, limit: 120))
            }
        }
        let digest = try Self.snoozeDigest(until: request.until, targets: targets.map { ($0.id, $0.mailboxID) })
        let expires = now.addingTimeInterval(settings.confirmationTimeout)
        let prompt = SnoozePrompt(
            confirmationID: confirmationID, digest: digest, messages: lines, until: request.until, expiresAt: expires)
        try await record(.snoozeMessages, .pending, ids: [confirmationID], digests: [.snooze: digest])
        snoozeRequests[confirmationID] = SnoozeRecord(
            targets: targets, until: request.until, prompt: prompt, state: .pendingConfirmation, deadline: expires)
        pruneSnoozeRequests()
        return SnoozeStatus(confirmationID: confirmationID, state: .pendingConfirmation, until: request.until)
    }

    public func snoozeStatus(confirmationID: String) async throws(MailServiceError) -> SnoozeStatus {
        guard var request = snoozeRequests[confirmationID] else { throw .notFound(id: confirmationID) }
        if request.state == .pendingConfirmation, clock.now() > request.deadline {
            request.state = .expired
            snoozeRequests[confirmationID] = request
            try? await record(.snoozeMessages, .expired, ids: [confirmationID], reason: .deadlinePassed)
        }
        return Self.status(confirmationID, request)
    }

    public func listSnoozed() async throws(MailServiceError) -> [SnoozedMessage] {
        let store = try requireTimedActions()
        if let reason = decide(.listSnoozed, []) { throw .policyDenied(reason: reason.rawValue) }
        let rows = try await store.snoozes().filter { settings.accountAllowlist?.contains($0.accountID) ?? true }
        var subjects: [String: UntrustedText] = [:]
        for start in stride(from: 0, to: rows.count, by: MailLimits.maxBatchIDs) {
            let chunk = rows[start..<min(start + MailLimits.maxBatchIDs, rows.count)].map(\.messageID)
            // A message no longer in the index is listed without a subject.
            if let details = try? await reader.getMessages(ids: chunk) {
                for detail in details { subjects[detail.summary.id] = detail.summary.subject }
            }
        }
        return rows.map {
            SnoozedMessage(
                messageID: $0.messageID, accountID: $0.accountID, subject: subjects[$0.messageID] ?? UntrustedText(""),
                until: $0.until, state: $0.state)
        }
    }

    public func unsnoozeMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        let store = try requireTimedActions()
        guard (1...SnoozeRequest.maxIDs).contains(ids.count), Set(ids).count == ids.count else {
            throw .invalidArgument(field: "ids", reason: "1 to \(SnoozeRequest.maxIDs) distinct IDs")
        }
        let snoozed = Dictionary(
            try await store.snoozes().filter { $0.state == .snoozed }.map { ($0.messageID, $0) },
            uniquingKeysWith: { first, _ in first })
        var outcomes: [WriteOutcome] = []
        for id in ids {
            guard let row = snoozed[id] else {
                outcomes.append(WriteOutcome(id: id, status: .failed, error: .notFound(id: id)))
                continue
            }
            outcomes.append(await returnSnoozed(row, operation: .unsnoozeMessages))
        }
        return WriteResult(outcomes: outcomes)
    }

    /// The prompt for a pending snooze, for the host app. Nil when it isn't pending. Like `ruleChangePrompt`, this and
    /// the calls below are not in `MailWriteService`: only the confirmation path holds the concrete service.
    public func snoozePrompt(confirmationID: String) -> SnoozePrompt? {
        guard let request = snoozeRequests[confirmationID], request.state == .pendingConfirmation,
            clock.now() <= request.deadline
        else { return nil }
        return request.prompt
    }

    public func declineSnooze(confirmationID: String) async {
        guard var request = snoozeRequests[confirmationID], request.state == .pendingConfirmation else { return }
        request.state = .declined
        snoozeRequests[confirmationID] = request
        try? await record(.snoozeMessages, .declined, ids: [confirmationID], reason: .userDeclined)
    }

    /// Applies a confirmed snooze exactly as shown: each message must still be in the mailbox it was in when asked.
    @discardableResult
    public func applySnooze(confirmationID: String) async -> SnoozeStatus? {
        guard var request = snoozeRequests[confirmationID], request.state == .pendingConfirmation,
            let store = timedActions
        else { return nil }
        guard clock.now() <= request.deadline else {
            request.state = .expired
            snoozeRequests[confirmationID] = request
            try? await record(.snoozeMessages, .expired, ids: [confirmationID], reason: .deadlinePassed)
            return Self.status(confirmationID, request)
        }
        var outcomes: [String: WriteOutcome] = [:]
        var rows: [TimedActionStore.SnoozeRow] = []
        for accountID in Set(request.targets.map(\.accountID)).sorted() {
            let targets = request.targets.filter { $0.accountID == accountID }
            do throws(MailServiceError) {
                guard let inbox = try await resolver.specialMailbox(accountID: accountID, role: .inbox) else {
                    throw .notFound(id: "inbox of account \(accountID)")
                }
                let snoozed = try await snoozedMailbox(accountID: accountID)
                // Recorded before anything moves, so a crash mid-move can't strand a message in Snoozed: a row whose
                // message never moved is settled as moved_away at its time.
                let planned = targets.map {
                    TimedActionStore.SnoozeRow(
                        messageID: $0.id, accountID: accountID, snoozedMailboxID: snoozed.id, returnMailboxID: inbox.id,
                        until: request.until, state: .snoozed, createdAt: clock.now())
                }
                try await store.addSnoozes(planned)
                let moved = try await perform(
                    .move(toMailboxID: snoozed.id), ids: targets.map(\.id),
                    hints: Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0.mailboxID) }))
                var notMoved: [String] = []
                for outcome in moved {
                    outcomes[outcome.id] = outcome
                    if outcome.status == .verified || outcome.status == .unverified {
                        rows += planned.filter { $0.messageID == outcome.id }
                    } else {
                        notMoved.append(outcome.id)
                    }
                }
                try await store.removeSnoozes(messageIDs: notMoved)
            } catch {
                for target in targets where outcomes[target.id] == nil {
                    outcomes[target.id] = WriteOutcome(id: target.id, status: .failed, error: error)
                }
            }
        }
        if !rows.isEmpty { await refresh(rows.map(\.messageID)) }
        request.outcomes = request.targets.map {
            outcomes[$0.id] ?? WriteOutcome(id: $0.id, status: .failed, error: .internalError(reason: "not attempted"))
        }
        request.state =
            request.outcomes.contains { $0.status == .verified || $0.status == .unverified } ? .applied : .failed
        snoozeRequests[confirmationID] = request
        try? await record(
            .snoozeMessages, request.state == .applied ? .verified : .failed, ids: [confirmationID],
            digests: [.snooze: request.prompt.digest], reason: request.state == .applied ? nil : .verificationFailed)
        return Self.status(confirmationID, request)
    }

    /// Moves every snoozed message whose time has come back to its Inbox, unread. Run by the agent on a timer; also
    /// catches up after sleep or a restart. Returns the messages it settled.
    @discardableResult
    public func returnDueSnoozes() async -> [WriteOutcome] {
        guard let store = timedActions, let due = try? await store.dueSnoozes(at: clock.now()) else { return [] }
        var outcomes: [WriteOutcome] = []
        for row in due { outcomes.append(await returnSnoozed(row, operation: .returnSnoozed)) }
        return outcomes
    }

    // MARK: Internals

    func requireTimedActions() throws(MailServiceError) -> TimedActionStore {
        guard let timedActions else {
            throw .invalidArgument(field: "tool", reason: "follow-ups and snoozes need the background agent")
        }
        return timedActions
    }

    /// The copy a snooze moves: the only one, or the Inbox copy when the message has several (Gmail's All Mail).
    private func snoozeCopy(_ id: String) async throws(MailServiceError) -> ResolvedMessage {
        do throws(MailServiceError) {
            return try await resolver.message(id: id, mailboxID: nil)
        } catch .ambiguous(_, let candidates) {
            for candidate in candidates where try await resolver.mailbox(id: candidate).role == .inbox {
                return try await resolver.message(id: id, mailboxID: candidate)
            }
            throw .ambiguous(id: id, candidateMailboxIDs: candidates)
        }
    }

    /// The account's Snoozed mailbox, made when missing.
    private func snoozedMailbox(accountID: String) async throws(MailServiceError) -> ResolvedMailbox {
        if let existing = try await resolver.mailbox(accountID: accountID, path: [Self.snoozedMailboxName]) {
            return existing
        }
        let made = try await createMailbox(accountID: accountID, path: Self.snoozedMailboxName)
        return try await resolver.mailbox(id: made.id)
    }

    /// Moves one snoozed message back and marks it unread, unless it already left Snoozed.
    private func returnSnoozed(_ row: TimedActionStore.SnoozeRow, operation: WriteOperation) async -> WriteOutcome {
        guard let store = timedActions else {
            return WriteOutcome(id: row.messageID, status: .failed, error: .internalError(reason: "no store"))
        }
        do throws(MailServiceError) {
            _ = try await resolver.message(id: row.messageID, mailboxID: row.snoozedMailboxID)
        } catch {
            // Moved (or deleted) by someone else before its time: leave it where it is.
            try? await store.settleSnooze(messageID: row.messageID, state: .movedAway)
            try? await record(operation, .unchanged, ids: [row.messageID], reason: .movedAway)
            return WriteOutcome(id: row.messageID, status: .unchanged)
        }
        // Unread first, while the index still has the message in Snoozed: right after the move it wouldn't find the
        // Inbox copy until the next sync. A move keeps the read state.
        let unread =
            (try? await perform(
                .setState(MessageStateChange(read: false)), ids: [row.messageID],
                hints: [row.messageID: row.snoozedMailboxID]
            ).first) ?? WriteOutcome(id: row.messageID, status: .failed)
        let moved: WriteOutcome
        do throws(MailServiceError) {
            moved =
                try await perform(
                    .move(toMailboxID: row.returnMailboxID), ids: [row.messageID],
                    hints: [row.messageID: row.snoozedMailboxID]
                ).first ?? WriteOutcome(id: row.messageID, status: .failed)
        } catch {
            moved = WriteOutcome(id: row.messageID, status: .failed, error: error)
        }
        guard moved.status == .verified || moved.status == .unverified else {
            try? await store.settleSnooze(messageID: row.messageID, state: .failed)
            try? await record(operation, .failed, ids: [row.messageID], reason: .verificationFailed)
            return moved
        }
        try? await store.settleSnooze(messageID: row.messageID, state: .returned)
        // Back in the Inbox either way; if marking it unread failed, say so rather than report a clean return.
        let marked = unread.status == .verified || unread.status == .unchanged
        try? await record(
            operation, marked ? .verified : .unverified, ids: [row.messageID, row.returnMailboxID],
            reason: marked ? nil : .verificationFailed)
        await refresh([row.messageID])
        return marked ? moved : WriteOutcome(id: row.messageID, status: .unverified, error: unread.error)
    }

    static func followUp(_ row: TimedActionStore.FollowUpRow, thread: ThreadActivity?, now: Date) -> FollowUp {
        let answered = thread?.latestFromOthers.map { $0 > row.setAt } ?? false
        let state: FollowUpState = answered ? .answered : now >= row.due ? .due : .waiting
        return FollowUp(
            id: row.id, threadID: row.threadID, messageID: row.messageID, subject: UntrustedText(thread?.subject ?? ""),
            setAt: row.setAt, due: row.due, note: row.note, reminderID: row.reminderID, state: state)
    }

    /// The reminder's notes: a `message:` link that opens the message in Mail, then the note.
    static func reminderBody(header: String?, note: String?) -> String {
        var parts: [String] = []
        if let header {
            let bare = header.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            let encoded = bare.addingPercentEncoding(
                withAllowedCharacters: .urlPathAllowed.subtracting(["/", "?", "#"]))
            if let encoded { parts.append("message://%3C\(encoded)%3E") }
        }
        if let note { parts.append(note) }
        return parts.joined(separator: "\n\n")
    }

    /// What a snooze confirmation covers: the time and each message in the mailbox it was in, in request order.
    static func snoozeDigest(until: Date, targets: [(String, String)]) throws(MailServiceError) -> String {
        var fields = ["snooze-r1", String(Int64(until.timeIntervalSince1970.rounded(.down))), String(targets.count)]
        for (id, mailboxID) in targets { fields += [id, mailboxID] }
        do {
            let bytes = try CanonicalSerializer.serialize(fields)
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        } catch {
            throw .internalError(reason: "snooze digest unavailable")
        }
    }

    /// `prefix` plus 32 lower-case hex characters.
    static func randomID(prefix: String) -> String {
        var generator = SystemRandomNumberGenerator()
        return prefix + [generator.next(), generator.next()].map { String(format: "%016llx", $0) }.joined()
    }

    private static func status(_ id: String, _ request: SnoozeRecord) -> SnoozeStatus {
        SnoozeStatus(
            confirmationID: id, state: request.state, until: request.until, outcomes: request.outcomes,
            error: request.error)
    }

    /// Keeps the newest settled requests when there are too many; pending ones always stay.
    private func pruneSnoozeRequests() {
        guard snoozeRequests.count > Self.maxRetainedSnoozeRequests else { return }
        let settled = snoozeRequests.filter { $0.value.state != .pendingConfirmation }
            .sorted { $0.value.deadline < $1.value.deadline }
        for (id, _) in settled.prefix(snoozeRequests.count - Self.maxRetainedSnoozeRequests) {
            snoozeRequests[id] = nil
        }
    }
}
