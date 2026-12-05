import Foundation
import MCP
import MailModel
import Testing

@testable import MCPSurface

@Suite("URI templates")
struct URITemplateTests {
    let message = URITemplate("mail://message/{msg_id}")!

    @Test func matchesAndDecodes() {
        #expect(message.match("mail://message/msg_abc") == ["msg_id": "msg_abc"])
        #expect(message.match("mail://message/a%20b%2Fc") == nil)  // decoded value would contain "/"
        #expect(message.match("mail://message/a%20b") == ["msg_id": "a b"])
    }

    @Test(arguments: [
        "mail://message/", "mail://message", "mail://message/a/b", "mail://thread/a", "http://message/a",
        "mail://message/a?x=1", "mail://message/a#f", "mail://message/%zz",
        "mail://message/%00".replacingOccurrences(of: "%00", with: ""),
        "mail://message/" + String(repeating: "a", count: 3000),
    ])
    func rejects(_ uri: String) {
        #expect(message.match(uri) == nil)
    }

    @Test func multiSegmentTemplate() {
        let template = URITemplate("mail://message/{msg_id}/attachment/{n}")!
        #expect(template.match("mail://message/m1/attachment/2") == ["msg_id": "m1", "n": "2"])
        #expect(template.match("mail://message/m1/attachments/2") == nil)
        #expect(template.match("mail://message/m1") == nil)
    }

    @Test(arguments: ["", "mail://", "no-scheme", "mail://a/{}", "mail://a/x{y}", "mail://a//b", "mail://{a"])
    func invalidTemplates(_ template: String) {
        #expect(URITemplate(template) == nil)
    }

    @Test func routes() {
        #expect(MailResources.route("mail://accounts") == .accounts)
        #expect(MailResources.route("mail://mailbox/mbx_1") == .mailbox(id: "mbx_1"))
        #expect(MailResources.route("mail://message/msg_1") == .message(id: "msg_1"))
        #expect(MailResources.route("mail://thread/thr_1") == .thread(id: "thr_1"))
        #expect(MailResources.route("mail://accounts/x") == nil)
        #expect(MailResources.route("mail://message/msg_1/attachment/2") == .attachment(messageID: "msg_1", index: 2))
        #expect(MailResources.route("mail://message/msg_1/attachment/-1") == nil)
        #expect(MailResources.route("mail://message/msg_1/attachment/01") == nil)
        #expect(MailResources.route("mail://message/msg_1/attachment/x") == nil)
        #expect(MailResources.route("mail://other/x") == nil)
    }
}

