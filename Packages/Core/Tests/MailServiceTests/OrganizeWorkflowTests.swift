import Foundation
import MailIndex
import MailModel
import MailPolicy
import MailScripting
import Synchronization
import Testing

@testable import MailService

@Suite struct OrganizeWorkflowTests {
    @Test func planUsesJournalAndAnUncertainMoveSkipsLaterActions() async throws {
        try await withUncertainWorkflow { h in
            await h.service.requireJournalFixtureWrites()
            let plan = try await h.service.planBatch(
                query: "is:unread", actions: [.archive, .setState(MessageStateChange(read: true))])
            let result = try await h.service.applyPlan(id: plan.id)
            #expect(result.outcomes.count == plan.matchedCount)
            let uncertain = try #require(result.outcomes.first { $0.status == .unverified })
            let key = try #require(uncertain.operationKey)
            #expect(try await h.service.organizeStatus(key: key).items.first?.state == .uncertain)
            #expect(h.calls(.moveMessage).count == 1)
            #expect(h.calls(.setState).isEmpty)
            #expect(try await h.service.pendingOrganize().count == 1)
        }
    }

    @Test func successfulPlanMovesHaveDurableStableKeys() async throws {
        try await withHarness { h in
            await h.service.requireJournalFixtureWrites()
            let plan = try await h.service.planBatch(query: "is:unread", actions: [.archive])
            let result = try await h.service.applyPlan(id: plan.id)
            #expect(result.outcomes.count == 2 && result.outcomes.allSatisfy { $0.status == .verified })
            for item in result.outcomes {
                let key = try #require(item.operationKey)
                #expect(key == AppleMailWriteService.workflowKey("plan:\(plan.id):0", messageID: item.id))
                #expect(try await h.service.organizeStatus(key: key).items.first?.state == .verified)
            }
            #expect(h.calls(.moveMessage).count == 2)
        }
    }

    @Test func cleanupCountsOnlyVerifiedMovesAndCanDiscoverLostResponse() async throws {
        try await withUncertainWorkflow { h in
            try await CleanupTests.seed(h)
            let cleanup = try await CleanupTests.create(h)
            await h.service.requireJournalFixtureWrites()
            let run = try await h.service.runCleanup(id: cleanup.id)
            #expect(run.moved == 0)
            #expect(try await h.service.reviewCleanups(period: .day, cleanupID: cleanup.id).moved == 0)
            let pending = try #require(try await h.service.pendingOrganize().first)
            #expect(pending.items.first?.state == .uncertain)
            #expect(try await h.service.organizeStatus(key: pending.operationID) == pending)
            _ = try await h.service.reconcileOrganize(key: pending.operationID)
            #expect(h.calls(.moveMessage).count == 1)
        }
    }

    @Test func cleanupAndRestoreProjectOnlyTheirVerifiedReceipts() async throws {
        try await withHarness { h in
            try await CleanupTests.seed(h)
            let cleanup = try await CleanupTests.create(h)
            await h.service.requireJournalFixtureWrites()
            let run = try await h.service.runCleanup(id: cleanup.id)
            #expect(run.moved == 2)
            #expect(try await h.service.reviewCleanups(period: .day, cleanupID: cleanup.id).moved == 2)
            // Synthetic index refresh: mirror the fake executor's verified moves, never access Mail.
            _ = try await h.store.ingest([
                CleanupTests.job(150, hoursAgo: 72, url: trashURL, header: "job50@x"),
                CleanupTests.job(151, hoursAgo: 48, url: trashURL, header: "job51@x"),
            ])
            let restored = try await h.service.restoreCleanupMessages(runID: run.runID, messageIDs: [])
            #expect(restored.outcomes.count == 2 && restored.outcomes.allSatisfy { $0.status == .verified })
            #expect(
                try await h.service.reviewCleanups(period: .day, cleanupID: cleanup.id).items.allSatisfy(\.restored))
            #expect(h.calls(.moveMessage).count == 4)
        }
    }
}

