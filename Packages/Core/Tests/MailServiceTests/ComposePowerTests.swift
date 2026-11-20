import Foundation
import MailIndex
import MailModel
import MailPolicy
import MailScripting
import Testing

@testable import MailService

/// Decision 0023: signatures from Mail, templates kept by the server, scheduled send confirmed when scheduled.
@Suite struct ComposePowerTests {
    let draft = mid(accA, "d1@x")
    let sendOn = policy(send: true)
    let ann = Address(name: nil, email: "ann@example.com")

    // MARK: Signatures

    @Test func signaturesAreListedAndPlacedByMailAndChecked() async throws {
        try await withHarness { h in
            let listed = try await h.service.listSignatures()
            #expect(listed.map(\.name) == ["Work"] && listed.first?.text.text == "Ann Example\nAcme Corp")
            let result = try await h.service.createDraft(
                DraftInput(accountID: accA, to: [ann], subject: "Hi", body: "Hello there", signature: "Work"))
            #expect(result.verification.signatureMatches == true && result.verification.allMatch)
            #expect(h.calls(.composeNew).first?.parameters[11] == .string("Work"))
            let plain = try await h.service.createDraft(
                DraftInput(accountID: accA, to: [ann], subject: "Hi", body: "Hello"))
            #expect(plain.verification.signatureMatches == nil)
            #expect(h.calls(.composeNew).last?.parameters[11] == .string(""))
        }
    }

