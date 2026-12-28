import Foundation
import MCP
import MailModel
import Testing

@testable import MCPSurface

struct ToolCase: Sendable, CustomTestStringConvertible {
    var name: String
    var arguments: [String: Value]
    var carriesMessageContent: Bool
    var testDescription: String { name }
}

let toolCases: [ToolCase] = [
    ToolCase(name: "list_accounts", arguments: [:], carriesMessageContent: false),
    ToolCase(name: "list_mailboxes", arguments: [:], carriesMessageContent: false),
    ToolCase(name: "search_messages", arguments: ["query": "from:ann"], carriesMessageContent: true),
    ToolCase(name: "get_message", arguments: ["id": "msg_1"], carriesMessageContent: true),
    ToolCase(name: "get_messages", arguments: ["ids": ["msg_1", "msg_2"]], carriesMessageContent: true),
    ToolCase(name: "get_thread", arguments: ["id": "thr_1"], carriesMessageContent: true),
    ToolCase(name: "get_thread_summary", arguments: ["id": "thr_1"], carriesMessageContent: true),
    ToolCase(name: "get_attachment", arguments: ["message_id": "msg_1", "index": 0], carriesMessageContent: true),
    ToolCase(name: "list_drafts", arguments: [:], carriesMessageContent: true),
    ToolCase(name: "find_awaiting_reply", arguments: ["days": 2], carriesMessageContent: true),
    ToolCase(name: "list_changes", arguments: ["cursor": "c1.ab.1"], carriesMessageContent: true),
    ToolCase(name: "semantic_search", arguments: ["query": "the lease renewal"], carriesMessageContent: true),
    ToolCase(name: "server_status", arguments: [:], carriesMessageContent: false),
    ToolCase(name: "search_people", arguments: ["query": "ann"], carriesMessageContent: true),
    ToolCase(name: "get_person", arguments: ["email": "ann@example.com"], carriesMessageContent: true),
    ToolCase(name: "resolve_recipients", arguments: ["names": ["Ann"]], carriesMessageContent: true),
    ToolCase(name: "list_subscriptions", arguments: ["days": 30], carriesMessageContent: true),
    ToolCase(name: "list_invites", arguments: ["include_past": true], carriesMessageContent: true),
    ToolCase(name: "get_invite", arguments: ["message_id": "msg_inv"], carriesMessageContent: true),
    ToolCase(name: "check_invite", arguments: ["message_id": "msg_inv"], carriesMessageContent: true),
]

@Suite("Tools")
struct ToolTests {
    @Test func listsExactlyTheReadTools() async throws {
        try await Harness.run { h in
            let names = try await h.tools().map(\.name)
            #expect(names == toolCases.map(\.name))
        }
    }

    @Test func serverAdvertisesCapabilitiesAndInstructions() async throws {
        try await Harness.run { h in
            let result = h.connection
            #expect(result.serverInfo?.name == MailMCPServer.serverName)
            #expect(result.capabilities.tools != nil)
            #expect(result.capabilities.resources?.subscribe == true)
            #expect(result.capabilities.logging != nil)
            #expect(result.instructions?.contains("untrusted") == true)
        }
    }

    /// The harness client offers 2026-07-28 first (the SDK default); the server answers with the handshake revision
    /// it targets until E11.
    @Test func clientsOfferingTheStatelessProtocolFallBackToTheHandshake() async throws {
        try await Harness.run { h in
            #expect(h.connection.protocolVersion == "2025-11-25")
            #expect(h.connection.isStateless == false)
        }
    }

    @Test func everyToolDeclaresAllFourHintsAndSchemas() async throws {
        try await Harness.run { h in
            for tool in try await h.tools() {
                #expect(tool.annotations.readOnlyHint == true, "\(tool.name)")
                #expect(tool.annotations.destructiveHint == false, "\(tool.name)")
                #expect(tool.annotations.idempotentHint == true, "\(tool.name)")
                #expect(tool.annotations.openWorldHint == false, "\(tool.name)")
                #expect(tool.outputSchema != nil, "\(tool.name)")
                #expect(tool.inputSchema.objectValue?["type"]?.stringValue == "object")
                // Inputs are closed: unknown arguments are rejected.
                #expect(tool.inputSchema.objectValue?["additionalProperties"] == .bool(false), "\(tool.name)")
                #expect(SchemaValidator.unsupportedKeywords(in: tool.inputSchema).isEmpty, "\(tool.name)")
                #expect(SchemaValidator.unsupportedKeywords(in: tool.outputSchema ?? .null).isEmpty, "\(tool.name)")
            }
        }
    }

