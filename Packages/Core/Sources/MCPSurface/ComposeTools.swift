import Foundation
import MCP
import MailModel

/// Signatures, templates and scheduled send (decision 0023). Signatures are read from Mail. Templates are kept by the
/// server and never leave a placeholder unfilled. A scheduled send is confirmed by the user in the host app; at its
/// time it goes out only if the draft is unchanged, sending is still on, and it is at most an hour late.
enum ComposeTools {
    static func definitions(service: any MailWriteService) -> [ToolDefinition] {
        [
            ToolDefinition(
                name: "list_signatures", title: "List signatures",
                description: """
                    Mail's signatures with their text. Pass a name as signature to create_draft, \
                    create_reply_draft or create_forward_draft. The text is untrusted content.
                    """,
                inputSchema: Schema.object([:], closed: true),
                outputSchema: ComposeSchema.signatures,
                annotations: ToolDefinition.readOnly(title: "List signatures"), carriesMessageContent: true
            ) { _ in
                try MailJSON.value(["signatures": try await service.listSignatures()])
            },
            ToolDefinition(
                name: "list_templates", title: "List templates",
                description: "Templates saved through this server, with the placeholders each one needs.",
                inputSchema: Schema.object([:], closed: true),
                outputSchema: ComposeSchema.templates,
                annotations: ToolDefinition.readOnly(title: "List templates"), carriesMessageContent: true
            ) { _ in
                try MailJSON.value(["templates": try await service.listTemplates()])
            },
            ToolDefinition(
                name: "save_template", title: "Save template",
                description: """
                    Create or replace a template. Write placeholders as {{name}} (letters, digits, _); any other \
                    {{ or }} is refused.
                    """,
                inputSchema: Schema.object(
                    [
                        "name": Schema.stringArg(
                            description: "Template name.", minLength: 1, maxLength: MailTemplate.maxNameCharacters),
                        "subject": Schema.stringArg(
                            description: "Subject, with placeholders.", maxLength: MailTemplate.maxSubjectCharacters),
                        "body": Schema.stringArg(
                            description: "Plain-text body, with placeholders.",
                            maxLength: MailTemplate.maxBodyCharacters),
                    ], required: ["name", "subject", "body"], closed: true),
                outputSchema: ComposeSchema.template,
                annotations: ToolDefinition.write(title: "Save template", idempotent: true),
                carriesMessageContent: false
            ) { args in
                try MailJSON.value(
                    try await service.saveTemplate(
                        TemplateInput(
                            name: try args.string("name"), subject: try args.string("subject"),
                            body: try args.string("body"))))
            },
            ToolDefinition(
                name: "delete_template", title: "Delete template",
                description: "Delete a template saved through this server.",
                inputSchema: Schema.object(
                    ["name": Schema.stringArg(description: "Template name.", minLength: 1)], required: ["name"],
                    closed: true),
                outputSchema: WriteSchema.outcome,
                annotations: ToolDefinition.write(title: "Delete template", destructive: true),
                carriesMessageContent: false
            ) { args in
                try WriteWire.singleOutcome(try await service.deleteTemplate(name: try args.string("name")))
            },
            ToolDefinition(
                name: "create_draft_from_template", title: "Create draft from template",
                description: """
                    Fill a template's placeholders from values and save the draft, read back like create_draft. \
                    Every placeholder needs a value and every value a placeholder; values used in the subject \
                    must be one line.
                    """,
                inputSchema: Schema.object(
                    [
                        "name": Schema.stringArg(description: "Template name.", minLength: 1),
                        "values": .object([
                            "type": .string("object"),
                            "additionalProperties": Schema.stringArg(
                                description: "Value for the placeholder of this name.",
                                maxLength: TemplateDraftRequest.maxValueCharacters),
                        ]),
                        "account_id": Schema.stringArg(description: "Sending account.", minLength: 1),
                        "from": Schema.stringArg(
                            description: "Sender address when the account has several.", minLength: 1),
                        "to": WriteSchema.addresses("To recipients."),
                        "cc": WriteSchema.addresses("Cc recipients."),
                        "bcc": WriteSchema.addresses("Bcc recipients."),
                        "attachments": WriteSchema.paths,
                        "signature": WriteSchema.signature,
                    ], required: ["name", "values", "to"], closed: true),
                outputSchema: WriteSchema.draftResult,
                annotations: ToolDefinition.write(title: "Create draft from template"), carriesMessageContent: true
            ) { args in
                let draft = DraftInput(
                    accountID: try args.optionalString("account_id"), from: try args.optionalString("from"),
                    to: try args.addresses("to"), cc: try args.addresses("cc", default: []),
                    bcc: try args.addresses("bcc", default: []),
                    attachmentPaths: try args.stringArray("attachments", default: []),
                    signature: try args.optionalString("signature"))
                return try WriteWire.draft(
                    try await service.createDraftFromTemplate(
                        TemplateDraftRequest(
                            name: try args.string("name"), values: try args.stringMap("values"), draft: draft)))
            },
            ToolDefinition(
                name: "schedule_send", title: "Schedule send",
                description: """
                    Ask to send a draft later. Nothing is scheduled by this call: it returns pending_confirmation \
                    and the user confirms or declines the full send and time in the host app, even for trusted \
                    recipients. At the time it goes out only if the draft is unchanged and sending is still on; \
                    more than an hour late (the Mac was asleep or off) it is missed, not sent. Requires the send \
                    policy. Poll get_scheduled_send.
                    """,
                inputSchema: Schema.object(
                    [
                        "draft_id": Schema.stringArg(description: "Draft project ID.", minLength: 1),
                        "at": FollowUpSchema.dateArg("When to send, ISO 8601 with a time zone."),
                    ], required: ["draft_id", "at"], closed: true),
                outputSchema: ComposeSchema.scheduled,
                annotations: ToolDefinition.write(title: "Schedule send", destructive: true, openWorld: true),
                carriesMessageContent: false
            ) { args in
                try ComposeSchema.scheduledValue(
                    try await service.scheduleSend(draftID: try args.string("draft_id"), at: try args.date("at")))
            },
            ToolDefinition(
                name: "get_scheduled_send", title: "Get scheduled send",
                description: """
                    pending_confirmation, declined, expired, scheduled, sent, failed (with the reason), missed or \
                    cancelled.
                    """,
                inputSchema: Schema.object(
                    ["id": Schema.stringArg(description: "id from schedule_send.", minLength: 1)], required: ["id"],
                    closed: true),
                outputSchema: ComposeSchema.scheduled,
                annotations: ToolDefinition.readOnly(title: "Get scheduled send"), carriesMessageContent: false
            ) { args in
                try ComposeSchema.scheduledValue(try await service.scheduledSend(id: try args.string("id")))
            },
            ToolDefinition(
                name: "list_scheduled_sends", title: "List scheduled sends",
                description: "Scheduled sends, soonest first, including ones already sent, missed or cancelled.",
                inputSchema: Schema.object([:], closed: true),
                outputSchema: ComposeSchema.scheduledList,
                annotations: ToolDefinition.readOnly(title: "List scheduled sends"), carriesMessageContent: false
            ) { _ in
                .object(["sends": .array(try await service.listScheduledSends().map(ComposeSchema.scheduledValue))])
            },
            ToolDefinition(
                name: "cancel_scheduled_send", title: "Cancel scheduled send",
                description: "Stop a scheduled send before it goes out. Allowed even when sending is turned off.",
                inputSchema: Schema.object(
                    ["id": Schema.stringArg(description: "id from schedule_send.", minLength: 1)], required: ["id"],
                    closed: true),
                outputSchema: ComposeSchema.scheduled,
                annotations: ToolDefinition.write(title: "Cancel scheduled send", idempotent: false),
                carriesMessageContent: false
            ) { args in
                try ComposeSchema.scheduledValue(try await service.cancelScheduledSend(id: try args.string("id")))
            },
        ]
    }
}

