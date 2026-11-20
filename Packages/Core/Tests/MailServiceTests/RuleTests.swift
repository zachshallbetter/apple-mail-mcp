import Foundation
import MailModel
import MailPolicy
import MailScripting
import Testing

@testable import MailService

/// Decision 0020: rules are listed from Mail; a change opens a confirmation and is applied, exactly as shown, only
/// after the user confirms it.
@Suite struct RuleTests {
    let archive = bid(accA, archiveURL)

    /// A rule as `list_rules` reports it, in script form.
    private func stored(name: String = "Invoices", expression: String = "billing", redirect: String = "") -> ScriptValue
    {
        .list([
            .string(name), .bool(true), .bool(true), .bool(false),
            .list([.list([.string("from header"), .string("does contain value"), .string(expression), .string("")])]),
            .list([.string(accA), .list([.string("Archive")])]), .list([]), .bool(true), .bool(false), .int(-1),
            .string("none"), .bool(false), .bool(false), .string(""), .string(redirect), .string(""), .string(""),
        ])
    }

    private func spec(name: String = "Receipts", expression: String = "receipt") -> RuleSpec {
        RuleSpec(
            name: name, conditions: [RuleCondition(type: .subject, qualifier: .contains, expression: expression)],
            actions: RuleSpecActions(moveToMailboxID: archive, markRead: true))
    }

    private func seed(_ h: Harness, _ rules: ScriptValue...) { h.state.rules.withLock { $0 = rules } }

    // listRules

    @Test func listMapsTargetsToMailboxIDsAndDigestsEachRule() async throws {
        try await withHarness { h in
            seed(h, stored(), stored(name: "Dustin", redirect: "someone@example.com"))
            let rules = try await h.service.listRules()
            #expect(rules.map(\.name) == ["Invoices", "Dustin"])
            #expect(rules[0].actions.moveTo == RuleTarget(mailboxID: archive, accountID: accA, path: ["Archive"]))
            #expect(rules[0].actions.markRead && rules[0].sendingActions.isEmpty)
            #expect(rules[1].sendingActions == ["redirect"])
            #expect(rules[0].digest.count == 64 && rules[0].digest != rules[1].digest)
            let listed = try await h.service.listRules()
            #expect(listed.map(\.digest) == rules.map(\.digest))
        }
    }

    // create

    @Test func createWaitsForConfirmationThenSavesAndVerifies() async throws {
        try await withHarness { h in
            let pending = try await h.service.requestRuleChange(RuleChangeRequest(kind: .create, spec: spec()))
            #expect(pending.state == .pendingConfirmation && pending.name == "Receipts")
            #expect(h.calls(.saveRule).isEmpty)
            let prompt = try #require(await h.service.ruleChangePrompt(confirmationID: pending.confirmationID))
            #expect(prompt.kind == .create && prompt.before.isEmpty)
            #expect(prompt.after.contains("  • Move to Archive") && prompt.after.contains("  • Mark as read"))

            let applied = try #require(await h.service.applyRuleChange(confirmationID: pending.confirmationID))
            #expect(applied.state == .applied && applied.rule?.name == "Receipts")
            #expect(h.calls(.saveRule).count == 1)
            let listed = try await h.service.listRules()
            #expect(listed.map(\.name) == ["Receipts"])
            #expect(await h.audit.outcomes(.createRule) == [.pending, .verified])
            // Applied once: a second apply does nothing.
            #expect(await h.service.applyRuleChange(confirmationID: pending.confirmationID) == nil)
            #expect(h.calls(.saveRule).count == 1)
        }
    }

    /// A rule Mail creates must carry no forward, redirect, reply or sound.
    @Test func createdRuleWithASendingActionFails() async throws {
        let withSound: Override = { call in
            guard let s = call.parameters[1].listValue else { return .list([.string("internal")]) }
            return .list([
                .string("ok"), .list(Array(s[0..<13]) + [.string(""), .string(""), .string(""), .string("Basso")]),
            ])
        }
        try await withHarness(overrides: [.saveRule: withSound]) { h in
            let pending = try await h.service.requestRuleChange(RuleChangeRequest(kind: .create, spec: spec()))
            let result = try #require(await h.service.applyRuleChange(confirmationID: pending.confirmationID))
            #expect(result.state == .failed)
            if case .verificationFailed = result.error {} else { Issue.record("expected verification_failed") }
        }
    }

    @Test func declinedChangeNeverTouchesMail() async throws {
        try await withHarness { h in
            let pending = try await h.service.requestRuleChange(RuleChangeRequest(kind: .create, spec: spec()))
            await h.service.declineRuleChange(confirmationID: pending.confirmationID)
            let status = try await h.service.ruleChangeStatus(confirmationID: pending.confirmationID)
            #expect(status.state == .declined)
            #expect(await h.service.applyRuleChange(confirmationID: pending.confirmationID) == nil)
            #expect(h.calls(.saveRule).isEmpty)
            #expect(await h.audit.outcomes(.createRule) == [.pending, .declined])
        }
    }

    @Test func unansweredChangeExpires() async throws {
        try await withHarness { h in
            let pending = try await h.service.requestRuleChange(RuleChangeRequest(kind: .create, spec: spec()))
            h.clock.advance(PolicySettings.defaultConfirmationTimeout + 1)
            #expect(await h.service.ruleChangePrompt(confirmationID: pending.confirmationID) == nil)
            let status = try await h.service.ruleChangeStatus(confirmationID: pending.confirmationID)
            #expect(status.state == .expired)
            #expect(await h.service.applyRuleChange(confirmationID: pending.confirmationID) == nil)
            #expect(h.calls(.saveRule).isEmpty)
        }
    }

    // update and delete