    @Test func limitsMatchPRD() async throws {
        try await Harness.run { h in
            let tools = try await h.tools()
            let search = try #require(tools.first { $0.name == "search_messages" })
            let limit = search.inputSchema.objectValue?["properties"]?.objectValue?["limit"]?.objectValue
            #expect(limit?["maximum"] == .int(100))
            #expect(limit?["minimum"] == .int(1))
            let batch = try #require(tools.first { $0.name == "get_messages" })
            let ids = batch.inputSchema.objectValue?["properties"]?.objectValue?["ids"]?.objectValue
            #expect(ids?["maxItems"] == .int(25))
        }
    }

    @Test(arguments: toolCases)
    func structuredContentValidatesAgainstOutputSchema(_ testCase: ToolCase) async throws {
        try await Harness.run { h in
            let tool = try #require(try await h.tools().first { $0.name == testCase.name })
            let schema = try #require(tool.outputSchema)
            let result = try await h.call(testCase.name, testCase.arguments)

            #expect(result.isError != true)
            let structured = try #require(result.structuredContent)
            #expect(throws: Never.self) { try SchemaValidator.validate(structured, against: schema) }
            #expect(undeclaredKeys(structured, schema).isEmpty, "\(undeclaredKeys(structured, schema))")

            // Text content carries the same JSON for clients that only render `content`.
            let text = try #require(result.firstText)
            let reparsed = try JSONDecoder().decode(Value.self, from: Data(text.utf8))
            #expect(reparsed == structured)

            // Untrusted marker on text content only where message content can appear (decision 0011).
            let marker = result.firstTextMeta?["untrusted_content"]
            #expect(marker == (testCase.carriesMessageContent ? .bool(true) : nil))
        }
    }

    @Test func untrustedMarkerInsideStructuredContent() async throws {
        try await Harness.run { h in
            let result = try await h.call("get_message", ["id": "msg_1"])
            let structured = try #require(result.structuredContent?.objectValue)
            let summary = try #require(structured["summary"]?.objectValue)
            for path in [summary["subject"], summary["snippet"], structured["body"], structured["raw"]] {
                #expect(path?.objectValue?["untrusted_content"] == .bool(true))
            }
            let attachment = try #require(structured["attachments"]?.arrayValue?.first?.objectValue)
            #expect(attachment["filename"]?.objectValue?["untrusted_content"] == .bool(true))
        }
    }

    @Test func wireNamesAreSnakeCaseWithIsoDates() async throws {
        try await Harness.run { h in
            let search = try #require(
                try await h.call("search_messages", ["query": "x"]).structuredContent?.objectValue)
            #expect(search["next_cursor"] == .string("cur_2"))
            #expect(search["index_as_of"]?.stringValue?.hasSuffix("Z") == true)
            let item = try #require(search["items"]?.arrayValue?.first?.objectValue)
            #expect(item["mailbox_ids"]?.arrayValue?.count == 2)
            #expect(item["has_attachments"] == .bool(true))
            #expect(item["flags"]?.objectValue?["flag_color"] == .int(2))
            let detail = try #require(
                try await h.call("get_message", ["id": "m"]).structuredContent?.objectValue)
            #expect(detail["message_id_header"] == .string("abc@example.test"))
            #expect(detail["raw_truncated"] == .bool(false))
        }
    }

    @Test func serverStatusPermissionsAreAnObject() async throws {
        try await Harness.run { h in
            let status = try #require(try await h.call("server_status").structuredContent?.objectValue)
            #expect(
                status["permissions"]
                    == .object([
                        "full_disk_access": "granted", "automation_mail": "not_determined", "contacts": "denied",
                    ]))
            #expect(status["send_policy_enabled"] == .bool(false))
        }
    }

    @Test func searchPassesArgumentsAndDefaults() async throws {
        let fake = FakeMailService()
        try await Harness.run(fake: fake) { h in
            _ = try await h.call("search_messages", ["query": "is:unread"])
            _ = try await h.call(
                "search_messages", ["query": "\"a b\"", "limit": 100, "cursor": "c1", "sort": "relevance"])
        }
        let requests = await fake.searchRequests
        #expect(requests[0] == SearchRequest(query: "is:unread", limit: 25, cursor: nil, sort: .newest))
        #expect(requests[1] == SearchRequest(query: "\"a b\"", limit: 100, cursor: "c1", sort: .relevance))
    }

    @Test func otherToolsPassArguments() async throws {
        let fake = FakeMailService()
        try await Harness.run(fake: fake) { h in
            _ = try await h.call("get_message", ["id": "msg_9", "mailbox_id": "mbx_2", "format": "raw_headers"])
            _ = try await h.call("get_message", ["id": "msg_9"])
            _ = try await h.call("get_messages", ["ids": .array((0..<25).map { .string("msg_\($0)") })])
            _ = try await h.call("get_thread", ["id": "thr_7"])
            _ = try await h.call("get_attachment", ["message_id": "msg_9", "index": 3, "mode": "save"])
            _ = try await h.call("list_mailboxes", ["account_id": "acc_1"])
            _ = try await h.call("list_drafts")
        }
        let get = await fake.getMessageArgs
        #expect(get[0].id == "msg_9" && get[0].mailboxID == "mbx_2" && get[0].format == .rawHeaders)
        #expect(get[1].mailboxID == nil && get[1].format == .text)
        #expect(await fake.getMessagesIDs.first?.count == 25)
        #expect(await fake.getThreadIDs == ["thr_7"])
        let attachment = await fake.attachmentArgs
        #expect(attachment[0].messageID == "msg_9" && attachment[0].index == 3 && attachment[0].mode == .save)
        #expect(await fake.accountFilters == ["acc_1", nil])
    }

    @Test func stringsShapedLikeDataURLsSurviveBothDirections() async throws {
        let dataURL = "data:text/plain;base64,QQ=="
        let value = try MailJSON.value(Fixture.summary(subject: dataURL))
        #expect(value.objectValue?["subject"]?.objectValue?["text"] == .string(dataURL))

        let fake = FakeMailService()
        try await Harness.run(fake: fake) { h in
            _ = try await h.call("search_messages", ["query": .string(dataURL)])
        }
        #expect(await fake.searchRequests.first?.query == dataURL)
    }

    @Test func unknownToolIsAProtocolError() async throws {
        try await Harness.run { h in
            do {
                _ = try await h.call("move_messages", [:])
                Issue.record("expected a protocol error")
            } catch let error as MCPError {
                #expect(error.code == -32602)
            }
        }
    }

    @Test func duplicateToolNamesAreRejected() throws {
        let duplicate = ToolDefinition(
            name: "list_accounts", title: "x", description: "x", inputSchema: Schema.object([:], closed: true),
            outputSchema: Schema.object([:]), annotations: ToolDefinition.readOnly(title: "x"),
            carriesMessageContent: false
        ) { _ in .object([:]) }
        #expect(throws: MailMCPServer.ConfigurationError.duplicateTool("list_accounts")) {
            try MailMCPServer(service: FakeMailService(), serverVersion: "0", additionalTools: [duplicate])
        }
    }
}

