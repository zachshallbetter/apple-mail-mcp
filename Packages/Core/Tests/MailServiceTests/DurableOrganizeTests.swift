import Foundation
import MailIndex
import MailModel
import MailScripting
import Synchronization
import Testing

@testable import MailService

@Suite struct DurableOrganizeTests {
    let firstID = mid(accA, "orig1@x")
    let secondID = mid(accA, "orig2@x")
    func request(_ ids: [String], key: String = UUID().uuidString) -> OrganizeRequest {
        OrganizeRequest(key: key, action: .archive, ids: ids)
    }

    @Test func retryReturnsSameReceiptAndLegacyPathIsRefused() async throws {
        try await withHarness { h in
            await h.service.requireJournalFixtureWrites()
            let req = request([firstID])
            let first = try await h.service.organizeMessages(req)
            let retry = try await h.service.organizeMessages(req)
            #expect(first.items.first?.state == .verified)
            #expect(retry == first)
            #expect(h.calls(.moveMessage).count == 1)
            await #expect(throws: MailServiceError.self) { try await h.service.archiveMessages(ids: [secondID]) }
            #expect(h.calls(.moveMessage).count == 1)
        }
    }

    @Test func cancellationAndPartialFailurePreservePreparedTail() async throws {
        let count = Mutex(0)
        let h = try await Harness(
            settings: policy(),
            responder: { _ throws(ScriptExecutionError) in
                let n = count.withLock {
                    $0 += 1
                    return $0
                }
                if n == 2 { throw .cancelled }
                return relocation()
            })
        defer { h.cleanup() }
        await h.service.requireJournalFixtureWrites()
        let req = request([firstID, secondID, mid(accA, "a1@x")])
        let receipt = try await h.service.organizeMessages(req)
        #expect(receipt.items.map(\.state) == [.verified, .uncertain, .prepared])
        let retry = try await h.service.resumeOrganize(key: req.key)
        #expect(retry.items.map(\.state) == [.verified, .uncertain, .prepared])
        #expect(count.withLock { $0 } == 2)
        let blocked = try await h.service.copyMessages(ids: [firstID], toMailboxID: bid(accA, archiveURL))
        #expect(blocked.outcomes.first?.error == .sourceBusy)
        #expect(h.calls(.copyMessage).isEmpty)
    }

    @Test func expiredAdmissionNeedsExplicitResume() async throws {
        try await withHarness { h in
            await h.service.requireJournalFixtureWrites()
            await h.service.setTestOrganizeWindow(.zero)
            let req = request([firstID, secondID])
            let prepared = try await h.service.organizeMessages(req)
            #expect(prepared.items.allSatisfy { $0.state == .prepared })
            #expect(h.calls.isEmpty)
            await h.service.setTestOrganizeWindow(.seconds(20))
            let retry = try await h.service.organizeMessages(req)
            #expect(retry.items.allSatisfy { $0.state == .prepared })
            #expect(h.calls.isEmpty)
            let resumed = try await h.service.resumeOrganize(key: req.key)
            #expect(resumed.items.allSatisfy { $0.state == .verified })
            #expect(h.calls(.moveMessage).count == 2)
        }
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func lateSuccessIsObservedWithoutASecondMove() async throws {
        // The move stays outstanding until the test releases it, so neither check depends on machine speed.
        let held = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let h = try await Harness(
            settings: policy(),
            responder: { call in
                if call.handler == .inspectRelocation { return .list([.string("ok"), .int(0), .int(1)]) }
                await withCheckedContinuation { continuation in held.withLock { $0 = continuation } }
                return relocation()
            }, scriptTimeout: .milliseconds(20))
        defer { h.cleanup() }
        await h.service.requireJournalFixtureWrites()
        let req = request([firstID])
        let timedOut = try await h.service.organizeMessages(req)
        #expect(timedOut.items.first?.state == .uncertain)
        let early = try await h.service.reconcileOrganize(key: req.key)
        #expect(early.items.first?.state == .uncertain)
        #expect(h.calls(.inspectRelocation).isEmpty)
        try await waitUntil { held.withLock { $0 != nil } }
        held.withLock { $0 }?.resume()
        try await waitUntil { !(await h.service.bridge.hasUnsettledExecution) }
        let reconciled = try await h.service.reconcileOrganize(key: req.key)
        #expect(reconciled.items.first?.state == .reconciled)
        #expect(h.calls(.moveMessage).count == 1)
        let retry = try await h.service.organizeMessages(req)
        #expect(retry.items.first?.state == .reconciled)
        #expect(h.calls(.moveMessage).count == 1)
    }

    @Test func recoveredUncertaintyCannotBeClearedByCurrentStateAlone() async throws {
        try await withHarness { h in
            await h.service.requireJournalFixtureWrites()
            let req = request([firstID])
            let item = OrganizeItemReceipt(
                ordinal: 0, messageID: firstID, accountID: accA,
                sourceID: bid(accA, inboxURL), destinationID: bid(accA, archiveURL), destinationAccountID: accA)
            let intent = try await h.timedActions.organizePrepare(
                scope: "authenticated-local-service", request: req, items: [item], now: h.clock.now())
            #expect(try await h.timedActions.organizeClaim(id: intent.operationID, ordinal: 0, now: h.clock.now()))
            let recovered = try await h.service.organizeStatus(key: req.key)
            #expect(recovered.items.first?.reason == .recovered)
            let observed = try await h.service.reconcileOrganize(key: req.key)
            #expect(observed.items.first?.state == .uncertain)
            #expect(observed.items.first?.sourceCount == 0)
            #expect(h.calls(.moveMessage).isEmpty)
        }
    }

    @Test func ambiguityReadOnlyAndDestinationChangesNeverDispatch() async throws {
        try await withHarness(settings: policy(readOnly: true)) { h in
            await h.service.requireJournalFixtureWrites()
            await #expect(throws: MailServiceError.self) { try await h.service.organizeMessages(request([firstID])) }
            #expect(h.calls.isEmpty)
        }
        try await withHarness { h in
            await h.service.requireJournalFixtureWrites()
            await #expect(throws: MailServiceError.self) {
                try await h.service.organizeMessages(request([mid(accA, "orig3@x")]))
            }
            let req = request([firstID])
            _ = try await h.service.organizeMessages(req)
            var changed = req
            changed.action = .trash
            await #expect(throws: MailServiceError.self) { try await h.service.organizeMessages(changed) }
            #expect(h.calls(.moveMessage).count == 1)
        }
    }
}
