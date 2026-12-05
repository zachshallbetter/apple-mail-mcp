import Foundation
import MCP
import MailModel
import Testing

@testable import MCPSurface

#if canImport(System)
    import System
#else
    @preconcurrency import SystemPackage
#endif

@Suite("Cancellation and transports", .mcpGate)
struct CancellationAndTransportTests {
    @Test func cancellingARequestCancelsTheServiceCall() async throws {
        let fake = FakeMailService()
        await fake.setBlockGetMessage(true)
        try await Harness.run(fake: fake) { h in
            let context = try await h.client.send(
                CallTool.request(.init(name: "get_message", arguments: ["id": "msg_1"])))
            #expect(await eventually { await fake.getMessageStarted })
            #expect(await fake.observedCancellation == false)

            try await h.client.cancelRequest(context.requestID, reason: "test")
            #expect(await eventually { await fake.observedCancellation })

            // The server is still responsive afterwards.
            await fake.setBlockGetMessage(false)
            let next = try await h.call("get_message", ["id": "msg_2"])
            #expect(next.isError != true)
        }
    }

    @Test func requestsRunConcurrently() async throws {
        let fake = FakeMailService()
        await fake.setBlockGetMessage(true)
        try await Harness.run(fake: fake) { h in
            let blocked = try await h.client.send(
                CallTool.request(.init(name: "get_message", arguments: ["id": "msg_1"])))
            #expect(await eventually { await fake.getMessageStarted })
            // A second tool answers while the first is still waiting on the service.
            let status = try await h.call("list_accounts")
            #expect(status.isError != true)
            try await h.client.cancelRequest(blocked.requestID)
            #expect(await eventually { await fake.observedCancellation })
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func servesOverStdioTransportOnPipes() async throws {
        let clientToServer = Pipe()
        let serverToClient = Pipe()
        let serverTransport = StdioTransport(
            input: FileDescriptor(rawValue: clientToServer.fileHandleForReading.fileDescriptor),
            output: FileDescriptor(rawValue: serverToClient.fileHandleForWriting.fileDescriptor))
        let clientTransport = StdioTransport(
            input: FileDescriptor(rawValue: serverToClient.fileHandleForReading.fileDescriptor),
            output: FileDescriptor(rawValue: clientToServer.fileHandleForWriting.fileDescriptor))

        let server = MailMCPServer(service: FakeMailService(), serverVersion: "0.1.0")
        let client = Client(name: "stdio-client", version: "1")
        try await server.start(transport: serverTransport)
        _ = try await client.connect(transport: clientTransport)

        let context = try await client.send(CallTool.request(.init(name: "server_status", arguments: [:])))
        let result = try await context.value
        #expect(result.isError != true)
        #expect(result.structuredContent?.objectValue?["server_version"] == "0.1.0")

        await client.disconnect()
        await server.stop()
        for handle in [
            clientToServer.fileHandleForReading, clientToServer.fileHandleForWriting,
            serverToClient.fileHandleForReading, serverToClient.fileHandleForWriting,
        ] {
            try? handle.close()
        }
    }
}
