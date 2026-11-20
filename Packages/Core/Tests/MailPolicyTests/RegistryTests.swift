import Foundation
import MailModel
import Testing

@testable import MailPolicy

private func draft(
    id: String = "msg_draft1", subject: String = "Quarterly numbers", body: String = "Secret body text"
) -> DraftSnapshot {
    DraftSnapshot(
        draftID: id, accountID: "acct-1", from: "me@example.com",
        to: [Address(name: "Alice", email: "alice@example.com")], subject: subject, body: body,
        attachments: [AttachmentSnapshot(name: "a.pdf", size: 10, sha256: String(repeating: "a", count: 64))])
}

private struct Fixture {
    let clock = FakeClock()
    let sink = MemorySink()
    let registry: SendConfirmationRegistry

    init(timeout: TimeInterval = 600, maxPending: Int = 64) throws {
        registry = SendConfirmationRegistry(
            settings: try PolicySettings(confirmationTimeout: timeout), audit: sink, clock: clock, ids: CountingIDs(),
            maxPending: maxPending)
    }
}

@Suite struct SendConfirmationRegistryTests {
    @Test func requestIsPendingAndBoundToTheDigest() async throws {
        let f = try Fixture()
        let status = try await f.registry.request(draft())
        #expect(status.state == .pendingConfirmation)
        #expect(status.confirmationID == "cfm_test1")
        #expect(status.draftID == "msg_draft1")
        #expect(status.draftDigest == (try draft().digest()))
        #expect(status.recipients == [Address(name: "Alice", email: "alice@example.com")])
        #expect(status.subject.text == "Quarterly numbers")
        #expect(status.error == nil)
    }

