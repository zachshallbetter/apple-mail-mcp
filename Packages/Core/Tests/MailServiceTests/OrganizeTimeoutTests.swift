import Foundation
import MailModel
import MailScripting
import Synchronization
import Testing

@testable import MailService

extension AppleMailWriteService {
    func setTestOrganizeWindow(_ duration: Duration) { organizeWindow = duration }
    func setTestOrganizeClock(_ now: @escaping @Sendable () -> ContinuousClock.Instant) { organizeNow = now }
}

@Suite struct OrganizeTimeoutTests {
    @Test func partialBatchRetainsReceiptsAndBlocksUncertainRetries() async throws {
        let count = Mutex(0)
        let h = try await Harness(
            settings: policy(),
            responder: { _ throws(ScriptExecutionError) in
                let n = count.withLock {
                    $0 += 1
                    return $0
                }
                if n == 2 { throw .timeout }
                return relocation()
            })
        defer { h.cleanup() }
        let ids = [mid(accA, "orig1@x"), mid(accA, "orig2@x"), mid(local1, "loc1@x")]
        let result = try await h.service.archiveMessages(ids: ids)
        #expect(result.outcomes.map(\.id) == ids)
        #expect(result.outcomes.map(\.status) == [.verified, .unverified, .failed])
        #expect(result.outcomes[1].error == .timeout)
        #expect(result.outcomes[2].error == .sourceBusy)
        let retry = try await h.service.archiveMessages(ids: [ids[1]])
        #expect(retry.outcomes == [result.outcomes[1]])
        let differentAction = try await h.service.trashMessages(ids: [ids[1]])
        #expect(differentAction.outcomes.first?.error == .sourceBusy)
        #expect(count.withLock { $0 } == 2)
        #expect(await h.audit.outcomes(.archiveMessages).contains(.unverified))
    }

    @Test func lateSuccessDoesNotPermitReplay() async throws {
        let finished = Mutex(false)
        let h = try await Harness(
            settings: policy(),
            responder: { _ in
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
                        finished.withLock { $0 = true }
                        continuation.resume()
                    }
                }
                return relocation()
            }, scriptTimeout: .milliseconds(20))
        defer { h.cleanup() }
        let id = mid(accA, "orig1@x")
        let first = try await h.service.archiveMessages(ids: [id])
        #expect(first.outcomes.first?.status == .unverified)
        #expect(first.outcomes.first?.error == .timeout)
        // Wait for the late completion itself: a fixed sleep can end before it on a loaded machine.
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !finished.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(finished.withLock { $0 })
        let retry = try await h.service.archiveMessages(ids: [id])
        #expect(retry == first)
        #expect(h.calls(.archiveMessage).count == 1)
    }

    @Test func cancelledDispatchRemainsUncertainAndCannotReplay() async throws {
        let h = try await Harness(
            settings: policy(),
            responder: { _ throws(ScriptExecutionError) in
                throw .cancelled
            })
        defer { h.cleanup() }
        let id = mid(accA, "orig1@x")
        let first = try await h.service.archiveMessages(ids: [id])
        let retry = try await h.service.archiveMessages(ids: [id])
        #expect(first.outcomes.first?.status == .unverified)
        #expect(first.outcomes.first?.error == .cancelled)
        #expect(retry == first)
        #expect(h.calls.count == 1)
    }

    @Test func windowExpiryPreservesEarlierSuccessAndDoesNotDispatchTheTail() async throws {
        let now = Mutex(ContinuousClock.now)
        let h = try await Harness(
            settings: policy(),
            responder: { _ in
                now.withLock { $0 = $0.advanced(by: .seconds(30)) }
                return relocation()
            })
        defer { h.cleanup() }
        await h.service.setTestOrganizeClock { now.withLock { $0 } }
        let result = try await h.service.archiveMessages(ids: [mid(accA, "orig1@x"), mid(accA, "orig2@x")])
        #expect(result.outcomes.map(\.status) == [.verified, .failed])
        #expect(result.outcomes.last?.error == .cancelled)
        #expect(h.calls.count == 1)
    }

    @Test func expiredWindowReturnsUnattemptedItemsWithoutCallingMail() async throws {
        try await withHarness { h in
            await h.service.setTestOrganizeWindow(.zero)
            let result = try await h.service.archiveMessages(ids: [mid(accA, "orig1@x"), mid(accA, "orig2@x")])
            #expect(result.outcomes.count == 2)
            #expect(result.outcomes.allSatisfy { $0.status == .failed && $0.error == .cancelled })
            #expect(h.calls.isEmpty)
        }
    }
}
