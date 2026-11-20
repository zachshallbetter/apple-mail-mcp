import MCP
import MailModel

/// One tool: its MCP description plus the handler that produces `structuredContent`.
///
/// Read tools live in `ReadTools.swift`. Write and send tools (0.2, 0.3) add their own file returning
/// `[ToolDefinition]` and are appended in `MailMCPServer.defaultTools`; nothing else changes.
struct ToolDefinition: Sendable {
    var tool: Tool
    /// True when results can carry message-derived text; the text content block then gets the untrusted marker.
    var carriesMessageContent: Bool
    /// Receives arguments already validated against `tool.inputSchema`. May throw `MailServiceError`.
    var handler: @Sendable (ToolArguments) async throws -> Value

    var name: String { tool.name }

    init(
        name: String, title: String, description: String, inputSchema: Value, outputSchema: Value,
        annotations: Tool.Annotations, carriesMessageContent: Bool,
        handler: @escaping @Sendable (ToolArguments) async throws -> Value
    ) {
        var annotations = annotations
        annotations.title = title
        tool = Tool(
            name: name, title: title, description: description, inputSchema: inputSchema,
            annotations: annotations, outputSchema: outputSchema)
        self.carriesMessageContent = carriesMessageContent
        self.handler = handler
    }

    /// PRD §5: every read tool declares all four hints.
    static func readOnly(title: String) -> Tool.Annotations {
        Tool.Annotations(
            title: title, readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
    }
}

/// Typed access to validated tool arguments. The schema check already ran, so these throw only if a handler asks
/// for a key its schema does not declare.
struct ToolArguments: Sendable {
    let values: [String: Value]

    func string(_ key: String) throws(MailServiceError) -> String {
        guard let value = try optionalString(key) else { throw missing(key) }
        return value
    }

    func optionalString(_ key: String) throws(MailServiceError) -> String? {
        guard let value = values[key] else { return nil }
        guard case .string(let text) = value else { throw wrongType(key) }
        return text
    }

    func integer(_ key: String, default fallback: Int? = nil) throws(MailServiceError) -> Int {
        guard let value = values[key] else {
            if let fallback { return fallback }
            throw missing(key)
        }
        guard let number = SchemaValidator.integer(value) else { throw wrongType(key) }
        return number
    }

    func stringArray(_ key: String) throws(MailServiceError) -> [String] {
        guard let value = values[key] else { throw missing(key) }
        guard case .array(let items) = value else { throw wrongType(key) }
        var out: [String] = []
        for item in items {
            guard case .string(let text) = item else { throw wrongType(key) }
            out.append(text)
        }
        return out
    }

    func enumValue<E: RawRepresentable & CaseIterable>(_ key: String, default fallback: E) throws(MailServiceError)
        -> E where E.RawValue == String
    {
        guard let raw = try optionalString(key) else { return fallback }
        guard let value = E(rawValue: raw) else { throw wrongType(key) }
        return value
    }

    private func missing(_ key: String) -> MailServiceError {
        .invalidArgument(field: key, reason: "required argument is missing")
    }

    private func wrongType(_ key: String) -> MailServiceError {
        .invalidArgument(field: key, reason: "argument has the wrong type or value")
    }
}