    @Test func confirmWithUnchangedDraftAuthorizesOnce() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        let auth = try await f.registry.confirm(confirmationID: id, current: draft())
        #expect(auth.draftDigest == (try draft().digest()) && auth.draftID == "msg_draft1")
        // In flight: reported as pending, a second confirm is illegal.
        #expect(try await f.registry.status(confirmationID: id).state == .pendingConfirmation)
        await #expect(throws: PolicyError.illegalTransition(phase: .confirmed, event: .confirmDigestMatch)) {
            try await f.registry.confirm(confirmationID: id, current: draft())
        }
        #expect(try await f.registry.recordSent(confirmationID: id).state == .sent)
    }

    @Test func aSameNameSameSizeAttachmentSwapDeclinesAtConfirm() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        var swapped = draft()
        swapped.attachments[0].sha256 = String(repeating: "d", count: 64)
        await #expect(throws: PolicyError.digestMismatch(confirmationID: id)) {
            try await f.registry.confirm(confirmationID: id, current: swapped)
        }
        #expect(try await f.registry.status(confirmationID: id).state == .declined)
    }

    @Test func editedDraftDeclinesAtConfirm() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        await #expect(throws: PolicyError.digestMismatch(confirmationID: id)) {
            try await f.registry.confirm(confirmationID: id, current: draft(body: "Secret body text."))
        }
        let status = try await f.registry.status(confirmationID: id)
        #expect(status.state == .declined)
        #expect(status.error == .policyDenied(reason: "draft changed after the confirmation was requested"))
        await #expect(throws: PolicyError.illegalTransition(phase: .declined, event: .confirmDigestMatch)) {
            try await f.registry.confirm(confirmationID: id, current: draft())
        }
    }

    @Test func differentDraftIDDeclinesAtConfirm() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        await #expect(throws: PolicyError.digestMismatch(confirmationID: id)) {
            try await f.registry.confirm(confirmationID: id, current: draft(id: "msg_other"))
        }
    }

    @Test func expiresAtTheDeadlineOnConfirm() async throws {
        let f = try Fixture(timeout: 60)
        let id = try await f.registry.request(draft()).confirmationID
        f.clock.advance(59.9)
        _ = try await f.registry.confirm(confirmationID: id, current: draft())
        let id2 = try await f.registry.request(draft(id: "msg_draft2")).confirmationID
        f.clock.advance(60)
        await #expect(throws: PolicyError.confirmationExpired(confirmationID: id2)) {
            try await f.registry.confirm(confirmationID: id2, current: draft(id: "msg_draft2"))
        }
        #expect(try await f.registry.status(confirmationID: id2).state == .expired)
    }

    @Test func statusExpiresLazilyAndSweepReports() async throws {
        let f = try Fixture(timeout: 60)
        let a = try await f.registry.request(draft(id: "msg_a")).confirmationID
        let b = try await f.registry.request(draft(id: "msg_b")).confirmationID
        f.clock.advance(60)
        #expect(try await f.registry.status(confirmationID: a).state == .expired)
        // The lookup above already expired every lapsed request, so there is nothing left to sweep.
        #expect(try await f.registry.status(confirmationID: b).state == .expired)
        #expect(try await f.registry.sweep() == [])
        let c = try await f.registry.request(draft(id: "msg_c")).confirmationID
        f.clock.advance(60)
        #expect(try await f.registry.sweep() == [c])
    }

    @Test func declineAndTerminalStatesAreFinal() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        #expect(try await f.registry.decline(confirmationID: id).state == .declined)
        await #expect(throws: PolicyError.illegalTransition(phase: .declined, event: .decline)) {
            try await f.registry.decline(confirmationID: id)
        }
        await #expect(throws: PolicyError.illegalTransition(phase: .declined, event: .sendSucceeded)) {
            try await f.registry.recordSent(confirmationID: id)
        }
    }

    @Test func sendResultsOnlyFromInFlight() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        await #expect(throws: PolicyError.illegalTransition(phase: .pending, event: .sendSucceeded)) {
            try await f.registry.recordSent(confirmationID: id)
        }
        await #expect(throws: PolicyError.illegalTransition(phase: .pending, event: .sendFailed)) {
            try await f.registry.recordFailed(confirmationID: id, error: .timeout)
        }
        _ = try await f.registry.confirm(confirmationID: id, current: draft())
        let failed = try await f.registry.recordFailed(confirmationID: id, error: .mailUnavailable(reason: "x"))
        #expect(failed.state == .failed && failed.error == .mailUnavailable(reason: "x"))
        await #expect(throws: PolicyError.illegalTransition(phase: .failed, event: .sendSucceeded)) {
            try await f.registry.recordSent(confirmationID: id)
        }
    }

    @Test func unknownConfirmationIsTyped() async throws {
        let f = try Fixture()
        let unknown = PolicyError.unknownConfirmation(id: "cfm_nope")
        await #expect(throws: unknown) { try await f.registry.status(confirmationID: "cfm_nope") }
        await #expect(throws: unknown) { try await f.registry.confirm(confirmationID: "cfm_nope", current: draft()) }
        await #expect(throws: unknown) { try await f.registry.decline(confirmationID: "cfm_nope") }
        await #expect(throws: unknown) { try await f.registry.recordSent(confirmationID: "cfm_nope") }
        await #expect(throws: unknown) {
            try await f.registry.recordFailed(confirmationID: "cfm_nope", error: .timeout)
        }
    }

    @Test func repeatedRequestSameDraftIsIdempotent() async throws {
        let f = try Fixture()
        let first = try await f.registry.request(draft())
        let second = try await f.registry.request(draft())
        #expect(first.confirmationID == second.confirmationID)
        #expect(await f.sink.entries.count == 1)
    }

    @Test func changedDraftSupersedesThePendingRequest() async throws {
        let f = try Fixture()
        let old = try await f.registry.request(draft()).confirmationID
        let new = try await f.registry.request(draft(body: "edited")).confirmationID
        #expect(old != new)
        #expect(try await f.registry.status(confirmationID: old).state == .declined)
        #expect(try await f.registry.status(confirmationID: new).state == .pendingConfirmation)
        let reasons = await f.sink.entries.map(\.reason)
        #expect(reasons.contains(.superseded))
    }

    @Test func requestRefusedWhileSendInFlight() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        _ = try await f.registry.confirm(confirmationID: id, current: draft())
        await #expect(throws: PolicyError.sendInFlight(draftID: "msg_draft1")) {
            try await f.registry.request(draft(body: "again"))
        }
    }

    @Test func newRequestAfterSettledSend() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        _ = try await f.registry.confirm(confirmationID: id, current: draft())
        _ = try await f.registry.recordSent(confirmationID: id)
        let next = try await f.registry.request(draft())
        #expect(next.confirmationID != id && next.state == .pendingConfirmation)
    }

    @Test func pendingLimit() async throws {
        let f = try Fixture(maxPending: 2)
        _ = try await f.registry.request(draft(id: "msg_a"))
        _ = try await f.registry.request(draft(id: "msg_b"))
        await #expect(throws: PolicyError.tooManyPending(limit: 2)) { try await f.registry.request(draft(id: "msg_c")) }
        f.clock.advance(601)
        _ = try await f.registry.request(draft(id: "msg_c"))
    }

    @Test func auditFailureBlocksTheTransition() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        await f.sink.setFailing(true)
        await #expect(throws: PolicyError.auditIO(operation: "test", errno: 5)) {
            try await f.registry.confirm(confirmationID: id, current: draft())
        }
        await f.sink.setFailing(false)
        // Still pending: the click never took effect, so it can be retried.
        _ = try await f.registry.confirm(confirmationID: id, current: draft())
        await f.sink.setFailing(true)
        await #expect(throws: PolicyError.auditIO(operation: "test", errno: 5)) {
            try await f.registry.request(draft(id: "msg_new"))
        }
    }

    @Test func auditTrailForAFullSend() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        _ = try await f.registry.confirm(confirmationID: id, current: draft())
        _ = try await f.registry.recordSent(confirmationID: id)
        let entries = await f.sink.entries
        #expect(entries.map(\.outcome) == [.pending, .confirmed, .sent])
        #expect(entries.map(\.operation) == [.requestSend, .confirmSend, .confirmSend])
        let digest = try draft().digest()
        for entry in entries {
            #expect(entry.ids == [id, "msg_draft1"])
            #expect(entry.digests[.draft] == digest)
        }
        let first = entries[0]
        #expect(first.digests[.subject] == AuditDigest.sha256Hex("Quarterly numbers"))
        #expect(first.digests[.recipients] == (try AuditDigest.sha256Hex(fields: ["alice@example.com"])))
    }

    @Test func auditRecordsExpiryWithDeadlineReason() async throws {
        let f = try Fixture(timeout: 60)
        let id = try await f.registry.request(draft()).confirmationID
        f.clock.advance(61)
        await #expect(throws: PolicyError.confirmationExpired(confirmationID: id)) {
            try await f.registry.confirm(confirmationID: id, current: draft(body: "changed too"))
        }
        let last = try #require(await f.sink.entries.last)
        #expect(last.outcome == .expired && last.reason == .deadlinePassed)
    }

    @Test func confirmationIDsAreCfmPlus128RandomBits() {
        let generator = SystemConfirmationIDGenerator()
        let ids = (0..<2000).map { _ in generator.next() }
        #expect(Set(ids).count == ids.count)
        for id in ids {
            #expect(id.hasPrefix("cfm_") && id.count == 36)
            #expect(id.dropFirst(4).allSatisfy { "0123456789abcdef".contains($0) })
        }
    }

    // MARK: Decline cooldown

    @Test func aDeclinedDraftCannotBeAskedAgainForTenMinutes() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        _ = try await f.registry.decline(confirmationID: id)
        await #expect(throws: PolicyError.recentlyDeclined(draftID: "msg_draft1")) {
            try await f.registry.request(draft())
        }
        f.clock.advance(599)
        await #expect(throws: PolicyError.recentlyDeclined(draftID: "msg_draft1")) {
            try await f.registry.request(draft())
        }
        f.clock.advance(2)
        let again = try await f.registry.request(draft())
        #expect(again.state == .pendingConfirmation && again.confirmationID != id)
    }

    @Test func aChangedDraftMayAskAgainAfterADecline() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        _ = try await f.registry.decline(confirmationID: id)
        let changed = try await f.registry.request(draft(body: "A different body"))
        #expect(changed.state == .pendingConfirmation)
    }

    @Test func theCooldownFollowsTheDigestNotTheDraftID() async throws {
        let f = try Fixture()
        let id = try await f.registry.request(draft()).confirmationID
        _ = try await f.registry.decline(confirmationID: id)
        await #expect(throws: PolicyError.recentlyDeclined(draftID: "msg_other")) {
            try await f.registry.request(draft(id: "msg_other"))
        }
    }

    @Test func onlyAUserDeclineStartsTheCooldown() async throws {
        let f = try Fixture()
        // Superseded by an edit, then expired: neither is a decline by the user.
        let first = try await f.registry.request(draft()).confirmationID
        _ = try await f.registry.request(draft(body: "edited"))
        #expect(try await f.registry.status(confirmationID: first).state == .declined)
        _ = try await f.registry.request(draft())
        f.clock.advance(601)
        #expect(try await f.registry.sweep().count == 1)
        _ = try await f.registry.request(draft())
    }

    @Test func theCooldownReasonIsClearToTheCaller() {
        let error = PolicyError.recentlyDeclined(draftID: "msg_draft1").serviceError
        guard case .policyDenied(let reason) = error else {
            Issue.record("expected policyDenied")
            return
        }
        #expect(reason.contains("declined"))
    }

    // MARK: What the dialog shows

    @Test func theOpenConfirmationExposesTheExactDraftThenDropsIt() async throws {
        let f = try Fixture()
        let status = try await f.registry.request(draft())
        let shown = try #require(await f.registry.pendingDraft(confirmationID: status.confirmationID))
        let digest = try shown.digest()
        #expect(shown == draft() && digest == status.draftDigest)
        _ = try await f.registry.decline(confirmationID: status.confirmationID)
        #expect(await f.registry.pendingDraft(confirmationID: status.confirmationID) == nil)
        #expect(await f.registry.pendingDraft(confirmationID: "cfm_unknown") == nil)
    }
}