@Suite("Resources", .mcpGate)
struct ResourceTests {
    @Test func listsAccountsAndTemplates() async throws {
        try await Harness.run { h in
            let resources = try await h.client.listResources().resources
            #expect(resources.map(\.uri) == ["mail://accounts"])
            let templates = try await h.client.listResourceTemplates().templates
            #expect(
                templates.map(\.uriTemplate) == [
                    "mail://mailbox/{mbx_id}", "mail://message/{msg_id}", "mail://thread/{thr_id}",
                    "mail://message/{msg_id}/attachment/{n}",
                ])
        }
    }

    @Test func readsAttachmentTextWithTheUntrustedMarker() async throws {
        try await Harness.run { h in
            let contents = try await h.client.readResource(uri: "mail://message/msg_1/attachment/0")
            let first = try #require(contents.first)
            #expect(first.text?.contains("extracted") == true)
            #expect(first._meta?["untrusted_content"] == .bool(true))
        }
    }

    @Test func readsAccounts() async throws {
        try await Harness.run { h in
            let contents = try await h.client.readResource(uri: "mail://accounts")
            let content = try #require(contents.first)
            #expect(content.uri == "mail://accounts")
            #expect(content.mimeType == "application/json")
            #expect(content._meta?["untrusted_content"] == nil)
            let json = try JSONDecoder().decode(Value.self, from: Data(try #require(content.text).utf8))
            #expect(
                json.objectValue?["accounts"]?.arrayValue?.first?.objectValue?["email_addresses"] == ["me@example.test"]
            )
        }
    }

    @Test func readsMailboxByID() async throws {
        try await Harness.run { h in
            let content = try #require(try await h.client.readResource(uri: "mail://mailbox/mbx_2").first)
            let json = try JSONDecoder().decode(Value.self, from: Data(try #require(content.text).utf8))
            #expect(json.objectValue?["path"] == "[Gmail]/All Mail")
            #expect(json.objectValue?["role"] == "allMail")
        }
    }

    @Test func messageAndThreadResourcesAreMarkedUntrusted() async throws {
        try await Harness.run { h in
            for uri in ["mail://message/msg_1", "mail://thread/thr_1"] {
                let content = try #require(try await h.client.readResource(uri: uri).first)
                #expect(content._meta?["untrusted_content"] == .bool(true), "\(uri)")
                let json = try JSONDecoder().decode(Value.self, from: Data(try #require(content.text).utf8))
                if uri.contains("message") {
                    let subject = json.objectValue?["summary"]?.objectValue?["subject"]?.objectValue
                    #expect(subject?["untrusted_content"] == .bool(true))
                }
            }
        }
    }

    @Test func unknownURIsAndMissingEntitiesAreResourceNotFound() async throws {
        let fake = FakeMailService()
        try await Harness.run(fake: fake) { h in
            for uri in ["mail://nothing", "mail://message/a/b", "mail://mailbox/mbx_missing"] {
                do {
                    _ = try await h.client.readResource(uri: uri)
                    Issue.record("expected an error for \(uri)")
                } catch let error as MCPError {
                    #expect(error.code == MailResources.resourceNotFoundCode, "\(uri)")
                }
            }
            await fake.setFailure(.notFound(id: "msg_9"))
            do {
                _ = try await h.client.readResource(uri: "mail://message/msg_9")
                Issue.record("expected an error")
            } catch let error as MCPError {
                #expect(error.code == MailResources.resourceNotFoundCode)
            }
        }
    }

    @Test func otherServiceErrorsKeepTheirCodeInTheMessage() async throws {
        let fake = FakeMailService()
        await fake.setFailure(.permissionMissing(.fullDiskAccess))
        try await Harness.run(fake: fake) { h in
            do {
                _ = try await h.client.readResource(uri: "mail://accounts")
                Issue.record("expected an error")
            } catch let error as MCPError {
                #expect("\(error)".contains("permission_missing"))
            }
        }
    }
}

@Suite("Subscriptions and logging", .mcpGate)
struct SubscriptionAndLoggingTests {
    @Test func notifyAllReachesEverySubscribedResource() async throws {
        try await Harness.run { h in
            #expect(try await h.server.notifyAllSubscribed() == 0)
            try await h.client.subscribeToResource(uri: "mail://message/msg_1")
            try await h.client.subscribeToResource(uri: "mail://accounts")
            #expect(try await h.server.notifyAllSubscribed() == 2)
            #expect(
                await eventually { Set(await h.events.updatedURIs) == ["mail://message/msg_1", "mail://accounts"] })
        }
    }

    @Test func updatesFlowOnlyForSubscribedURIs() async throws {
        try await Harness.run { h in
            let a = "mail://message/msg_1"
            let b = "mail://thread/thr_1"
            #expect(try await h.server.notifyResourceUpdated(uri: a) == false)  // nothing subscribed yet

            try await h.client.subscribeToResource(uri: a)
            #expect(try await h.server.notifyResourceUpdated(uri: b) == false)
            #expect(try await h.server.notifyResourceUpdated(uri: a) == true)
            #expect(await eventually { await h.events.updatedURIs == [a] })

            // Unsubscribe via the raw request: the client API has no wrapper at 0.12.1, and
            // `ResourceUnsubscribe.Parameters` has no public initializer, so build it by decoding.
            let parameters = try JSONDecoder().decode(
                ResourceUnsubscribe.Parameters.self, from: Data("{\"uri\":\"\(a)\"}".utf8))
            let context = try await h.client.send(ResourceUnsubscribe.request(parameters))
            _ = try await context.value
            try await h.client.subscribeToResource(uri: b)
            #expect(try await h.server.notifyResourceUpdated(uri: a) == false)
            #expect(try await h.server.notifyResourceUpdated(uri: b) == true)
            #expect(await eventually { await h.events.updatedURIs == [a, b] })
        }
    }

    @Test func subscribingToAnUnknownResourceIsRejected() async throws {
        try await Harness.run { h in
            do {
                try await h.client.subscribeToResource(uri: "mail://nothing")
                Issue.record("expected an error")
            } catch let error as MCPError {
                #expect(error.code == -32602)
            }
            #expect(try await h.server.notifyResourceUpdated(uri: "mail://nothing") == false)
        }
    }

    @Test func logLevelFiltersOutgoingMessages() async throws {
        try await Harness.run { h in
            try await h.client.setLoggingLevel(.warning)
            await h.server.log(level: .debug, logger: "t", data: "debug")
            await h.server.log(level: .info, logger: "t", data: "info")
            await h.server.log(level: .warning, logger: "t", data: "warning")
            await h.server.log(level: .emergency, logger: "t", data: "emergency")
            #expect(await eventually { await h.events.logs.count >= 2 })
            let levels = await h.events.logs.map(\.level)
            #expect(levels == [.warning, .emergency])

            try await h.client.setLoggingLevel(.debug)
            await h.server.log(level: .debug, logger: "t", data: "debug2")
            #expect(await eventually { await h.events.logs.count == 3 })
        }
    }

    @Test func toolFailuresAreLoggedByCodeOnly() async throws {
        let fake = FakeMailService()
        await fake.setFailure(.notFound(id: "msg_SECRET"))
        try await Harness.run(fake: fake) { h in
            _ = try await h.call("get_message", ["id": "msg_SECRET"])
            #expect(await eventually { await h.events.logs.contains { $0.level == .info } })
            let logs = await h.events.logs
            let info = try #require(logs.first { $0.level == .info })
            #expect(info.data.objectValue?["error_code"] == "not_found")
            #expect(info.data.objectValue?["tool"] == "get_message")
            #expect(!"\(info.data)".contains("SECRET"))

            // At warning, info-level failure logs are filtered but internal errors still arrive.
            try await h.client.setLoggingLevel(.warning)
            let before = await h.events.logs.count
            _ = try await h.call("get_message", ["id": "msg_SECRET"])
            await fake.setFailure(.internalError(reason: "x"))
            _ = try await h.call("list_accounts")
            #expect(await eventually { await h.events.logs.count == before + 1 })
            #expect(await h.events.logs.last?.level == .error)
        }
    }
}
