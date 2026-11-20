import MCP
import MailModel

/// Stable machine-readable error codes returned in tool error results. Clients may switch on these.
enum ToolErrorCode: String, CaseIterable, Sendable {
    case notFound = "not_found"
    case ambiguous
    case invalidArgument = "invalid_argument"
    case invalidQuery = "invalid_query"
    case sourceBusy = "source_busy"
    case permissionMissing = "permission_missing"
    case schemaUnsupported = "schema_unsupported"
    case policyDenied = "policy_denied"
    case timeout
    case cancelled
    case verificationFailed = "verification_failed"
    case mailUnavailable = "mail_unavailable"
    case planStale = "plan_stale"
    case cursorExpired = "cursor_expired"
    case ruleChanged = "rule_changed"
    case internalError = "internal_error"
}

/// A failed tool call, rendered as a tool result with `isError: true` (never a JSON-RPC error: protocol errors
/// are reserved for unknown tools and malformed requests).
struct ToolFailure: Sendable, Equatable {
    var code: ToolErrorCode
    var message: String
    var details: [String: Value] = [:]

    /// Exhaustive over `MailServiceError`: adding a case there fails this build until it gets a code.
    init(_ error: MailServiceError) {
        switch error {
        case .notFound(let id):
            self.init(code: .notFound, message: "Nothing found for id '\(id)'.", details: ["id": .string(id)])
        case .ambiguous(let id, let candidates):
            self.init(
                code: .ambiguous,
                message: "Id '\(id)' matches copies in several mailboxes; pass mailbox_id.",
                details: ["id": .string(id), "candidate_mailbox_ids": .array(candidates.map { .string($0) })])
        case .invalidArgument(let field, let reason):
            self.init(
                code: .invalidArgument, message: "Invalid argument '\(field)': \(reason)",
                details: ["field": .string(field), "reason": .string(reason)])
        case .invalidQuery(let message, let position):
            self.init(
                code: .invalidQuery, message: "Invalid query at position \(position): \(message)",
                details: ["position": .int(position)])
        case .sourceBusy:
            self.init(code: .sourceBusy, message: "The Mail data source is busy; retry shortly.")
        case .permissionMissing(let kind):
            self.init(
                code: .permissionMissing, message: "Permission not granted: \(kind.rawValue).",
                details: ["permission": .string(kind.rawValue)])
        case .schemaUnsupported(let fingerprint):
            self.init(
                code: .schemaUnsupported, message: "This Mail data schema is not supported.",
                details: ["fingerprint": .string(fingerprint)])
        case .policyDenied(let reason):
            self.init(code: .policyDenied, message: "Denied by policy: \(reason)")
        case .timeout:
            self.init(code: .timeout, message: "The operation timed out.")
        case .cancelled:
            self.init(code: .cancelled, message: "The operation was cancelled.")
        case .verificationFailed(let id, let reason):
            self.init(
                code: .verificationFailed,
                message: "Mail applied the change to '\(id)' but it could not be confirmed: \(reason)",
                details: ["id": .string(id), "reason": .string(reason)])
        case .mailUnavailable(let reason):
            self.init(code: .mailUnavailable, message: "Mail is unavailable: \(reason)")
        case .planStale(let planID):
            self.init(
                code: .planStale, message: "Plan '\(planID)' is out of date; build a new plan.",
                details: ["plan_id": .string(planID)])
        case .cursorExpired:
            self.init(
                code: .cursorExpired,
                message:
                    "The cursor is from a rebuilt index or too old; call list_changes without a cursor to start again.")
        case .ruleChanged(let name):
            self.init(
                code: .ruleChanged,
                message: "The rule '\(name)' changed in Mail since it was listed; list the rules again.",
                details: ["name": .string(name)])
        case .internalError:
            // The reason stays server-side: it may name paths or SQL. The code alone reaches the client.
            self.init(code: .internalError, message: "Internal error.")
        }
    }

    init(code: ToolErrorCode, message: String, details: [String: Value] = [:]) {
        self.code = code
        self.message = message
        self.details = details
    }

    var result: CallTool.Result {
        var error: [String: Value] = ["code": .string(code.rawValue), "message": .string(message)]
        if !details.isEmpty { error["details"] = .object(details) }
        let text =
            (try? MailJSON.render(.object(["error": .object(error)])))
            ?? "{\"error\":{\"code\":\"\(code.rawValue)\"}}"
        // Error text can echo message-derived data (a MIME type, Mail's own error text), so it is marked untrusted
        // like any other message content.
        return CallTool.Result(
            content: [.text(text: text, annotations: nil, _meta: MailJSON.untrustedMeta)],
            isError: true,
            _meta: Metadata(additionalFields: [
                "error_code": .string(code.rawValue), "untrusted_content": .bool(true),
            ]))
    }
}
