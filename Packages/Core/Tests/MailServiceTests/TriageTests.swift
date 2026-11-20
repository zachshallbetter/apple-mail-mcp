import Foundation
import MailIndex
import MailModel
import MailPolicy
import Testing

@testable import MailService

/// Decision 0024: triage buckets by fixed rules, each item with every rule that matched.
@Suite struct TriageTests {
    private func candidate(
        category: MailCategory? = nil, flagged: Bool = false, important: Bool = false, urgent: Bool = false,
        listID: String? = nil, unsubscribe: UnsubscribeKind = .none, wrote: Bool = false, newest: Bool = true,
        replied: Bool = false, invite: Bool = false
    ) -> TriageCandidate {
        TriageCandidate(
            summary: MessageSummary(
                id: "msg_1", threadID: "thr_1", accountID: accA, mailboxIDs: [], from: nil, to: [],
                subject: UntrustedText("s"), snippet: nil, dateReceived: Date(timeIntervalSince1970: 0),
                flags: MessageFlags(read: false, flagged: flagged, flagColor: nil, junk: false), hasAttachments: false,
                category: category, mailImportant: important),
            threadKey: "thr_1", urgent: urgent, listID: listID, unsubscribe: unsubscribe, replied: replied,
            newestInThread: newest, wroteToSender: wrote, pendingInvite: invite)
    }

    private func sorted(_ c: TriageCandidate, due: Bool = false) -> (TriageBucket, [TriageReason]) {
        let item = AppleMailWriteService.triage(c, followUpDue: due)
        return (item.bucket, item.reasons)
    }

    @Test func rulesPickTheHighestBucketAndListEveryReason() {
        #expect(
            sorted(candidate(category: .primary, wrote: true)) == (
                .needsReply, [.youWroteToSender, .primaryFromPerson]
            ))
        #expect(
            sorted(candidate(category: .promotions), due: true) == (
                .needsReply, [.followUpDue, .mailCategoryPromotions]
            ))
        // Answered, or no longer the newest in its thread: no longer needs a reply.
        #expect(sorted(candidate(category: .primary, wrote: true, replied: true)) == (.important, [.primaryFromPerson]))
        #expect(sorted(candidate(category: .primary, wrote: true, newest: false)) == (.important, [.primaryFromPerson]))
        // A list the user once wrote to is not a reply owed.
        #expect(
            sorted(candidate(category: .updates, listID: "l.example.com", wrote: true))
                == (.readLater, [.mailCategoryUpdates]))
        #expect(sorted(candidate(category: .primary)) == (.important, [.primaryFromPerson]))
        #expect(
            sorted(candidate(category: .transactions, important: true))
                == (.important, [.mailImportant, .mailCategoryTransactions]))
        #expect(sorted(candidate(flagged: true, urgent: true)) == (.important, [.flagged, .urgent]))
        #expect(
            sorted(candidate(category: .updates, unsubscribe: .oneClick))
                == (.readLater, [.mailCategoryUpdates, .hasUnsubscribe]))
        #expect(sorted(candidate(category: .promotions)) == (.lowPriority, [.mailCategoryPromotions]))
        #expect(sorted(candidate(unsubscribe: .mailto)) == (.lowPriority, [.hasUnsubscribe]))
        // Primary bulk mail from someone never written to matches no rule.
        #expect(sorted(candidate(category: .primary, listID: "l.example.com")) == (.readLater, [.uncategorized]))
        #expect(sorted(candidate()) == (.readLater, [.uncategorized]))
        // An invite waiting on the user's answer needs a reply even from a list sender.
        #expect(
            sorted(candidate(category: .updates, unsubscribe: .http, invite: true))
                == (.needsReply, [.invite, .mailCategoryUpdates, .hasUnsubscribe]))
    }

    @Test func aDueFollowUpPutsTheThreadInNeedsReply() async throws {
        try await withHarness { h in
            _ = try await h.store.ingest([
                threadItem(
                    row: 40, url: inboxURL, header: "ask@x", root: "ask@x", from: "landlord@example.com",
                    secondsFromNow: -3_600, subject: "Lease renewal")
            ])
            let request = TriageRequest(days: 1, includeRead: true)
            let before = try await h.service.triageInbox(request)
            let item = try #require(before.items.first { $0.message.subject.text == "Lease renewal" })
            #expect(item.bucket == .readLater && item.reasons == [.uncategorized])

            _ = try await h.service.setFollowUp(
                FollowUpRequest(threadID: mid(accA, "ask@x"), due: h.clock.now().addingTimeInterval(600)))
            let waiting = try await h.service.triageInbox(request)
            #expect(waiting.items.first { $0.message.subject.text == "Lease renewal" }?.bucket == .readLater)

            h.clock.advance(601)
            let due = try await h.service.triageInbox(request)
            let now = try #require(due.items.first { $0.message.subject.text == "Lease renewal" })
            #expect(now.bucket == .needsReply && now.reasons == [.followUpDue])
            #expect(due.counts.needsReply == 1)
            #expect(
                due.counts.needsReply + due.counts.important + due.counts.readLater + due.counts.lowPriority
                    == due.items.count)
            #expect(h.calls.isEmpty)
        }
    }

    @Test func requestsAreCheckedAndTheAllowlistApplies() async throws {
        try await withHarness { h in
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.triageInbox(TriageRequest(days: 0))
            }
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.triageInbox(TriageRequest(limit: 201))
            }
        }
        try await withHarness(settings: policy(allowlist: ["ACC-OTHER"])) { h in
            _ = try await h.store.ingest([
                threadItem(
                    row: 41, url: inboxURL, header: "hidden@x", root: "hidden@x", from: "a@example.com",
                    secondsFromNow: -60, subject: "Hidden")
            ])
            let result = try await h.service.triageInbox(TriageRequest(days: 1, includeRead: true))
            #expect(result.items.isEmpty)
        }
    }
}
