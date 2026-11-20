import MCP
import MailModel

/// Send tools (decisions 0002, 0003; 0012 choice A pending). There is no direct send: `request_send` only opens
/// a confirmation that the user answers in the host app.
enum SendTools {
    static func definitions(service: any MailWriteService) -> [ToolDefinition] {
        [
            ToolDefinition(
                name: "request_send", title: "Request send",
                description: """
                    Ask to send a saved draft. Nothing is sent by this call: it returns pending_confirmation \
                    and a confirmation_id, and the user confirms or declines in the host app. Any edit to the \
                    draft invalidates the confirmation. Refused while the send policy is off. Poll \
                    get_send_status for the outcome.
                    """,
                inputSchema: Schema.object(
                    ["draft_id": Schema.stringArg(description: "Draft project ID.", minLength: 1)],
                    required: ["draft_id"], closed: true),
                outputSchema: WriteSchema.sendStatus,
                annotations: ToolDefinition.write(title: "Request send", destructive: true, openWorld: true),
                carriesMessageContent: true
            ) { args in
                try WriteWire.sendStatus(try await service.requestSend(draftID: try args.string("draft_id")))
            },
            ToolDefinition(
                name: "get_send_status", title: "Get send status",
                description: "State of a send request: pending_confirmation, sent, declined, expired or failed.",
                inputSchema: Schema.object(
                    ["confirmation_id": Schema.stringArg(description: "id from request_send.", minLength: 1)],
                    required: ["confirmation_id"], closed: true),
                outputSchema: WriteSchema.sendStatus,
                annotations: ToolDefinition.readOnly(title: "Get send status"),
                carriesMessageContent: true
            ) { args in
                try WriteWire.sendStatus(
                    try await service.sendStatus(confirmationID: try args.string("confirmation_id")))
            },
        ]
    }
}