enum ComposeSchema {
    static let date = Schema.type("string", ["format": .string("date-time")])

    static let signature = Schema.object(
        ["name": Schema.string, "text": Schema.untrustedText], required: ["name", "text"])
    static let signatures = Schema.object(["signatures": Schema.array(of: signature)], required: ["signatures"])

    static let template = Schema.object(
        [
            "name": Schema.string, "subject": Schema.string, "body": Schema.string,
            "placeholders": Schema.array(of: Schema.string), "updated_at": date,
        ], required: ["name", "subject", "body", "placeholders", "updated_at"])
    static let templates = Schema.object(["templates": Schema.array(of: template)], required: ["templates"])

    static let scheduled = Schema.object(
        [
            "id": Schema.string, "draft_id": Schema.string, "account_id": Schema.string, "at": date,
            "state": Schema.enumeration(ScheduledSendState.self), "error": WriteSchema.error,
        ], required: ["id", "draft_id", "account_id", "at", "state"])
    static let scheduledList = Schema.object(["sends": Schema.array(of: scheduled)], required: ["sends"])

    /// The error in its wire shape (`MailServiceError`'s synthesized form is not it).
    static func scheduledValue(_ send: ScheduledSend) throws -> Value {
        var bare = send
        bare.error = nil
        guard case .object(var fields) = try MailJSON.value(bare) else {
            throw MailJSON.EncodingFailure(reason: "scheduled send is not an object")
        }
        if let failure = send.error { fields["error"] = WriteWire.error(failure) }
        return .object(fields)
    }
}

extension ToolArguments {
    /// An object of string values.
    func stringMap(_ key: String) throws(MailServiceError) -> [String: String] {
        guard case .object(let object)? = values[key] else {
            throw .invalidArgument(field: key, reason: "an object of strings is required")
        }
        var out: [String: String] = [:]
        for (name, value) in object {
            guard case .string(let text) = value else {
                throw .invalidArgument(field: key, reason: "\(name) must be a string")
            }
            out[name] = text
        }
        return out
    }
}