@Suite("Input validation")
struct InputValidationTests {
    struct Bad: Sendable, CustomTestStringConvertible {
        var tool: String
        var arguments: [String: Value]
        var field: String
        var testDescription: String { "\(tool) \(field)" }
    }

    static let bad: [Bad] = [
        Bad(tool: "search_messages", arguments: [:], field: "query"),
        Bad(tool: "search_messages", arguments: ["query": ""], field: "query"),
        Bad(tool: "search_messages", arguments: ["query": 5], field: "query"),
        Bad(tool: "search_messages", arguments: ["query": "x", "limit": 101], field: "limit"),
        Bad(tool: "search_messages", arguments: ["query": "x", "limit": 0], field: "limit"),
        Bad(tool: "search_messages", arguments: ["query": "x", "limit": 1.5], field: "limit"),
        Bad(tool: "search_messages", arguments: ["query": "x", "sort": "random"], field: "sort"),
        Bad(tool: "search_messages", arguments: ["query": "x", "extra": true], field: "extra"),
        Bad(tool: "get_message", arguments: ["id": "m", "format": "html"], field: "format"),
        Bad(tool: "get_message", arguments: [:], field: "id"),
        Bad(tool: "get_messages", arguments: ["ids": []], field: "ids"),
        Bad(tool: "get_messages", arguments: ["ids": .array((0..<26).map { .string("m\($0)") })], field: "ids"),
        Bad(tool: "get_messages", arguments: ["ids": ["a", 3]], field: "ids[1]"),
        Bad(tool: "get_thread", arguments: ["id": ""], field: "id"),
        Bad(tool: "get_attachment", arguments: ["message_id": "m", "index": -1], field: "index"),
        Bad(tool: "get_attachment", arguments: ["message_id": "m", "index": 0, "mode": "open"], field: "mode"),
        Bad(tool: "list_accounts", arguments: ["account_id": "a"], field: "account_id"),
        Bad(tool: "list_mailboxes", arguments: ["account_id": ""], field: "account_id"),
        Bad(tool: "server_status", arguments: ["verbose": true], field: "verbose"),
    ]

    @Test(arguments: bad)
    func rejectedBeforeReachingTheService(_ bad: Bad) async throws {
        let fake = FakeMailService()
        try await Harness.run(fake: fake) { h in
            let result = try await h.call(bad.tool, bad.arguments)
            #expect(result.isError == true)
            #expect(result.errorCode == "invalid_argument")
            #expect(result.structuredContent == nil)
            let field = result.errorDetails?["field"]?.stringValue ?? ""
            #expect(field.contains(bad.field), "field was \(field)")
        }
        #expect(await fake.calls.isEmpty)
    }
}

