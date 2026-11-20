import Foundation
import MailIndex
import MailModel
import MailPolicy

// Triage (decision 0024). Fixed rules over the index and the follow-ups the agent keeps: the same mail always gives the
// same buckets, and each item lists every rule that matched. Nothing here changes mail.

extension AppleMailWriteService {
    public func triageInbox(_ request: TriageRequest) async throws(MailServiceError) -> TriageResult {
        guard (1...TriageRequest.maxDays).contains(request.days) else {
            throw .invalidArgument(field: "days", reason: "must be between 1 and \(TriageRequest.maxDays)")
        }
        guard (1...TriageRequest.maxLimit).contains(request.limit) else {
            throw .invalidArgument(field: "limit", reason: "must be between 1 and \(TriageRequest.maxLimit)")
        }
        if let reason = decide(.triageInbox, request.accountID.map { [$0] } ?? []) {
            throw .policyDenied(reason: reason.rawValue)
        }
        let now = clock.now()
        let found = try await resolver.triageCandidates(
            accountID: request.accountID, since: now.addingTimeInterval(-Double(request.days) * 86_400),
            includeRead: request.includeRead, limit: request.limit, allowedAccounts: settings.accountAllowlist)
        let due = try await dueFollowUpThreads(now: now)
        var counts = TriageCounts()
        let items = found.candidates.map { candidate in
            let item = Self.triage(candidate, followUpDue: due.contains(candidate.threadKey))
            counts.add(item.bucket)
            return item
        }
        return TriageResult(items: items, counts: counts, truncated: found.truncated)
    }

    /// Threads with a follow-up past its date and no answer. Without the agent's store there are none.
    private func dueFollowUpThreads(now: Date) async throws(MailServiceError) -> Set<String> {
        guard let store = timedActions else { return [] }
        var due: Set<String> = []
        for row in try await store.followUps() where row.due <= now {
            let thread: ThreadActivity?
            do throws(MailServiceError) {
                thread = try await resolver.threadActivity(id: row.threadID)
            } catch .notFound {
                continue
            }
            if Self.followUp(row, thread: thread, now: now).state == .due { due.insert(row.threadID) }
        }
        return due
    }

    /// The rules of decision 0024, in bucket precedence: needs reply, important, read later, low priority.
    static func triage(_ c: TriageCandidate, followUpDue: Bool) -> TriageItem {
        let message = c.summary
        var reasons: [TriageReason] = []
        if followUpDue { reasons.append(.followUpDue) }
        if c.pendingInvite { reasons.append(.invite) }
        if c.wroteToSender, c.newestInThread, !c.replied, !c.isBulk { reasons.append(.youWroteToSender) }
        if message.flags.flagged { reasons.append(.flagged) }
        if c.urgent { reasons.append(.urgent) }
        if message.mailImportant { reasons.append(.mailImportant) }
        switch message.category {
        case .primary: if !c.isBulk || c.wroteToSender { reasons.append(.primaryFromPerson) }
        case .transactions: reasons.append(.mailCategoryTransactions)
        case .updates: reasons.append(.mailCategoryUpdates)
        case .promotions: reasons.append(.mailCategoryPromotions)
        case nil: break
        }
        if c.unsubscribe != .none, !c.wroteToSender { reasons.append(.hasUnsubscribe) }
        if reasons.isEmpty { reasons.append(.uncategorized) }

        let has = Set(reasons)
        let bucket: TriageBucket =
            if !has.isDisjoint(with: [.followUpDue, .invite, .youWroteToSender]) {
                .needsReply
            } else if !has.isDisjoint(with: [.flagged, .urgent, .mailImportant, .primaryFromPerson]) {
                .important
            } else if !has.isDisjoint(with: [.mailCategoryTransactions, .mailCategoryUpdates]) {
                .readLater
            } else if !has.isDisjoint(with: [.mailCategoryPromotions, .hasUnsubscribe]) {
                .lowPriority
            } else {
                .readLater
            }
        return TriageItem(message: message, bucket: bucket, reasons: reasons)
    }
}
