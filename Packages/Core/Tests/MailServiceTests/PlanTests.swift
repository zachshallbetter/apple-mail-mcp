import Foundation
import MailModel
import MailPolicy
import MailScripting
import Testing

@testable import MailService

@Suite struct PlanTests {
    let archive = bid(accA, archiveURL)
    let unread = "is:unread"

    @Test func planThenApplyRunsEachActionAcrossAllMatches() async throws {
        try await withHarness { h in
            let plan = try await h.service.planBatch(
                query: unread, actions: [.setState(MessageStateChange(read: true)), .move(toMailboxID: archive)])
            #expect(plan.id == "plan_fixed" && plan.matchedCount == 2 && plan.sample.count == 2)
            #expect(plan.snapshotDigest.count == 64)
            #expect(h.calls.isEmpty)

            let result = try await h.service.applyPlan(id: plan.id)
            #expect(result.outcomes.count == 2 && result.outcomes.allSatisfy { $0.status == .verified })
            #expect(h.calls.map(\.handler) == [.setState, .setState, .moveMessage, .moveMessage])
            #expect(h.refreshes == 2)
            let outcomes = await h.audit.outcomes(.applyPlan)
            #expect(outcomes == [.allowed, .verified])
            // A plan is single use.
            await #expect(throws: MailServiceError.notFound(id: plan.id)) {
                _ = try await h.service.applyPlan(id: plan.id)
            }
        }
    }

    @Test func aMessageThatFailsOnePassSkipsTheNext() async throws {
        let missing: Override = { _ in .list([.string("not_found")]) }
        try await withHarness(overrides: [.setState: missing]) { h in
            let plan = try await h.service.planBatch(
                query: unread, actions: [.setState(MessageStateChange(read: true)), .move(toMailboxID: archive)])
            let result = try await h.service.applyPlan(id: plan.id)
            #expect(result.outcomes.allSatisfy { $0.status == .failed })
            #expect(h.calls(.moveMessage).isEmpty)
            #expect(await h.audit.outcomes(.applyPlan) == [.allowed, .failed])
        }
    }

    @Test func aMessageWithSeveralCopiesIsReportedAmbiguous() async throws {
        try await withHarness { h in
            let plan = try await h.service.planBatch(query: "\"Hello three\"", actions: [.trash])
            #expect(plan.matchedCount == 1)
            let result = try await h.service.applyPlan(id: plan.id)
            #expect(result.outcomes.first?.status == .failed)
            if case .ambiguous = result.outcomes.first?.error {} else { Issue.record("expected ambiguous") }
            #expect(h.calls.isEmpty)
        }
    }

    @Test func applyingAfterTheMatchesChangedIsStale() async throws {
        try await withHarness { h in
            let plan = try await h.service.planBatch(query: unread, actions: [.archive])
            // One matched message is read elsewhere before the plan is applied.
            _ = try await h.store.ingest([
                ingestItem(
                    row: 1, url: inboxURL, header: "orig1@x", subject: "Hello one", read: true,
                    attachments: ["report.pdf"])
            ])
            await #expect(throws: MailServiceError.planStale(planID: plan.id)) {
                _ = try await h.service.applyPlan(id: plan.id)
            }
            #expect(h.calls.isEmpty)
            await #expect(throws: MailServiceError.notFound(id: plan.id)) {
                _ = try await h.service.applyPlan(id: plan.id)
            }
        }
    }

    @Test func anExpiredPlanIsStale() async throws {
        try await withHarness { h in
            let plan = try await h.service.planBatch(query: unread, actions: [.archive])
            h.clock.advance(AppleMailWriteService.planLifetime + 1)
            await #expect(throws: MailServiceError.planStale(planID: plan.id)) {
                _ = try await h.service.applyPlan(id: plan.id)
            }
            #expect(h.calls.isEmpty)
        }
    }

    @Test func planBatchValidatesActions() async throws {
        try await withHarness { h in
            await #expect(throws: MailServiceError.invalidArgument(field: "actions", reason: "at least one action")) {
                _ = try await h.service.planBatch(query: unread, actions: [])
            }
            await #expect(throws: MailServiceError.notFound(id: "mbx_nope")) {
                _ = try await h.service.planBatch(query: unread, actions: [.move(toMailboxID: "mbx_nope")])
            }
            await #expect(
                throws: MailServiceError.invalidArgument(field: "actions", reason: "a set_state action changes nothing")
            ) {
                _ = try await h.service.planBatch(query: unread, actions: [.setState(MessageStateChange())])
            }
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.planBatch(query: "((", actions: [.archive])
            }
        }
    }

    @Test func applyInReadOnlyModeNeverCallsMail() async throws {
        try await withHarness(settings: policy(readOnly: true)) { h in
            let plan = try await h.service.planBatch(query: unread, actions: [.archive])
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.applyPlan(id: plan.id)
            }
            #expect(h.calls.isEmpty)
            #expect(await h.audit.outcomes(.applyPlan) == [.denied])
        }
    }

    @Test func snapshotDigestIsOrderIndependentAndStateSensitive() throws {
        let a = MessageSummary(
            id: "msg_a", threadID: nil, accountID: "A", mailboxIDs: ["mbx_2", "mbx_1"], from: nil, to: [],
            subject: UntrustedText("s"), snippet: nil, dateReceived: Date(timeIntervalSince1970: 0),
            flags: MessageFlags(read: false, flagged: false, flagColor: nil, junk: false), hasAttachments: false)
        var b = a
        b.id = "msg_b"
        var flaggedA = a
        flaggedA.flags.flagged = true
        #expect(try AppleMailWriteService.snapshotDigest([a, b]) == AppleMailWriteService.snapshotDigest([b, a]))
        #expect(
            try AppleMailWriteService.snapshotDigest([a, b]) != AppleMailWriteService.snapshotDigest([flaggedA, b]))
        #expect(try AppleMailWriteService.snapshotDigest([a]) != AppleMailWriteService.snapshotDigest([a, b]))
    }
}
