import Foundation
import MailModel
import Testing

@testable import MailScripting

/// Decision 0020: the bridge's rule calls, in the shape the library uses.
@Suite struct RuleBridgeTests {
    private func snapshot(
        name: String = "Invoices",
        conditions: [ScriptValue] = [
            .list([.string("from header"), .string("does contain value"), .string("billing"), .string("")])
        ],
        move: ScriptValue = .list([.string("ACC-1"), .list([.string("Receipts")])]), sound: ScriptValue = .string("")
    ) -> ScriptValue {
        .list([
            .string(name), .bool(true), .bool(false), .bool(true), .list(conditions), move, .list([]), .bool(true),
            .bool(true), .int(2), .string("blue"), .bool(false), .bool(false), .string(""), .string(""), .string(""),
            sound,
        ])
    }

    @Test func listDecodesEveryField() async throws {
        let (bridge, executor) = makeBridge { _ in .list([.string("ok"), .list([self.snapshot()])]) }
        let rules = try await bridge.listRules()
        #expect(executor.calls.first?.handler == .listRules)
        let rule = try #require(rules.first)
        #expect(rule.name == "Invoices" && rule.enabled && !rule.allConditionsMustBeMet && rule.stopEvaluatingRules)
        #expect(rule.conditions == [RuleCondition(type: .from, qualifier: .contains, expression: "billing")])
        #expect(rule.moveTarget == MailboxRef(accountID: "ACC-1", path: ["Receipts"]) && rule.copyTarget == nil)
        #expect(rule.markRead && rule.markFlagged && rule.flagIndex == 2 && rule.color == .blue)
        #expect(rule.sendingActions.isEmpty)
    }

    @Test func sendingActionsAreNamed() async throws {
        let (bridge, _) = makeBridge { _ in .list([.string("ok"), .list([self.snapshot(sound: .string("Basso"))])]) }
        #expect(try await bridge.listRules().first?.sendingActions == ["sound"])
    }

    /// An unknown condition type is an error, never a guess.
    @Test func unknownConditionTypeIsRefused() async {
        let odd: ScriptValue = .list([.string("sender is a robot"), .string("none"), .string(""), .string("")])
        let (bridge, _) = makeBridge { _ in .list([.string("ok"), .list([self.snapshot(conditions: [odd])])]) }
        await #expect(throws: MailServiceError.self) { _ = try await bridge.listRules() }
    }

    @Test func saveEncodesTheSpecInOrder() async throws {
        let (bridge, executor) = makeBridge { _ in .list([.string("ok"), self.snapshot()]) }
        let spec = RuleScriptSpec(
            name: "Invoices", enabled: true, allConditionsMustBeMet: false, stopEvaluatingRules: true,
            conditions: [RuleCondition(type: .headerKey, qualifier: .equalTo, expression: "x", header: "X-Tag")],
            moveTarget: MailboxRef(accountID: "ACC-1", path: ["Receipts"]), copyTarget: nil, markRead: true,
            markFlagged: false, flagIndex: nil, color: .none, highlightText: false, delete: false)
        _ = try await bridge.saveRule(existingName: "Old name", spec: spec)
        let call = try #require(executor.calls.first)
        #expect(call.handler == .saveRule)
        #expect(call.parameters[0] == .string("Old name"))
        let s = try #require(call.parameters[1].listValue)
        #expect(s.count == 13)
        #expect(
            s[4] == .list([.list([.string("header key"), .string("equal to value"), .string("x"), .string("X-Tag")])]))
        #expect(s[5] == .list([.string("ACC-1"), .list([.string("Receipts")])]) && s[6] == .list([]))
        #expect(s[9] == .int(-1) && s[10] == .string("none"))
    }

    @Test func statusesMapToTypedErrors() async {
        for (status, check) in [
            ("rule_not_found", { (e: MailServiceError) in e == .notFound(id: "R") }),
            ("not_deleted", { (e: MailServiceError) in if case .verificationFailed = e { true } else { false } }),
            (
                "exists",
                { (e: MailServiceError) in if case .invalidArgument(field: "name", _) = e { true } else { false } }
            ),
        ] as [(String, (MailServiceError) -> Bool)] {
            let (bridge, _) = makeBridge { _ in .list([.string(status)]) }
            do throws(MailServiceError) {
                try await bridge.deleteRule(named: "R")
                Issue.record("no error for \(status)")
            } catch {
                #expect(check(error), "\(status): \(error)")
            }
        }
    }

    /// Every Mail condition type, qualifier and colour round-trips through its script name.
    @Test func scriptNamesRoundTrip() {
        for type in RuleConditionType.allCases { #expect(RuleConditionType(scriptName: type.scriptName) == type) }
        for qualifier in RuleQualifier.allCases {
            #expect(RuleQualifier(scriptName: qualifier.scriptName) == qualifier)
        }
        #expect(RuleConditionType.allCases.count == 19 && RuleQualifier.allCases.count == 8)
        #expect(MailScriptLibrary.source.contains("if t is \"sender is VIP\" then return sender is VIP"))
    }
}
