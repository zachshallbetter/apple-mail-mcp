import Foundation
import MCP
import MCPSurface
import MailModel

// Prints the tools, prompts, resources and resource templates a client sees from MailMCPServer with a write
// service and mailbox management on (the shim and direct mode both register every tool). No handler runs.

let server = MailMCPServer(service: StubService(), serverVersion: "reference", writeService: StubService())
let client = Client(name: "tool-reference", version: "1")
let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
try await server.start(transport: serverTransport)
_ = try await client.connect(transport: clientTransport)

let tools = try await client.listTools().tools
let prompts = try await client.listPrompts().prompts
let resources = try await client.listResources().resources
let templates = try await client.listResourceTemplates().templates

struct Surface: Encodable {
    var tools: [Tool]
    var prompts: [Prompt]
    var resources: [Resource]
    var resourceTemplates: [Resource.Template]
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
let data = try encoder.encode(
    Surface(tools: tools, prompts: prompts, resources: resources, resourceTemplates: templates))
FileHandle.standardOutput.write(data)
FileHandle.standardOutput.write(Data("\n".utf8))
await client.disconnect()
await server.stop()
