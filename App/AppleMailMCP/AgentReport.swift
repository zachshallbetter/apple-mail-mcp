import Foundation

/// The agent's own account of itself: `server_status` asked through the shim inside this app, the only client the
/// agent admits (spike S2). Permissions here are the agent's, which the app can't check from its own process.
struct AgentReport: Decodable, Equatable {
    var indexedMessages: Int
    var indexAsOf: String?
    var permissions: [String: String]

    enum CodingKeys: String, CodingKey {
        case indexedMessages = "indexed_messages"
        case indexAsOf = "index_as_of"
        case permissions
    }

    var indexDate: Date? { indexAsOf.flatMap { try? Date($0, strategy: .iso8601) } }

    func access(_ key: String) -> AppModel.Access {
        switch permissions[key] {
        case "granted": .granted
        case "denied": .denied
        case "not_determined": .notDetermined
        default: .unknown
        }
    }

    /// Runs the shim, sends `initialize` and one `server_status` call, and reads the result. Nil if the shim can't
    /// start, the agent doesn't answer within `timeout`, or the reply isn't a status.
    ///
    /// `first` names a tool to call before the status, with no arguments: `list_accounts` asks Mail for addresses, which
    /// makes macOS show its prompt for the agent to control Mail if it hasn't been answered yet.
    static func fetch(shim: URL, first: String? = nil, timeout: TimeInterval = 8) async -> AgentReport? {
        await Task.detached { fetchBlocking(shim: shim, first: first, timeout: timeout) }.value
    }

    private static func fetchBlocking(shim: URL, first: String?, timeout: TimeInterval) -> AgentReport? {
        let process = Process()
        process.executableURL = shim
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }
        var requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"Apple Mail MCP","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        ]
        if let first, first.allSatisfy({ $0.isLetter || $0 == "_" }) {
            requests.append(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":""# + first + #"","arguments":{}}}"#)
        }
        requests.append(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"server_status","arguments":{}}}"#)
        input.fileHandleForWriting.write(Data((requests.joined(separator: "\n") + "\n").utf8))

        let deadline = Date().addingTimeInterval(timeout)
        var buffer = Data()
        let reader = output.fileHandleForReading
        while Date() < deadline {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            for line in buffer.split(separator: UInt8(ascii: "\n")) {
                if let report = parse(Data(line)) { return report }
            }
        }
        return nil
    }

    /// The status inside a JSON-RPC reply with id 2, or nil for any other line.
    static func parse(_ line: Data) -> AgentReport? {
        struct Reply: Decodable {
            struct Result: Decodable {
                var structuredContent: AgentReport?
                var isError: Bool?
            }
            var id: Int?
            var result: Result?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: line), reply.id == 2,
            reply.result?.isError != true
        else { return nil }
        return reply.result?.structuredContent
    }
}
