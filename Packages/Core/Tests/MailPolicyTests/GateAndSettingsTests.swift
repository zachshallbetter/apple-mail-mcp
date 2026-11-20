import Foundation
import Testing

@testable import MailPolicy

@Suite struct PolicyGateTests {
    private func gate(
        readOnly: Bool = false, sendEnabled: Bool = false, accounts: Set<String>? = nil
    ) throws -> PolicyGate {
        PolicyGate(
            settings: try PolicySettings(readOnly: readOnly, sendEnabled: sendEnabled, accountAllowlist: accounts))
    }

    @Test func defaultsDenyOnlySends() throws {
        let gate = try gate()
        for operation in WriteOperation.allCases {
            let expected: PolicyDecision = operation.kind == .send ? .deny(.sendDisabled) : .allow
            #expect(gate.decide(WriteRequest(operation: operation)) == expected, "\(operation)")
        }
    }

    @Test func readOnlyOverridesEverything() throws {
        let gate = try gate(readOnly: true, sendEnabled: true, accounts: ["a"])
        for operation in WriteOperation.allCases {
            let decision = gate.decide(WriteRequest(operation: operation, accountIDs: ["a"]))
            switch operation.kind {
            case .mutation, .send: #expect(decision == .deny(.readOnly), "\(operation)")
            case .query: #expect(decision == .allow, "\(operation)")
            }
        }
    }

    @Test func sendNeedsPolicyOn() throws {
        #expect(try gate(sendEnabled: true).decide(WriteRequest(operation: .requestSend)) == .allow)
        #expect(try gate(sendEnabled: true).decide(WriteRequest(operation: .confirmSend)) == .allow)
        #expect(try gate().decide(WriteRequest(operation: .confirmSend)) == .deny(.sendDisabled))
    }

    @Test func accountAllowlist() throws {
        let gate = try gate(sendEnabled: true, accounts: ["a", "b"])
        #expect(gate.decide(WriteRequest(operation: .moveMessages, accountIDs: ["a"])) == .allow)
        #expect(gate.decide(WriteRequest(operation: .moveMessages, accountIDs: ["a", "b"])) == .allow)
        #expect(
            gate.decide(WriteRequest(operation: .moveMessages, accountIDs: ["a", "c"])) == .deny(.accountNotAllowed))
        #expect(gate.decide(WriteRequest(operation: .moveMessages, accountIDs: [])) == .deny(.accountUnspecified))
        #expect(gate.decide(WriteRequest(operation: .requestSend, accountIDs: ["c"])) == .deny(.accountNotAllowed))
        #expect(gate.decide(WriteRequest(operation: .sendStatus)) == .allow)
    }

    @Test func emptyAllowlistDeniesEveryMutation() throws {
        let gate = try gate(accounts: [])
        for operation in WriteOperation.allCases where operation.kind == .mutation {
            #expect(gate.decide(WriteRequest(operation: operation, accountIDs: ["a"])) == .deny(.accountNotAllowed))
        }
    }

    @Test func everyOperationHasAKind() {
        #expect(WriteOperation.allCases.count == 52)
        #expect(
            WriteOperation.allCases.filter { $0.kind == .query }.map(\.rawValue).sorted()
                == [
                    "cancel_scheduled_send", "list_follow_ups", "list_rules", "list_signatures", "list_snoozed",
                    "list_templates", "plan_batch", "rule_change_status", "scheduled_send_status", "send_status",
                    "snooze_status", "triage_inbox", "list_cleanups", "preview_cleanup", "cleanup_change_status",
                    "review_cleanups", "organize_journal_checkpoint",
                ].sorted())
    }
}

@Suite struct PolicySettingsTests {
    @Test func defaults() throws {
        let s = try PolicySettings()
        #expect(!s.readOnly && !s.sendEnabled)
        #expect(s.accountAllowlist == nil && s.trustedRecipients.isEmpty)
        #expect(s.confirmationTimeout == 600)
        #expect(s.attachmentFolder == NSHomeDirectory() + "/Downloads/Apple Mail MCP")
    }

    @Test func rejectsBadValues() {
        #expect(throws: PolicyError.self) { try PolicySettings(attachmentFolder: "relative/path") }
        #expect(throws: PolicyError.self) { try PolicySettings(attachmentFolder: "/") }
        #expect(throws: PolicyError.self) { try PolicySettings(attachmentFolder: "/a/../b") }
        #expect(throws: PolicyError.self) { try PolicySettings(confirmationTimeout: 0) }
        #expect(throws: PolicyError.self) { try PolicySettings(confirmationTimeout: .nan) }
        #expect(throws: PolicyError.self) { try PolicySettings(confirmationTimeout: 86_401) }
        #expect(throws: PolicyError.self) { try PolicySettings(accountAllowlist: [""]) }
        #expect(throws: PolicyError.self) { try PolicySettings(trustedRecipients: ["Alice@Example.com"]) }
    }

    @Test func decodeAppliesDefaultsAndValidates() throws {
        let decoded = try JSONDecoder().decode(PolicySettings.self, from: Data(#"{"sendEnabled":true}"#.utf8))
        #expect(decoded.sendEnabled && !decoded.readOnly && decoded.confirmationTimeout == 600)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(PolicySettings.self, from: Data(#"{"confirmationTimeout":-5}"#.utf8))
        }
        let round = try JSONDecoder().decode(PolicySettings.self, from: JSONEncoder().encode(decoded))
        #expect(round == decoded)
    }
}
