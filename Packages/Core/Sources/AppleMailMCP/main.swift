import Foundation
import MCPSurface
import MailRuntime
import XPCProtocol

// apple-mail-mcp serves MCP over stdio; stdout carries MCP only, and diagnostics go to stderr.
//
// - Inside the signed app (Apple Mail MCP.app/Contents/Helpers) it is the shim (decision 0006): it relays MCP to the
//   launch agent over XPC and never opens Mail's data or the index.
// - Anywhere else it runs in direct mode, the development path: one process indexes Mail's data, serves MCP and
//   drives Mail.
//
// The main thread must stay free: AppleScriptExecutor runs NSAppleScript there (docs/spikes/s5-live-mail-writes.md).
// Top-level code only awaits, which leaves the main run loop running.

/// Server version. Keep in step with the repository's VERSION file (VERSIONING.md).
let serverVersion = "0.1.0-dev"

@Sendable func log(_ message: String) {
    FileHandle.standardError.write(Data("apple-mail-mcp: \(message)\n".utf8))
}

let server: MailMCPServer
var runtime: MailRuntime?
switch ShimSettings.fromEnclosingApp(executable: Bundle.main.executableURL) {
case .some(.success(let shim)):
    let configuration: XPCConfiguration
    do {
        configuration = try XPCConfiguration(peerRequirement: shim.agentRequirement)
    } catch {
        log("the app's agent requirement is not a valid code signing requirement")
        exit(1)
    }
    let client = XPCMailClient(
        connection: NSXPCConnection(machServiceName: shim.machService, options: []), configuration: configuration)
    server = MailMCPServer(service: client, serverVersion: serverVersion, writeService: client)
    log("relaying MCP to the agent at \(shim.machService)")
case .some(.failure(let error)):
    log("\(error)")
    exit(1)
case .none:
    let support = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/Apple Mail MCP")
    let direct: MailRuntime
    do {
        direct = try MailRuntime(supportDirectory: support, serverVersion: serverVersion, log: log)
    } catch {
        log("\(error)")
        exit(1)
    }
    runtime = direct
    let directServer = MailMCPServer(
        service: direct.readService, serverVersion: serverVersion, writeService: direct.writeService)
    server = directServer
    // New or changed mail tells subscribed clients that their resources may have changed (E7).
    await direct.engine.setChangeObserver { _ in
        do { _ = try await directServer.notifyAllSubscribed() } catch { log("resource notification failed: \(error)") }
    }
    direct.startSync()
    direct.startTimedActions()
}

do {
    try await server.startOnStdio()
    log("serving MCP on stdio (server \(serverVersion))")
    try await server.waitUntilFinished()
} catch {
    log("MCP server failed: \(error)")
    await runtime?.engine.stop()
    exit(1)
}
await runtime?.engine.stop()
