import MCP
import MailModel

/// Mailbox management (0012 choice B, accepted 2026-11-16). Registered with any write service unless the server
/// option `mailboxManagement` is turned off.
enum MailboxTools {
    static func definitions(service: any MailWriteService) -> [ToolDefinition] {
        [
            ToolDefinition(
                name: "create_mailbox", title: "Create mailbox",
                description: "Create a mailbox at a path such as \"Projects/2026\" in an account.",
                inputSchema: Schema.object(
                    [
                        "account_id": Schema.stringArg(description: "Account that gets the mailbox.", minLength: 1),
                        "path": Schema.stringArg(description: "Mailbox path.", minLength: 1),
                    ], required: ["account_id", "path"], closed: true),
                outputSchema: Schema.mailbox,
                annotations: ToolDefinition.write(title: "Create mailbox"), carriesMessageContent: false
            ) { args in
                try MailJSON.value(
                    try await service.createMailbox(
                        accountID: try args.string("account_id"), path: try args.string("path")))
            },
            ToolDefinition(
                name: "rename_mailbox", title: "Rename mailbox",
                description: "Rename or move a mailbox to a new path.",
                inputSchema: Schema.object(
                    [
                        "mailbox_id": Schema.stringArg(description: "Mailbox project ID.", minLength: 1),
                        "new_path": Schema.stringArg(description: "New mailbox path.", minLength: 1),
                    ], required: ["mailbox_id", "new_path"], closed: true),
                outputSchema: Schema.mailbox,
                annotations: ToolDefinition.write(title: "Rename mailbox"), carriesMessageContent: false
            ) { args in
                try MailJSON.value(
                    try await service.renameMailbox(
                        id: try args.string("mailbox_id"), newPath: try args.string("new_path")))
            },
            ToolDefinition(
                name: "delete_mailbox", title: "Delete mailbox",
                description: "Delete an empty mailbox. Refused with policy_denied when it holds messages.",
                inputSchema: Schema.object(
                    ["mailbox_id": Schema.stringArg(description: "Mailbox project ID.", minLength: 1)],
                    required: ["mailbox_id"], closed: true),
                outputSchema: WriteSchema.outcome,
                annotations: ToolDefinition.write(title: "Delete mailbox", destructive: true),
                carriesMessageContent: false
            ) { args in
                try WriteWire.singleOutcome(try await service.deleteMailbox(id: try args.string("mailbox_id")))
            },
        ]
    }
}