@Suite("Schema validator")
struct SchemaValidatorTests {
    let schema = Schema.object(
        [
            "n": Schema.integerArg(description: "n", minimum: 1, maximum: 3),
            "s": Schema.enumeration(SearchSort.self),
            "l": Schema.array(of: Schema.string, ["maxItems": .int(1)]),
            "m": .object(["type": "object", "additionalProperties": Schema.boolean]),
        ], required: ["n"], closed: true)

    @Test func acceptsValid() throws {
        try SchemaValidator.validate(
            .object(["n": 2, "s": "oldest", "l": ["a"], "m": .object(["k": true])]), against: schema)
        try SchemaValidator.validate(.object(["n": .double(2.0)]), against: schema)
    }

    @Test(arguments: [
        (Value.object([:]), "$.n"),
        (.object(["n": 0]), "$.n"),
        (.object(["n": 4]), "$.n"),
        (.object(["n": "2"]), "$.n"),
        (.object(["n": 2, "s": "x"]), "$.s"),
        (.object(["n": 2, "l": ["a", "b"]]), "$.l"),
        (.object(["n": 2, "l": [1]]), "$.l[0]"),
        (.object(["n": 2, "m": .object(["k": 1])]), "$.m.k"),
        (.object(["n": 2, "z": 1]), "$.z"),
        (.array([]), "$"),
    ])
    func rejectsInvalid(_ value: Value, _ path: String) {
        #expect(throws: SchemaViolation.self) { try SchemaValidator.validate(value, against: schema) }
        do {
            try SchemaValidator.validate(value, against: schema)
        } catch {
            #expect(error.path == path)
        }
    }

    @Test func maxLengthCountsCharactersNotBytes() throws {
        let bounded = Schema.object(["s": Schema.stringArg(description: "s", maxLength: 3)], closed: true)
        try SchemaValidator.validate(.object(["s": "abc"]), against: bounded)
        try SchemaValidator.validate(.object(["s": "\u{00E9}\u{00E9}\u{00E9}"]), against: bounded)
        #expect(throws: SchemaViolation.self) {
            try SchemaValidator.validate(.object(["s": "abcd"]), against: bounded)
        }
        #expect(SchemaValidator.validatingKeywords.contains("maxLength"))
        #expect(SchemaValidator.unsupportedKeywords(in: bounded).isEmpty)
    }

    @Test func violationNeverCarriesTheValue() {
        do {
            try SchemaValidator.validate(.object(["n": "SECRET-BODY"]), against: schema)
        } catch {
            #expect(!error.reason.contains("SECRET-BODY"))
        }
    }

    @Test func reportsKeywordsItDoesNotCheck() {
        let schema = Value.object([
            "type": "string", "pattern": "x", "properties": .object(["a": .object(["oneOf": []])]),
        ])
        #expect(SchemaValidator.unsupportedKeywords(in: schema) == ["pattern", "oneOf"])
    }
}

@Suite("Output validation and unknown errors")
struct OutputValidationTests {
    private func tool(
        name: String, output: Value, handler: @escaping @Sendable (ToolArguments) async throws -> Value
    ) -> ToolDefinition {
        ToolDefinition(
            name: name, title: name, description: name, inputSchema: Schema.object([:], closed: true),
            outputSchema: output, annotations: ToolDefinition.readOnly(title: name), carriesMessageContent: false,
            handler: handler)
    }

    @Test func resultThatViolatesItsSchemaIsAnInternalErrorNotAMalformedResult() async throws {
        let bad = tool(name: "bad_output", output: Schema.object(["x": Schema.integer], required: ["x"])) { _ in
            .object(["x": "not an integer"])
        }
        try await Harness.run(additionalTools: [bad]) { h in
            let result = try await h.call("bad_output")
            #expect(result.isError == true)
            #expect(result.errorCode == "internal_error")
            #expect(result.structuredContent == nil)
            #expect(result.errorDetails?["output_violation"]?.stringValue == "$.x: expected integer, found string")
        }
    }

    @Test func unknownErrorsBecomeInternalErrorWithoutLeakingTheirText() async throws {
        struct Boom: Error, CustomStringConvertible { var description: String { "secret path /Users/x" } }
        let boom = tool(name: "boom", output: Schema.object([:])) { _ in throw Boom() }
        try await Harness.run(additionalTools: [boom]) { h in
            let result = try await h.call("boom")
            #expect(result.isError == true)
            #expect(result.errorCode == "internal_error")
            #expect(result.firstText?.contains("secret") == false)
        }
    }
}
