import MCP
import MailModel

/// Decision 0028 capability: required caller key; unsupported old agents fail rather than fall back.
enum OrganizeTools {
    static let key = Schema.stringArg(
        description:
            "Caller-generated UUID. Keep this key across timeouts, retries and reconnects; never generate a replacement to retry.",
        minLength: 36, maxLength: 36)
    static let item = Schema.object(
        [
            "ordinal": Schema.integer, "message_id": Schema.string, "account_id": Schema.string,
            "source_id": Schema.string, "destination_id": Schema.string, "destination_account_id": Schema.string,
            "state": Schema.string, "reason": Schema.string, "source_count": Schema.integer,
            "destination_count": Schema.integer, "destination_before": Schema.integer, "observed_at": Schema.string,
        ],
        required: [
            "ordinal", "message_id", "account_id", "source_id", "destination_id", "destination_account_id", "state",
        ])
    static let receipt = Schema.object(
        [
            "operation_id": Schema.string, "action": Schema.string, "created_at": Schema.string,
            "updated_at": Schema.string, "expired": Schema.boolean, "account_ids": Schema.array(of: Schema.string),
            "items": Schema.array(of: item),
        ], required: ["operation_id", "action", "created_at", "updated_at", "expired", "account_ids", "items"])

    static func definitions(service: any MailWriteService) -> [ToolDefinition] {
        var tools: [ToolDefinition] = []
        for action: OrganizeRequest.Action in [.move, .archive, .trash] {
            var fields = ["ids": WriteSchema.ids, "operation_key": key]
            var required = ["ids", "operation_key"]
            if action == .move {
                fields["to_mailbox_id"] = Schema.stringArg(
                    description: "Destination in the same account.", minLength: 1)
                required.append("to_mailbox_id")
            }
            tools.append(
                ToolDefinition(
                    name: "\(action.rawValue)_messages", title: "\(action.rawValue.capitalized) messages",
                    description:
                        "Journal v1: same-account move with durable per-item receipts. Required operation_key binds this exact request. Retrying returns status only; use resume_organize_operation for prepared items. Uncertain items are never automatically repeated. Nothing is permanently deleted.",
                    inputSchema: Schema.object(fields, required: required, closed: true), outputSchema: receipt,
                    annotations: ToolDefinition.write(
                        title: "\(action.rawValue.capitalized) messages", destructive: action == .trash,
                        idempotent: true),
                    carriesMessageContent: false
                ) { args in
                    try MailJSON.value(
                        try await service.organizeMessages(
                            OrganizeRequest(
                                key: try args.string("operation_key"),
                                action: action, ids: try args.stringArray("ids"),
                                destinationID: try args.optionalString("to_mailbox_id"))))
                })
        }
        tools.append(
            ToolDefinition(
                name: "list_pending_organize_operations", title: "List pending organize operations",
                description:
                    "List unresolved journal receipts in this authenticated service scope and current account allowlist. Use a returned operation_id as operation_key for status, cancellation or read-only reconciliation. Does not resume Mail writes.",
                inputSchema: Schema.object([:], required: [], closed: true),
                outputSchema: Schema.object(["operations": Schema.array(of: receipt)], required: ["operations"]),
                annotations: Tool.Annotations(
                    title: "List pending organize operations", readOnlyHint: true, destructiveHint: false,
                    idempotentHint: true, openWorldHint: false), carriesMessageContent: false
            ) { _ in
                .object(["operations": .array(try await service.pendingOrganize().map { try MailJSON.value($0) })])
            })
        let input = Schema.object(["operation_key": key], required: ["operation_key"], closed: true)
        tools.append(
            ToolDefinition(
                name: "get_organize_operation", title: "Get organize operation",
                description:
                    "Journal v1: retrieve durable receipts using the original caller key or returned operation_id after timeout or reconnect. expired means details were compacted; the key cannot execute again.",
                inputSchema: input, outputSchema: receipt,
                annotations: Tool.Annotations(
                    title: "Get organize operation", readOnlyHint: true, destructiveHint: false, idempotentHint: true,
                    openWorldHint: false),
                carriesMessageContent: false
            ) { args in
                try MailJSON.value(try await service.organizeStatus(key: args.string("operation_key")))
            })
        tools.append(
            ToolDefinition(
                name: "resume_organize_operation", title: "Resume organize operation",
                description:
                    "Journal v1: explicitly authorize another bounded pass over prepared, never-dispatched items only. Rechecks identity and policy; never repeats verified, uncertain or expired items.",
                inputSchema: input, outputSchema: receipt,
                annotations: ToolDefinition.write(title: "Resume organize operation", idempotent: true),
                carriesMessageContent: false
            ) { args in
                try MailJSON.value(try await service.resumeOrganize(key: args.string("operation_key")))
            })
        tools.append(
            ToolDefinition(
                name: "reconcile_organize_operation", title: "Reconcile organize operation",
                description:
                    "Journal v1: read fresh source/destination counts and update local receipts without moving mail. Ambiguity, outstanding execution and recovered crash uncertainty preserve holds. Never retries a mutation.",
                inputSchema: input, outputSchema: receipt,
                annotations: ToolDefinition.write(title: "Reconcile organize operation", idempotent: true),
                carriesMessageContent: false
            ) { args in
                try MailJSON.value(try await service.reconcileOrganize(key: args.string("operation_key")))
            })
        tools.append(
            ToolDefinition(
                name: "cancel_organize_operation", title: "Cancel prepared organize items",
                description:
                    "Cancel never-dispatched items only. Does not recall an Apple event or clear uncertain holds. Safe in read-only mode; checks current account access.",
                inputSchema: input, outputSchema: receipt,
                annotations: ToolDefinition.write(title: "Cancel prepared organize items", idempotent: true),
                carriesMessageContent: false
            ) { args in
                try MailJSON.value(try await service.cancelOrganize(key: args.string("operation_key")))
            })
        return tools
    }
}