    @Test func anUnknownSignatureIsRefusedBeforeComposing() async throws {
        try await withHarness { h in
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.createDraft(
                    DraftInput(accountID: accA, to: [ann], subject: "Hi", body: "x", signature: "Home"))
            }
            #expect(h.calls(.composeNew).isEmpty)
        }
    }

    @Test func aSignatureMailDidNotPlaceFailsVerification() async throws {
        // Mail ignores the signature: the read-back body is the body alone.
        let ignoring: Override = { call in
            let p = call.parameters
            let snap = snapshotValue(
                header: "new1@mail.test", subject: p[5].stringValue ?? "", to: p[2].listValue ?? [],
                body: p[6].stringValue ?? "")
            return .list([.string("saved"), .bool(false), snap, .null])
        }
        try await withHarness(overrides: [.composeNew: ignoring]) { h in
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.createDraft(
                    DraftInput(accountID: accA, to: [ann], subject: "Hi", body: "x", signature: "Work"))
            }
        }
    }

    // MARK: Templates

    @Test func templatesFillEveryPlaceholderOrRefuse() async throws {
        try await withHarness { h in
            let saved = try await h.service.saveTemplate(
                TemplateInput(name: "Intro", subject: "Hello {{first}}", body: "Hi {{ first }},\n\nAbout {{topic}}."))
            #expect(saved.placeholders == ["first", "topic"])
            let listed = try await h.service.listTemplates()
            #expect(listed.map(\.name) == ["Intro"])

            let made = try await h.service.createDraftFromTemplate(
                TemplateDraftRequest(
                    name: "Intro", values: ["first": "Ann", "topic": "the lease"],
                    draft: DraftInput(accountID: accA, to: [ann])))
            #expect(made.verification.allMatch)
            let compose = try #require(h.calls(.composeNew).last)
            #expect(compose.parameters[5] == .string("Hello Ann"))
            #expect(compose.parameters[6] == .string("Hi Ann,\n\nAbout the lease."))

            for values in [
                ["first": "Ann"], ["first": "Ann", "topic": "x", "extra": "y"], ["first": "A\nB", "topic": "x"],
            ] {
                await #expect(throws: MailServiceError.self) {
                    _ = try await h.service.createDraftFromTemplate(
                        TemplateDraftRequest(
                            name: "Intro", values: values, draft: DraftInput(accountID: accA, to: [ann])))
                }
            }
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.createDraftFromTemplate(
                    TemplateDraftRequest(
                        name: "Intro", values: ["first": "A", "topic": "x"],
                        draft: DraftInput(accountID: accA, to: [ann], body: "mine"))
                )
            }
            #expect(h.calls(.composeNew).count == 1)

            #expect(try await h.service.deleteTemplate(name: "Intro").status == .verified)
            await #expect(throws: MailServiceError.notFound(id: "Intro")) {
                _ = try await h.service.deleteTemplate(name: "Intro")
            }
        }
    }

    @Test func malformedTemplatesAreRefused() async throws {
        try await withHarness { h in
            for input in [
                TemplateInput(name: " padded", subject: "", body: ""),
                TemplateInput(name: "A", subject: "two\nlines", body: ""),
                TemplateInput(name: "A", subject: "", body: "{{ unclosed"),
                TemplateInput(name: "A", subject: "", body: "stray }}"),
                TemplateInput(name: "A", subject: "", body: "{{bad-name}}"),
                TemplateInput(name: "A", subject: "", body: "{{}}"),
            ] {
                await #expect(throws: MailServiceError.self) { _ = try await h.service.saveTemplate(input) }
            }
        }
        try await withHarness(settings: policy(readOnly: true)) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.saveTemplate(TemplateInput(name: "A", subject: "", body: ""))
            }
        }
    }

    // MARK: Scheduled send

    @Test func scheduledSendIsConfirmedThenSentAtItsTimeIfUnchanged() async throws {
        try await withHarness(settings: sendOn) { h in
            let at = h.clock.now().addingTimeInterval(3_600)
            let pending = try await h.service.scheduleSend(draftID: draft, at: at)
            #expect(pending.state == .pendingConfirmation && pending.id.hasPrefix("sch_"))
            let prompt = try #require(await h.service.scheduledSendPrompt(confirmationID: pending.id))
            #expect(prompt.at == at && prompt.send.subject == "Draft subject" && prompt.digest.count == 64)

            let applied = try #require(await h.service.applyScheduledSend(confirmationID: pending.id))
            #expect(applied.state == .scheduled && h.calls(.composeNew).isEmpty)
            #expect(await h.service.sendDueScheduled().isEmpty)

            h.clock.advance(3_601)
            let sent = await h.service.sendDueScheduled()
            #expect(sent.map(\.state) == [.sent])
            let send = try #require(h.calls(.composeNew).first)
            #expect(send.parameters[8] == .string("send") && send.parameters[6] == .string("Draft body"))
            let status = try await h.service.scheduledSend(id: pending.id)
            #expect(status.state == .sent)
            #expect(await h.audit.outcomes(.sendScheduled) == [.allowed, .sent])
        }
    }

    @Test func aDraftChangedAfterSchedulingIsNotSent() async throws {
        try await withHarness(settings: sendOn) { h in
            let pending = try await h.service.scheduleSend(draftID: draft, at: h.clock.now().addingTimeInterval(600))
            _ = await h.service.applyScheduledSend(confirmationID: pending.id)
            h.state.fixtures.withLock { $0["d1@x"]?.body = "Edited after scheduling" }
            h.clock.advance(601)
            let settled = await h.service.sendDueScheduled()
            #expect(settled.map(\.state) == [.failed])
            if case .policyDenied = settled.first?.error {} else { Issue.record("expected policy_denied") }
            #expect(h.calls(.composeNew).isEmpty)
        }
    }

    @Test func aDraftChangedBeforeConfirmationIsNotScheduled() async throws {
        try await withHarness(settings: sendOn) { h in
            let pending = try await h.service.scheduleSend(draftID: draft, at: h.clock.now().addingTimeInterval(600))
            h.state.fixtures.withLock { $0["d1@x"]?.body = "Edited while the panel was open" }
            let applied = try #require(await h.service.applyScheduledSend(confirmationID: pending.id))
            #expect(applied.state == .failed)
            let listed = try await h.service.listScheduledSends()
            #expect(listed.isEmpty)
        }
    }

    @Test func aSendMoreThanAnHourLateIsMissed() async throws {
        try await withHarness(settings: sendOn) { h in
            let pending = try await h.service.scheduleSend(draftID: draft, at: h.clock.now().addingTimeInterval(600))
            _ = await h.service.applyScheduledSend(confirmationID: pending.id)
            h.clock.advance(600 + 3_601)
            let settled = await h.service.sendDueScheduled()
            #expect(settled.map(\.state) == [.missed])
            #expect(h.calls(.composeNew).isEmpty)
        }
    }

    @Test func cancelStopsAScheduledSend() async throws {
        try await withHarness(settings: sendOn) { h in
            let pending = try await h.service.scheduleSend(draftID: draft, at: h.clock.now().addingTimeInterval(600))
            _ = await h.service.applyScheduledSend(confirmationID: pending.id)
            #expect(try await h.service.cancelScheduledSend(id: pending.id).state == .cancelled)
            h.clock.advance(601)
            #expect(await h.service.sendDueScheduled().isEmpty)
            #expect(h.calls(.composeNew).isEmpty)
            await #expect(throws: MailServiceError.self) { _ = try await h.service.cancelScheduledSend(id: pending.id) }
        }
    }

    @Test func schedulingNeedsTheSendPolicyAndAFutureTime() async throws {
        try await withHarness { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "send_disabled")) {
                _ = try await h.service.scheduleSend(draftID: draft, at: h.clock.now().addingTimeInterval(600))
            }
        }
        try await withHarness(settings: sendOn) { h in
            for at in [h.clock.now().addingTimeInterval(30), h.clock.now().addingTimeInterval(400 * 86_400)] {
                await #expect(throws: MailServiceError.self) {
                    _ = try await h.service.scheduleSend(draftID: draft, at: at)
                }
            }
            let declined = try await h.service.scheduleSend(draftID: draft, at: h.clock.now().addingTimeInterval(600))
            await h.service.declineScheduledSend(confirmationID: declined.id)
            #expect(try await h.service.scheduledSend(id: declined.id).state == .declined)
            #expect(await h.service.applyScheduledSend(confirmationID: declined.id) == nil)
        }
    }

    @Test func scheduleDigestCoversDraftAndTime() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_600)
        let a = try AppleMailWriteService.scheduleDigest(draftDigest: "abc", at: at)
        #expect(a == (try AppleMailWriteService.scheduleDigest(draftDigest: "abc", at: at)))
        #expect(a != (try AppleMailWriteService.scheduleDigest(draftDigest: "abd", at: at)))
        #expect(a != (try AppleMailWriteService.scheduleDigest(draftDigest: "abc", at: at + 1)))
    }
}
