import Foundation
import Testing

@testable import AppleMailMCP

/// The executable is the shim only inside the signed app, and a broken app bundle stops it (decision 0006).
@Suite struct ShimSettingsTests {
    private func makeApp(info: [String: Any]?) throws -> (root: URL, executable: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shim-\(UUID().uuidString)")
        let helpers = root.appendingPathComponent("Test.app/Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let executable = helpers.appendingPathComponent("apple-mail-mcp")
        try Data().write(to: executable)
        if let info {
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: root.appendingPathComponent("Test.app/Contents/Info.plist"))
        }
        return (root, executable)
    }

    /// Contents/MacOS is the app's own executable, never the shim (helpers there break opening the app).
    @Test func contentsMacOSIsNotTheShim() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shim-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let macOS = root.appendingPathComponent("Test.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        #expect(ShimSettings.fromEnclosingApp(executable: macOS.appendingPathComponent("apple-mail-mcp")) == nil)
    }

    @Test func outsideAnAppBundleIsDirectMode() {
        #expect(ShimSettings.fromEnclosingApp(executable: URL(fileURLWithPath: "/usr/local/bin/apple-mail-mcp")) == nil)
        #expect(ShimSettings.fromEnclosingApp(executable: nil) == nil)
    }

    @Test func insideTheAppReadsTheAgentSettings() throws {
        let app = try makeApp(info: ["AMMMachService": "x.agent.xpc", "AMMAgentRequirement": "identifier \"x.agent\""])
        defer { try? FileManager.default.removeItem(at: app.root) }
        let result = try #require(ShimSettings.fromEnclosingApp(executable: app.executable))
        #expect(
            try result.get() == ShimSettings(machService: "x.agent.xpc", agentRequirement: "identifier \"x.agent\""))
    }

    @Test func anAppWithoutTheKeysFailsInsteadOfFallingBack() throws {
        let missing = try makeApp(info: ["AMMMachService": "x.agent.xpc"])
        defer { try? FileManager.default.removeItem(at: missing.root) }
        let result = try #require(ShimSettings.fromEnclosingApp(executable: missing.executable))
        #expect(throws: ShimSettings.Invalid.self) { try result.get() }

        let unreadable = try makeApp(info: nil)
        defer { try? FileManager.default.removeItem(at: unreadable.root) }
        let none = try #require(ShimSettings.fromEnclosingApp(executable: unreadable.executable))
        #expect(throws: ShimSettings.Invalid.self) { try none.get() }
    }
}
