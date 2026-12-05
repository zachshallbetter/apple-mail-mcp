import Foundation
import MCP
import MailModel
import Testing

@testable import MCPSurface

@Suite("Error mapping", .mcpGate)
struct ErrorMappingTests {
    @Test func samplesCoverEveryCase() {
        for (error, code) in ErrorSamples.all {
            #expect(ErrorSamples.expectedCode(error) == code)
        }
        #expect(Set(ErrorSamples.all.map(\.code)) == Set(ToolErrorCode.allCases.map(\.rawValue)))
        #expect(ErrorSamples.all.count == ToolErrorCode.allCases.count)
    }

    @Test(arguments: ErrorSamples.all.map { $0.code })
    func everyServiceErrorBecomesAToolErrorResult(_ code: String) async throws {
        let sample = try #require(ErrorSamples.all.first { $0.code == code })
        let fake = FakeMailService()
        await fake.setFailure(sample.error)
        try await Harness.run(fake: fake) { h in
            for testCase in toolCases {
                let result = try await h.call(testCase.name, testCase.arguments)
                #expect(result.isError == true, "\(testCase.name)")
                #expect(result.errorCode == code, "\(testCase.name)")
                #expect(result.structuredContent == nil)
                #expect(result.firstTextMeta?["untrusted_content"] == .bool(true))
                #expect(result._meta?["error_code"] == .string(code))
                #expect(result._meta?["untrusted_content"] == .bool(true))
            }
        }
    }

    @Test func detailsCarryTheTypedFields() async throws {
        let fake = FakeMailService()
        try await Harness.run(fake: fake) { h in
            await fake.setFailure(.ambiguous(id: "msg_x", candidateMailboxIDs: ["mbx_1", "mbx_2"]))
            var details = try await h.call("get_message", ["id": "msg_x"]).errorDetails
            #expect(details?["candidate_mailbox_ids"] == ["mbx_1", "mbx_2"])
            await fake.setFailure(.invalidQuery(message: "bad", position: 7))
            details = try await h.call("search_messages", ["query": "x"]).errorDetails
            #expect(details?["position"] == .int(7))
            await fake.setFailure(.permissionMissing(.automationMail))
            details = try await h.call("server_status").errorDetails
            #expect(details?["permission"] == "automation_mail")
        }
    }

    @Test func internalReasonStaysServerSide() async throws {
        let fake = FakeMailService()
        await fake.setFailure(.internalError(reason: "SELECT * FROM secret at /Users/x"))
        try await Harness.run(fake: fake) { h in
            let result = try await h.call("list_accounts")
            let text = try #require(result.firstText)
            #expect(!text.contains("SELECT"))
            #expect(!text.contains("/Users"))
        }
    }
}