    @Test func updateShowsBeforeAndAfterAndKeepsMailsSendingActions() async throws {
        try await withHarness { h in
            seed(h, stored(name: "Dustin", redirect: "someone@example.com"))
            let digest = try await h.service.listRules()[0].digest
            let pending = try await h.service.requestRuleChange(
                RuleChangeRequest(kind: .update, name: "Dustin", ruleDigest: digest, spec: spec(name: "Dustin")))
            let prompt = try #require(await h.service.ruleChangePrompt(confirmationID: pending.confirmationID))
            #expect(!prompt.before.isEmpty && !prompt.after.isEmpty)
            #expect(prompt.notes == ["This rule also has redirect set in Mail. They stay as they are."])
            let applied = try #require(await h.service.applyRuleChange(confirmationID: pending.confirmationID))
            #expect(applied.state == .applied)
            #expect(applied.rule?.sendingActions == ["redirect"])
            #expect(applied.rule?.conditions.first?.expression == "receipt")
        }
    }

    @Test func staleDigestAtRequestIsRuleChanged() async throws {
        try await withHarness { h in
            seed(h, stored())
            await #expect(throws: MailServiceError.ruleChanged(name: "Invoices")) {
                _ = try await h.service.requestRuleChange(
                    RuleChangeRequest(kind: .delete, name: "Invoices", ruleDigest: String(repeating: "0", count: 64)))
            }
            #expect(await h.audit.outcomes(.deleteRule).isEmpty)
        }
    }

    @Test func ruleEditedInMailBeforeConfirmFailsWithoutWriting() async throws {
        try await withHarness { h in
            seed(h, stored())
            let digest = try await h.service.listRules()[0].digest
            let pending = try await h.service.requestRuleChange(
                RuleChangeRequest(kind: .delete, name: "Invoices", ruleDigest: digest))
            seed(h, stored(expression: "edited in Mail"))
            let result = try #require(await h.service.applyRuleChange(confirmationID: pending.confirmationID))
            #expect(result.state == .failed && result.error == .ruleChanged(name: "Invoices"))
            #expect(h.calls(.deleteRule).isEmpty)
            #expect(await h.audit.outcomes(.deleteRule) == [.pending, .failed])
        }
    }

    @Test func deleteRemovesTheRuleAndWarnsAboutSendingActions() async throws {
        try await withHarness { h in
            seed(h, stored(redirect: "someone@example.com"))
            let digest = try await h.service.listRules()[0].digest
            let pending = try await h.service.requestRuleChange(
                RuleChangeRequest(kind: .delete, name: "Invoices", ruleDigest: digest))
            let prompt = try #require(await h.service.ruleChangePrompt(confirmationID: pending.confirmationID))
            #expect(prompt.after.isEmpty && !prompt.before.isEmpty)
            #expect(prompt.notes.first?.contains("deleting it removes those too") == true)
            let applied = try #require(await h.service.applyRuleChange(confirmationID: pending.confirmationID))
            #expect(applied.state == .applied)
            let listed = try await h.service.listRules()
            #expect(listed.isEmpty)
        }
    }

    // Policy and validation

    @Test func readOnlyRefusesChangesButStillLists() async throws {
        try await withHarness(settings: policy(readOnly: true)) { h in
            seed(h, stored())
            let listed = try await h.service.listRules()
            #expect(listed.count == 1)
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.requestRuleChange(RuleChangeRequest(kind: .create, spec: spec()))
            }
            #expect(await h.audit.outcomes(.createRule) == [.denied])
        }
    }

    @Test func accountAllowlistRefusesChanges() async throws {
        try await withHarness(settings: policy(allowlist: [accA])) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "account_not_allowed")) {
                _ = try await h.service.requestRuleChange(RuleChangeRequest(kind: .create, spec: spec()))
            }
            #expect(h.calls.isEmpty)
        }
    }

    @Test func invalidSpecsAreRefusedBeforeAnyConfirmation() async throws {
        try await withHarness { h in
            var noConditions = spec()
            noConditions.conditions = []
            var flagWithoutFlagging = spec()
            flagWithoutFlagging.actions.flagColor = 3
            var otherColour = spec()
            otherColour.actions.highlightColor = .other
            for bad in [
                spec(name: " padded"), spec(name: "line\nbreak"), noConditions, flagWithoutFlagging, otherColour,
            ] {
                await #expect(throws: MailServiceError.self) {
                    _ = try await h.service.requestRuleChange(RuleChangeRequest(kind: .create, spec: bad))
                }
            }
            await #expect(
                throws: MailServiceError.invalidArgument(
                    field: "rule_digest", reason: "pass the rule_digest from list_rules")
            ) {
                _ = try await h.service.requestRuleChange(RuleChangeRequest(kind: .delete, name: "Invoices"))
            }
            #expect(await h.audit.outcomes(.createRule).isEmpty)
        }
    }

    // Digests

    @Test func changeDigestIsDeterministicAndCoversEveryField() async throws {
        try await withHarness { h in
            let first = try await h.service.requestRuleChange(RuleChangeRequest(kind: .create, spec: spec()))
            let second = try await h.service.requestRuleChange(RuleChangeRequest(kind: .create, spec: spec()))
            let other = try await h.service.requestRuleChange(
                RuleChangeRequest(kind: .create, spec: spec(expression: "receipts")))
            var digests: [String] = []
            for status in [first, second, other] {
                if let prompt = await h.service.ruleChangePrompt(confirmationID: status.confirmationID) {
                    digests.append(prompt.digest)
                }
            }
            #expect(digests.count == 3 && digests[0] == digests[1] && digests[0] != digests[2])
            #expect(first.confirmationID != second.confirmationID)
        }
    }
}