extension AppleMailWriteService {
    func useSyntheticBoot(_ boot: String) { journalBootSession = { boot } }
}

extension OrganizeWorkflowTests {
    @Test(arguments: [false, true]) func laterBootRecoveryUsesOnlyFreshReadsAndNeverDispatchesAgain(
        remainsAtSource: Bool
    ) async throws {
        try await withHarness(overrides: [
            .inspectRelocation: { _ in
                .list([.string("ok"), .int(remainsAtSource ? 1 : 0), .int(remainsAtSource ? 0 : 1)])
            }
        ]) { h in
            let key = UUID().uuidString
            let request = OrganizeRequest(key: key, action: .archive, ids: [mid(accA, "orig1@x")])
            let intent = try await h.timedActions.organizePrepare(
                scope: "authenticated-local-service", request: request,
                items: [
                    OrganizeItemReceipt(
                        ordinal: 0, messageID: request.ids[0], accountID: accA,
                        sourceID: bid(accA, inboxURL), destinationID: bid(accA, archiveURL), destinationAccountID: accA)
                ], now: h.clock.now())
            let old = "10000000-0000-0000-0000-000000000001"
            #expect(
                try await h.timedActions.organizeClaim(
                    id: intent.operationID, ordinal: 0, now: h.clock.now(), bootSession: old))
            await h.service.useSyntheticBoot(old)
            #expect(try await h.service.reconcileOrganize(key: key).items.first?.state == .uncertain)
            await h.service.useSyntheticBoot("20000000-0000-0000-0000-000000000002")
            #expect(
                try await h.service.reconcileOrganize(key: intent.operationID).items.first?.state
                    == (remainsAtSource ? .rejected : .reconciled))
            #expect(try await h.service.pendingOrganize().isEmpty)
            #expect(h.calls(.moveMessage).isEmpty)
            #expect(h.calls(.inspectRelocation).count == 2)
            #expect(
                try await h.service.organizeMessages(request).items.first?.state
                    == (remainsAtSource ? .rejected : .reconciled))
            #expect(h.calls(.moveMessage).isEmpty)
        }
    }
}

private func withUncertainWorkflow(_ body: (Harness) async throws -> Void) async throws {
    let h = try await Harness(
        settings: policy(),
        responder: { call throws(ScriptExecutionError) in
            if call.handler == .moveMessage { throw .timeout }
            if call.handler == .inspectRelocation { return .list([.string("ok"), .int(1), .int(0)]) }
            return relocation()
        })
    defer { h.cleanup() }
    try await body(h)
}

extension OrganizeWorkflowTests {
    @Test func uncertainRestoreDoesNotMarkRestoredAndRepeatingItDoesNotDispatch() async throws {
        let count = Synchronization.Mutex(0)
        let h = try await Harness(
            settings: policy(),
            responder: { call throws(ScriptExecutionError) in
                if call.handler == .moveMessage {
                    let n = count.withLock {
                        $0 += 1
                        return $0
                    }
                    if n > 2 { throw .timeout }
                }
                return relocation()
            })
        defer { h.cleanup() }
        try await CleanupTests.seed(h)
        let cleanup = try await CleanupTests.create(h)
        await h.service.requireJournalFixtureWrites()
        let run = try await h.service.runCleanup(id: cleanup.id)
        #expect(run.moved == 2)
        _ = try await h.store.ingest([
            CleanupTests.job(150, hoursAgo: 72, url: trashURL, header: "job50@x"),
            CleanupTests.job(151, hoursAgo: 48, url: trashURL, header: "job51@x"),
        ])
        let first = try await h.service.restoreCleanupMessages(runID: run.runID, messageIDs: [])
        #expect(first.outcomes.contains { $0.status == .unverified })
        _ = try await h.service.restoreCleanupMessages(runID: run.runID, messageIDs: [])
        #expect(count.withLock { $0 } == 3)
        #expect(
            try await h.service.reviewCleanups(period: .day, cleanupID: cleanup.id).items.allSatisfy { !$0.restored })
        #expect(try await h.service.pendingOrganize().count == 1)
    }
}
