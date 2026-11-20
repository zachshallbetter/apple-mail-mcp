import Foundation
import MailModel
import Testing

@testable import MailPolicy

// 0012 choice A option 2 (accepted 2026-11-16): sends skip the dialog only when every recipient is trusted.

private func snapshot(to: [String], cc: [String] = [], bcc: [String] = []) -> DraftSnapshot {
    DraftSnapshot(
        draftID: "msg_draft1", accountID: "acct-1", from: "me@example.com",
        to: to.map { Address(name: nil, email: $0) }, cc: cc.map { Address(name: nil, email: $0) },
        bcc: bcc.map { Address(name: nil, email: $0) }, subject: "Hi", body: "Body")
}

private func registry(trusted: Set<String>, timeout: TimeInterval = 600) throws -> (
    SendConfirmationRegistry, MemorySink, FakeClock
) {
    let sink = MemorySink()
    let clock = FakeClock()
    let settings = try PolicySettings(sendEnabled: true, trustedRecipients: trusted, confirmationTimeout: timeout)
    return (SendConfirmationRegistry(settings: settings, audit: sink, clock: clock, ids: CountingIDs()), sink, clock)
}

@Suite struct TrustedRecipientTests {
    @Test func settingsMatchAddressesAndExactDomains() throws {
        let s = try PolicySettings(trustedRecipients: ["alice@example.com", "partner.org"])
        #expect(s.isTrusted("alice@example.com"))
        #expect(s.isTrusted("Alice@Example.com"))
        #expect(!s.isTrusted("bob@example.com"))
        #expect(s.isTrusted("anyone@partner.org"))
        #expect(!s.isTrusted("x@sub.partner.org"))
        #expect(!s.isTrusted("x@evilpartner.org"))
        #expect(!s.isTrusted("partner.org"))
        #expect(!s.isTrusted("a@b@partner.org"))
        #expect(!s.allTrusted([]))
    }

    @Test(arguments: ["@example.com", "example", "a@", "a@b@c.com", ".example.com", "example.com."])
    func settingsRejectMalformedEntries(_ entry: String) {
        #expect(throws: PolicyError.self) { try PolicySettings(trustedRecipients: [entry]) }
    }

    @Test func allTrustedRecipientsAreAuthorizedWithoutTheDialog() async throws {
        let (registry, sink, _) = try registry(trusted: ["alice@example.com", "partner.org"])
        let draft = snapshot(to: ["alice@example.com"], cc: ["ops@partner.org"])
        guard case .authorized(let status, let auth) = try await registry.requestSend(draft) else {
            Issue.record("expected authorized")
            return
        }
        #expect(auth.draftDigest == (try draft.digest()))
        #expect(auth.confirmationID == status.confirmationID)
        let entries = await sink.entries
        #expect(entries.last?.reason == .trustedRecipients)
        #expect(entries.last?.outcome == .confirmed)
        let sent = try await registry.recordSent(confirmationID: auth.confirmationID)
        #expect(sent.state == .sent)
    }

    @Test func oneUntrustedRecipientKeepsTheDialog() async throws {
        let (registry, _, _) = try registry(trusted: ["partner.org"])
        let outcomes = [
            try await registry.requestSend(snapshot(to: ["a@partner.org", "stranger@else.com"])),
            try await registry.requestSend(
                DraftSnapshot(
                    draftID: "msg_d2", to: [Address(name: nil, email: "a@partner.org")],
                    bcc: [Address(name: nil, email: "hidden@else.com")], subject: "s", body: "b")),
        ]
        for outcome in outcomes {
            guard case .pending(let status) = outcome else {
                Issue.record("expected pending")
                continue
            }
            #expect(status.state == .pendingConfirmation)
        }
    }

    @Test func noTrustedListMeansEverySendWaits() async throws {
        let (registry, _, _) = try registry(trusted: [])
        guard case .pending = try await registry.requestSend(snapshot(to: ["alice@example.com"])) else {
            Issue.record("expected pending")
            return
        }
    }

    @Test func authorizedRequestCannotBeConfirmedAgain() async throws {
        let (registry, _, _) = try registry(trusted: ["example.com"])
        let draft = snapshot(to: ["alice@example.com"])
        guard case .authorized(_, let auth) = try await registry.requestSend(draft) else {
            Issue.record("expected authorized")
            return
        }
        await #expect(throws: PolicyError.self) {
            try await registry.confirm(confirmationID: auth.confirmationID, current: draft)
        }
        await #expect(throws: PolicyError.sendInFlight(draftID: "msg_draft1")) {
            try await registry.requestSend(draft)
        }
    }
}
