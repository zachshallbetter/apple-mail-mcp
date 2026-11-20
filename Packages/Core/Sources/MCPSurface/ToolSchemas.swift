import MCP
import MailModel

/// JSON Schema builders and the output schemas for the read tools. Keys are the snake_case wire names that
/// `MailJSON` produces from the MailModel DTOs; `SchemaValidator` checks them on every result.
enum Schema {
    static func type(_ name: String, _ extra: [String: Value] = [:]) -> Value {
        .object(["type": .string(name)].merging(extra) { $1 })
    }
    static let string = type("string")
    static let boolean = type("boolean")
    static let integer = type("integer")
    static let number = type("number")

    static func stringArg(description: String, minLength: Int? = nil, maxLength: Int? = nil) -> Value {
        var extra: [String: Value] = ["description": .string(description)]
        if let minLength { extra["minLength"] = .int(minLength) }
        if let maxLength { extra["maxLength"] = .int(maxLength) }
        return type("string", extra)
    }

    static func integerArg(description: String, minimum: Int, maximum: Int? = nil, defaultValue: Int? = nil) -> Value {
        var extra: [String: Value] = ["description": .string(description), "minimum": .int(minimum)]
        if let maximum { extra["maximum"] = .int(maximum) }
        if let defaultValue { extra["default"] = .int(defaultValue) }
        return type("integer", extra)
    }

    static func enumeration<E: RawRepresentable & CaseIterable>(
        _ cases: E.Type, description: String? = nil, defaultValue: E? = nil
    ) -> Value where E.RawValue == String {
        var extra: [String: Value] = ["enum": .array(E.allCases.map { .string($0.rawValue) })]
        if let description { extra["description"] = .string(description) }
        if let defaultValue { extra["default"] = .string(defaultValue.rawValue) }
        return type("string", extra)
    }

    static func array(of items: Value, _ extra: [String: Value] = [:]) -> Value {
        type("array", ["items": items].merging(extra) { $1 })
    }

    /// Object schema. `closed` rejects unknown properties (used for inputs); outputs stay open so adding a field
    /// is not a breaking change.
    static func object(_ properties: [String: Value], required: [String] = [], closed: Bool = false) -> Value {
        var fields: [String: Value] = [
            "type": .string("object"), "properties": .object(properties),
            "required": .array(required.map { .string($0) }),
        ]
        if closed { fields["additionalProperties"] = .bool(false) }
        return .object(fields)
    }

    // MARK: Output building blocks (mirror MailModel)

    static let untrustedText = object(
        ["text": string, "untrusted_content": type("boolean", ["enum": .array([.bool(true)])])],
        required: ["text", "untrusted_content"])

    static let address = object(["name": string, "email": string], required: ["email"])

    static let account = object(
        ["id": string, "name": string, "kind": string, "email_addresses": array(of: string)],
        required: ["id", "name", "kind", "email_addresses"])

    static let mailbox = object(
        [
            "id": string, "account_id": string, "path": string, "role": enumeration(MailboxRole.self),
            "total_count": integer, "unread_count": integer,
        ], required: ["id", "account_id", "path", "total_count", "unread_count"])

    static let flags = object(
        ["read": boolean, "flagged": boolean, "flag_color": integer, "junk": boolean],
        required: ["read", "flagged", "junk"])

    static let messageSummary = object(
        [
            "id": string, "thread_id": string, "account_id": string, "mailbox_ids": array(of: string),
            "from": address, "to": array(of: address), "subject": untrustedText, "snippet": untrustedText,
            "date_received": type("string", ["format": .string("date-time")]), "flags": flags,
            "has_attachments": boolean, "category": enumeration(MailCategory.self), "mail_important": boolean,
        ],
        required: [
            "id", "account_id", "mailbox_ids", "to", "subject", "date_received", "flags", "has_attachments",
            "mail_important",
        ])

    static let attachmentSummary = object(
        ["index": integer, "filename": untrustedText, "mime_type": string, "size": integer],
        required: ["index", "mime_type"])

    static let messageDetail = object(
        [
            "summary": messageSummary, "cc": array(of: address), "reply_to": array(of: address),
            "message_id_header": string, "body": untrustedText, "raw": untrustedText, "raw_truncated": boolean,
            "attachments": array(of: attachmentSummary),
        ], required: ["summary", "cc", "reply_to", "raw_truncated", "attachments"])

    // MARK: Output schemas, one per tool

    static let listAccountsOutput = object(["accounts": array(of: account)], required: ["accounts"])
    static let listMailboxesOutput = object(["mailboxes": array(of: mailbox)], required: ["mailboxes"])
    static let searchOutput = object(
        [
            "items": array(of: messageSummary), "next_cursor": string,
            "index_as_of": type("string", ["format": .string("date-time")]), "partial": boolean,
        ], required: ["items", "partial"])
    static let getMessagesOutput = object(["messages": array(of: messageDetail)], required: ["messages"])
    static let getThreadOutput = object(
        ["id": string, "messages": array(of: messageSummary)], required: ["id", "messages"])
    static let getAttachmentOutput = object(
        ["attachment": attachmentSummary, "text": untrustedText, "saved_path": string], required: ["attachment"])
    static let listDraftsOutput = object(["drafts": array(of: messageSummary)], required: ["drafts"])
    static let awaitingReplyOutput = object(["messages": array(of: messageSummary)], required: ["messages"])
    static let listChangesOutput = object(
        [
            "cursor": string, "changed": array(of: messageSummary), "removed": array(of: string), "has_more": boolean,
        ], required: ["cursor", "changed", "removed", "has_more"])
    static let scoredMessage = object(
        ["summary": messageSummary, "score": number], required: ["summary", "score"])
    static let threadSummaryOutput = object(
        [
            "thread_id": string, "summary": untrustedText, "message_count": integer, "included_messages": integer,
            "truncated": boolean, "model": string,
        ], required: ["thread_id", "summary", "message_count", "included_messages", "truncated", "model"])
    static let semanticSearchOutput = object(["messages": array(of: scoredMessage)], required: ["messages"])
    static let serverStatusOutput = object(
        [
            "server_version": string, "protocol_version": string,
            "permissions": .object([
                "type": .string("object"), "additionalProperties": enumeration(PermissionState.self),
            ]),
            "mail_data_version": string, "schema_fingerprint": string, "schema_supported": boolean,
            "indexed_messages": integer, "quarantined_messages": integer,
            "index_as_of": type("string", ["format": .string("date-time")]), "read_only": boolean,
            "send_policy_enabled": boolean, "unrecognized_categories": integer,
        ],
        required: [
            "server_version", "protocol_version", "permissions", "schema_supported", "indexed_messages",
            "quarantined_messages", "read_only", "send_policy_enabled", "unrecognized_categories",
        ])
}
