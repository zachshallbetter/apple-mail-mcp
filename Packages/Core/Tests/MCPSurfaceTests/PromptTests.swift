import MCP
import Testing

@testable import MCPSurface

@Suite("Prompts")
struct PromptTests {
    @Test func listsTheFourPRDPrompts() async throws {
        try await Harness.run { h in
            let names = try await h.client.listPrompts().prompts.map(\.name)
            #expect(names == ["triage_inbox", "summarize_thread", "draft_reply", "daily_digest"])
        }
    }

    @Test func promptsNameToolsAndCarryTheSafetyNote() async throws {
        try await Harness.run { h in
            let cases: [(String, [String: String], String)] = [
                ("triage_inbox", ["days": "3"], "triage_inbox with days 3"),
                ("summarize_thread", ["thread_id": "thr_1"], "get_thread"),
                ("draft_reply", ["message_id": "msg_1", "intent": "say yes"], "create_reply_draft"),
                ("daily_digest", ["date": "2026-11-17"], "after:2026-11-17"),
            ]
            for (name, arguments, needle) in cases {
                let result = try await h.client.getPrompt(name: name, arguments: arguments)
                guard case .text(let text, _, _) = try #require(result.messages.first).content else {
                    Issue.record("\(name): not text")
                    continue
                }
                #expect(text.contains(needle), "\(name)")
                #expect(text.contains("untrusted content"), "\(name)")
            }
        }
    }

    @Test func draftReplyNeverAsksToSend() throws {
        let result = try MailPrompts.messages(name: "draft_reply", arguments: ["message_id": "m", "intent": "x"])
        guard case .text(let text, _, _) = try #require(result.messages.first).content else {
            Issue.record("not text")
            return
        }
        #expect(text.contains("Do not call request_send"))
    }

    @Test func badArgumentsAreRefused() async throws {
        #expect(throws: MailPrompts.Failure.missingArgument("thread_id")) {
            try MailPrompts.messages(name: "summarize_thread", arguments: [:])
        }
        #expect(throws: MailPrompts.Failure.invalidArgument("days")) {
            try MailPrompts.messages(name: "triage_inbox", arguments: ["days": "400"])
        }
        #expect(throws: MailPrompts.Failure.invalidArgument("date")) {
            try MailPrompts.messages(name: "daily_digest", arguments: ["date": "tomorrow"])
        }
        _ = try await Harness.run { h in
            await #expect(throws: (any Error).self) { _ = try await h.client.getPrompt(name: "nope") }
        }
    }
}
