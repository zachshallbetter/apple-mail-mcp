import Foundation
import MCP
import MailModel

/// Organize and compose tools (PRD §5, decisions 0002 and 0012). Registered only when the server has a
/// `MailWriteService`; send tools are in `SendTools.swift` and mailbox management in `MailboxTools.swift`.
enum WriteTools {
    static func definitions(service: any MailWriteService) -> [ToolDefinition] {
        draftTools(service: service) + organizeTools(service: service)
    }

    // MARK: Compose

    private static func draftTools(service: any MailWriteService) -> [ToolDefinition] {
        [
            ToolDefinition(
                name: "create_draft", title: "Create draft",
                description: """
                    Save a new draft in Mail. Plain-text body; attachments are paths inside the allowlisted \
                    folder. The draft is read back and an unconfirmed field fails the call with \
                    verification_failed. Nothing is sent.
                    """,
                inputSchema: Schema.object(
                    [
                        "account_id": Schema.stringArg(description: "Sending account.", minLength: 1),
                        "from": Schema.stringArg(
                            description: "Sender address when the account has several.", minLength: 1),
                        "to": WriteSchema.addresses("To recipients."),
                        "cc": WriteSchema.addresses("Cc recipients."),
                        "bcc": WriteSchema.addresses("Bcc recipients."),
                        "subject": WriteSchema.subject,
                        "body": WriteSchema.body,
                        "attachments": WriteSchema.paths,
                        "signature": WriteSchema.signature,
                    ], required: ["to", "subject", "body"], closed: true),
                outputSchema: WriteSchema.draftResult,
                annotations: ToolDefinition.write(title: "Create draft"), carriesMessageContent: true
            ) { args in
                let input = DraftInput(
                    accountID: try args.optionalString("account_id"), from: try args.optionalString("from"),
                    to: try args.addresses("to"), cc: try args.addresses("cc", default: []),
                    bcc: try args.addresses("bcc", default: []), subject: try args.string("subject"),
                    body: try args.string("body"),
                    attachmentPaths: try args.stringArray("attachments", default: []),
                    signature: try args.optionalString("signature"))
                return try WriteWire.draft(try await service.createDraft(input))
            },
            ToolDefinition(
                name: "update_draft", title: "Update draft",
                description: """
                    Replace fields of an existing draft; fields left out stay as they are. At least one field \
                    is required. Read back like create_draft.
                    """,
                inputSchema: Schema.object(
                    [
                        "draft_id": Schema.stringArg(description: "Draft project ID.", minLength: 1),
                        "to": WriteSchema.addresses("To recipients."),
                        "cc": WriteSchema.addresses("Cc recipients."),
                        "bcc": WriteSchema.addresses("Bcc recipients."),
                        "subject": WriteSchema.subject,
                        "body": WriteSchema.body,
                        "attachments": WriteSchema.paths,
                    ], required: ["draft_id"], closed: true),
                outputSchema: WriteSchema.draftResult,
                annotations: ToolDefinition.write(title: "Update draft"), carriesMessageContent: true
            ) { args in
                let patch = DraftPatch(
                    to: try args.optionalAddresses("to"), cc: try args.optionalAddresses("cc"),
                    bcc: try args.optionalAddresses("bcc"), subject: try args.optionalString("subject"),
                    body: try args.optionalString("body"),
                    attachmentPaths: try args.optionalStringArray("attachments"))
                guard
                    patch.to != nil || patch.cc != nil || patch.bcc != nil || patch.subject != nil
                        || patch.body != nil || patch.attachmentPaths != nil
                else {
                    throw MailServiceError.invalidArgument(field: "arguments", reason: "no field to update")
                }
                return try WriteWire.draft(try await service.updateDraft(id: try args.string("draft_id"), patch: patch))
            },
            ToolDefinition(
                name: "create_reply_draft", title: "Create reply draft",
                description: """
                    Draft a reply (or reply-all) to a message with In-Reply-To and References set. The read-back \
                    checks the threading headers. Ambiguous when copies sit in several mailboxes and \
                    mailbox_id is missing.
                    """,
                inputSchema: Schema.object(
                    [
                        "message_id": Schema.stringArg(description: "Message to reply to.", minLength: 1),
                        "mailbox_id": Schema.stringArg(description: "Pick the copy in this mailbox.", minLength: 1),
                        "reply_all": Schema.type(
                            "boolean", ["description": .string("Reply to all recipients instead of the sender.")]),
                        "body": WriteSchema.body,
                        "attachments": WriteSchema.paths,
                        "signature": WriteSchema.signature,
                    ], required: ["message_id", "reply_all", "body"], closed: true),
                outputSchema: WriteSchema.draftResult,
                annotations: ToolDefinition.write(title: "Create reply draft"), carriesMessageContent: true
            ) { args in
                let result = try await service.createReplyDraft(
                    messageID: try args.string("message_id"), mailboxID: try args.optionalString("mailbox_id"),
                    replyAll: try args.bool("reply_all"), body: try args.string("body"),
                    attachmentPaths: try args.stringArray("attachments", default: []),
                    signature: try args.optionalString("signature"))
                return try WriteWire.draft(result)
            },
            ToolDefinition(
                name: "create_forward_draft", title: "Create forward draft",
                description: "Draft a forward of a message to the given recipients, by default with its attachments.",
                inputSchema: Schema.object(
                    [
                        "message_id": Schema.stringArg(description: "Message to forward.", minLength: 1),
                        "mailbox_id": Schema.stringArg(description: "Pick the copy in this mailbox.", minLength: 1),
                        "to": WriteSchema.addresses("Recipients.", minItems: 1),
                        "body": WriteSchema.body,
                        "include_attachments": Schema.type(
                            "boolean",
                            ["description": .string("Keep the original attachments."), "default": .bool(true)]),
                        "signature": WriteSchema.signature,
                    ], required: ["message_id", "to", "body"], closed: true),
                outputSchema: WriteSchema.draftResult,
                annotations: ToolDefinition.write(title: "Create forward draft"), carriesMessageContent: true
            ) { args in
                let result = try await service.createForwardDraft(
                    messageID: try args.string("message_id"), mailboxID: try args.optionalString("mailbox_id"),
                    to: try args.addresses("to"), body: try args.string("body"),
                    includeAttachments: try args.bool("include_attachments", default: true),
                    signature: try args.optionalString("signature"))
                return try WriteWire.draft(result)
            },
            ToolDefinition(
                name: "create_redirect_draft", title: "Create redirect draft",
                description: "Draft a redirect (bounce) of a message to the given recipients.",
                inputSchema: Schema.object(
                    [
                        "message_id": Schema.stringArg(description: "Message to redirect.", minLength: 1),
                        "mailbox_id": Schema.stringArg(description: "Pick the copy in this mailbox.", minLength: 1),
                        "to": WriteSchema.addresses("Recipients.", minItems: 1),
                    ], required: ["message_id", "to"], closed: true),
                outputSchema: WriteSchema.draftResult,
                annotations: ToolDefinition.write(title: "Create redirect draft"), carriesMessageContent: true
            ) { args in
                let result = try await service.createRedirectDraft(
                    messageID: try args.string("message_id"), mailboxID: try args.optionalString("mailbox_id"),
                    to: try args.addresses("to"))
                return try WriteWire.draft(result)
            },
            ToolDefinition(
                name: "discard_draft", title: "Discard draft",
                description: "Move a draft to Trash. Never deletes permanently.",
                inputSchema: Schema.object(
                    ["draft_id": Schema.stringArg(description: "Draft project ID.", minLength: 1)],
                    required: ["draft_id"], closed: true),
                outputSchema: WriteSchema.outcome,
                annotations: ToolDefinition.write(title: "Discard draft", destructive: true),
                carriesMessageContent: false
            ) { args in
                try WriteWire.singleOutcome(try await service.discardDraft(id: try args.string("draft_id")))
            },
        ]
    }

    // MARK: Organize

    private static func organizeTools(service: any MailWriteService) -> [ToolDefinition] {
        let ids = WriteSchema.ids
        return [
            ToolDefinition(
                name: "move_messages", title: "Move messages",
                description: """
                    Move up to \(WriteResult.maxIDs) messages to a mailbox. Each message gets its own outcome; \
                    one failure does not stop the rest.
                    """,
                inputSchema: Schema.object(
                    [
                        "ids": ids,
                        "to_mailbox_id": Schema.stringArg(description: "Destination mailbox.", minLength: 1),
                    ], required: ["ids", "to_mailbox_id"], closed: true),
                outputSchema: WriteSchema.result,
                annotations: ToolDefinition.write(title: "Move messages"), carriesMessageContent: false
            ) { args in
                WriteWire.result(
                    try await service.moveMessages(
                        ids: try args.stringArray("ids"), toMailboxID: try args.string("to_mailbox_id")))
            },
            ToolDefinition(
                name: "copy_messages", title: "Copy messages",
                description: "Copy up to \(WriteResult.maxIDs) messages to a mailbox; the originals stay.",
                inputSchema: Schema.object(
                    [
                        "ids": ids,
                        "to_mailbox_id": Schema.stringArg(description: "Destination mailbox.", minLength: 1),
                    ], required: ["ids", "to_mailbox_id"], closed: true),
                outputSchema: WriteSchema.result,
                annotations: ToolDefinition.write(title: "Copy messages"), carriesMessageContent: false
            ) { args in
                WriteWire.result(
                    try await service.copyMessages(
                        ids: try args.stringArray("ids"), toMailboxID: try args.string("to_mailbox_id")))
            },
            ToolDefinition(
                name: "set_message_state", title: "Set message state",
                description: """
                    Set read, flagged, flag colour (0-6, also flags the message) or junk on up to \
                    \(WriteResult.maxIDs) messages. Fields left out stay as they are; at least one is required. \
                    A message with copies in several mailboxes changes in all of them (copies in Trash are left \
                    alone while another copy exists). Repeating a call is safe.
                    """,
                inputSchema: Schema.object(
                    ["ids": ids].merging(WriteSchema.stateProperties) { $1 }, required: ["ids"], closed: true),
                outputSchema: WriteSchema.result,
                annotations: ToolDefinition.write(title: "Set message state", idempotent: true),
                carriesMessageContent: false
            ) { args in
                let change = try WriteWire.stateChange(args.values, prefix: "")
                return WriteWire.result(
                    try await service.setMessageState(ids: try args.stringArray("ids"), change: change))
            },
            ToolDefinition(
                name: "archive_messages", title: "Archive messages",
                description: "Move up to \(WriteResult.maxIDs) messages to their account's archive mailbox.",
                inputSchema: Schema.object(["ids": ids], required: ["ids"], closed: true),
                outputSchema: WriteSchema.result,
                annotations: ToolDefinition.write(title: "Archive messages"), carriesMessageContent: false
            ) { args in
                WriteWire.result(try await service.archiveMessages(ids: try args.stringArray("ids")))
            },
            ToolDefinition(
                name: "trash_messages", title: "Trash messages",
                description: "Move up to \(WriteResult.maxIDs) messages to Trash. Never deletes permanently.",
                inputSchema: Schema.object(["ids": ids], required: ["ids"], closed: true),
                outputSchema: WriteSchema.result,
                annotations: ToolDefinition.write(title: "Trash messages", destructive: true),
                carriesMessageContent: false
            ) { args in
                WriteWire.result(try await service.trashMessages(ids: try args.stringArray("ids")))
            },
            ToolDefinition(
                name: "plan_batch", title: "Plan batch",
                description: """
                    Dry run: match messages with a search query and describe what the actions would do, up to \
                    \(BatchPlan.maxMessages) messages. Changes nothing. Pass the returned id to apply_plan. \
                    Each action has a type: move or copy (to_mailbox_id), set_state (read, flagged, \
                    flag_color, junk), archive or trash. Sample subjects are untrusted content.
                    """,
                inputSchema: Schema.object(
                    [
                        "query": Schema.stringArg(description: "Search query, as for search_messages.", minLength: 1),
                        "actions": Schema.array(of: WriteSchema.action, ["minItems": .int(1)]),
                    ], required: ["query", "actions"], closed: true),
                outputSchema: WriteSchema.plan,
                annotations: ToolDefinition.write(title: "Plan batch"), carriesMessageContent: true
            ) { args in
                let actions = try WriteWire.actions(try args.objectArray("actions"))
                return try WriteWire.plan(
                    try await service.planBatch(query: try args.string("query"), actions: actions))
            },
            ToolDefinition(
                name: "apply_plan", title: "Apply plan",
                description: """
                    Apply a plan from plan_batch. Refused with plan_stale when the matched messages or their \
                    state changed since the plan was made. Per-message outcomes, like the organize tools.
                    """,
                inputSchema: Schema.object(
                    ["plan_id": Schema.stringArg(description: "id from plan_batch.", minLength: 1)],
                    required: ["plan_id"], closed: true),
                outputSchema: WriteSchema.result,
                annotations: ToolDefinition.write(title: "Apply plan", destructive: true),
                carriesMessageContent: false
            ) { args in
                WriteWire.result(try await service.applyPlan(id: try args.string("plan_id")))
            },
        ]
    }
}

// MARK: - Annotations

extension ToolDefinition {
    /// Write tools: `readOnlyHint` is false; the other hints are false unless a tool says otherwise.
    static func write(
        title: String, destructive: Bool = false, idempotent: Bool = false, openWorld: Bool = false
    ) -> Tool.Annotations {
        Tool.Annotations(
            title: title, readOnlyHint: false, destructiveHint: destructive, idempotentHint: idempotent,
            openWorldHint: openWorld)
    }
}

// MARK: - Input schemas

enum WriteSchema {
    /// A Mail signature by name (decision 0023); see list_signatures.
    static let signature = Schema.stringArg(
        description: "A signature from Mail, by name (see list_signatures). Mail places it below the body.",
        minLength: 1, maxLength: 200)

    enum ActionType: String, CaseIterable {
        case move, copy
        case setState = "set_state"
        case archive, trash
    }

    static let address = Schema.object(
        [
            "name": Schema.stringArg(description: "Display name."),
            "email": Schema.stringArg(description: "Email address.", minLength: 1),
        ], required: ["email"], closed: true)

    /// Limits on mail-controlled text going into a draft (RFC 5322 line limit; 1 MiB body).
    static let maxRecipients = 100
    static let maxSubjectLength = 998
    static let maxBodyLength = 1_048_576

    static let subject = Schema.stringArg(description: "Subject line.", maxLength: maxSubjectLength)
    static let body = Schema.stringArg(description: "Plain-text body.", maxLength: maxBodyLength)

    static func addresses(_ description: String, minItems: Int? = nil) -> Value {
        var extra: [String: Value] = ["description": .string(description), "maxItems": .int(maxRecipients)]
        if let minItems { extra["minItems"] = .int(minItems) }
        return Schema.array(of: address, extra)
    }

    static let paths = Schema.array(
        of: Schema.stringArg(description: "Absolute path inside the allowlisted folder.", minLength: 1))

    static let ids = Schema.array(
        of: Schema.stringArg(description: "Message project ID.", minLength: 1),
        ["minItems": .int(1), "maxItems": .int(WriteResult.maxIDs)])

    static let stateProperties: [String: Value] = [
        "read": Schema.type("boolean"), "flagged": Schema.type("boolean"),
        "flag_color": Schema.integerArg(description: "Mail flag colour index; also flags.", minimum: 0, maximum: 6),
        "junk": Schema.type("boolean"),
    ]

    static let action = Schema.object(
        [
            "type": Schema.enumeration(ActionType.self),
            "to_mailbox_id": Schema.stringArg(description: "For move and copy.", minLength: 1),
        ]
        .merging(stateProperties) { $1 },
        required: ["type"], closed: true)

    // MARK: Output schemas

    static let verification = Schema.object(
        [
            "recipients_match": Schema.boolean, "subject_matches": Schema.boolean,
            "body_digest_matches": Schema.boolean, "threading_headers_match": Schema.boolean,
            "attachments_match": Schema.boolean, "body_outside_quote": Schema.boolean,
            "signature_matches": Schema.boolean,
        ], required: ["recipients_match", "subject_matches", "body_digest_matches", "attachments_match"])

    static let draftResult = Schema.object(
        ["draft": Schema.messageSummary, "verification": verification], required: ["draft", "verification"])

    static let error = Schema.object(
        [
            "code": Schema.string, "message": Schema.string,
            "details": Schema.type("object", ["additionalProperties": .object([:])]),
        ],
        required: ["code", "message"])

    /// `WriteOutcome.Status` is not `CaseIterable`; `WriteWire.outcome` writes its raw values.
    static let outcomeStatus = Schema.type(
        "string", ["enum": .array(["verified", "unverified", "failed", "unchanged"])])

    static let outcome = Schema.object(
        ["id": Schema.string, "status": outcomeStatus, "error": error],
        required: ["id", "status"])

    static let result = Schema.object(["outcomes": Schema.array(of: outcome)], required: ["outcomes"])

    static let planAction = Schema.object(
        ["type": Schema.enumeration(ActionType.self), "to_mailbox_id": Schema.string].merging(stateProperties) {
            $1
        }, required: ["type"])

    static let plan = Schema.object(
        [
            "id": Schema.string, "query": Schema.string, "actions": Schema.array(of: planAction),
            "matched_count": Schema.integer, "sample": Schema.array(of: Schema.messageSummary),
            "snapshot_digest": Schema.string, "expires_at": Schema.type("string", ["format": .string("date-time")]),
        ], required: ["id", "query", "actions", "matched_count", "sample", "snapshot_digest", "expires_at"])

    static let sendStatus = Schema.object(
        [
            "confirmation_id": Schema.string, "draft_id": Schema.string,
            "state": Schema.enumeration(SendState.self), "draft_digest": Schema.string,
            "recipients": Schema.array(of: Schema.address), "subject": Schema.untrustedText,
            "updated_at": Schema.type("string", ["format": .string("date-time")]), "error": error,
        ],
        required: [
            "confirmation_id", "draft_id", "state", "draft_digest", "recipients", "subject", "updated_at",
        ])
}

// MARK: - Wire conversion

/// DTO to wire JSON for the write results. `MailServiceError` and `BatchAction` have synthesized `Codable` forms
/// that are not the wire shape, so they are built by hand here.
enum WriteWire {
    static func draft(_ result: DraftResult) throws -> Value {
        let v = result.verification
        if !v.allMatch {
            let failed = [
                (v.recipientsMatch, "recipients"), (v.subjectMatches, "subject"),
                (v.bodyDigestMatches, "body"), (v.threadingHeadersMatch ?? true, "threading headers"),
                (v.attachmentsMatch, "attachments"),
            ].filter { !$0.0 }.map(\.1)
            throw MailServiceError.verificationFailed(
                id: result.draft.id, reason: "read-back differs: \(failed.joined(separator: ", "))")
        }
        return try MailJSON.value(result)
    }

    static func error(_ error: MailServiceError) -> Value {
        let failure = ToolFailure(error)
        var fields: [String: Value] = ["code": .string(failure.code.rawValue), "message": .string(failure.message)]
        if !failure.details.isEmpty { fields["details"] = .object(failure.details) }
        return .object(fields)
    }

    static func outcome(_ outcome: WriteOutcome) -> Value {
        var fields: [String: Value] = ["id": .string(outcome.id), "status": .string(outcome.status.rawValue)]
        if let failure = outcome.error { fields["error"] = error(failure) }
        return .object(fields)
    }

    static func result(_ result: WriteResult) -> Value {
        .object(["outcomes": .array(result.outcomes.map(outcome))])
    }

    /// One-target tools: a failed or unconfirmed outcome is an error, never a success result.
    static func singleOutcome(_ value: WriteOutcome) throws -> Value {
        switch value.status {
        case .verified, .unchanged:
            return outcome(value)
        case .unverified:
            throw MailServiceError.verificationFailed(id: value.id, reason: "read-back did not confirm the change")
        case .failed:
            throw value.error ?? MailServiceError.internalError(reason: "failed outcome without an error")
        }
    }

    static func plan(_ plan: BatchPlan) throws -> Value {
        guard case .object(var fields) = try MailJSON.value(plan) else {
            throw MailJSON.EncodingFailure(reason: "plan is not an object")
        }
        fields["actions"] = .array(plan.actions.map(action))
        return .object(fields)
    }

    static func sendStatus(_ status: SendStatus) throws -> Value {
        guard case .object(var fields) = try MailJSON.value(status) else {
            throw MailJSON.EncodingFailure(reason: "status is not an object")
        }
        if let failure = status.error { fields["error"] = error(failure) }
        return .object(fields)
    }

    static func action(_ action: BatchAction) -> Value {
        switch action {
        case .move(let id): return .object(["type": "move", "to_mailbox_id": .string(id)])
        case .copy(let id): return .object(["type": "copy", "to_mailbox_id": .string(id)])
        case .archive: return .object(["type": "archive"])
        case .trash: return .object(["type": "trash"])
        case .setState(let change):
            var fields: [String: Value] = ["type": "set_state"]
            if let read = change.read { fields["read"] = .bool(read) }
            if let flagged = change.flagged { fields["flagged"] = .bool(flagged) }
            if let color = change.flagColor { fields["flag_color"] = .int(color) }
            if let junk = change.junk { fields["junk"] = .bool(junk) }
            return .object(fields)
        }
    }

    // MARK: Parsing

    private static let stateKeys: Set<String> = ["read", "flagged", "flag_color", "junk"]

    /// `set_message_state` arguments or a `set_state` action. The schema already checked types and ranges.
    static func stateChange(_ values: [String: Value], prefix: String) throws(MailServiceError) -> MessageStateChange {
        let args = ToolArguments(values: values)
        let change = MessageStateChange(
            read: try args.optionalBool("read"), flagged: try args.optionalBool("flagged"),
            flagColor: try args.optionalInteger("flag_color"), junk: try args.optionalBool("junk"))
        guard change.read != nil || change.flagged != nil || change.flagColor != nil || change.junk != nil else {
            throw .invalidArgument(field: prefix.isEmpty ? "arguments" : prefix, reason: "no state to set")
        }
        if change.flagged == false, change.flagColor != nil {
            throw .invalidArgument(
                field: "\(prefix)flag_color", reason: "a flag colour flags the message; conflicts with flagged: false")
        }
        return change
    }

    static func actions(_ items: [[String: Value]]) throws(MailServiceError) -> [BatchAction] {
        var out: [BatchAction] = []
        for (index, item) in items.enumerated() {
            let prefix = "actions[\(index)]."
            let args = ToolArguments(values: item)
            // The schema enum rejects unknown discriminators first; this switch is the exhaustive backstop.
            guard let type = WriteSchema.ActionType(rawValue: try args.string("type")) else {
                throw .invalidArgument(field: "\(prefix)type", reason: "unknown action type")
            }
            let hasState = !stateKeys.isDisjoint(with: item.keys)
            let hasMailbox = item["to_mailbox_id"] != nil
            switch type {
            case .move, .copy:
                guard hasMailbox else {
                    throw .invalidArgument(field: "\(prefix)to_mailbox_id", reason: "required for \(type.rawValue)")
                }
                guard !hasState else {
                    throw .invalidArgument(field: prefix + "type", reason: "state fields do not apply to move/copy")
                }
                let id = try args.string("to_mailbox_id")
                out.append(type == .move ? .move(toMailboxID: id) : .copy(toMailboxID: id))
            case .setState:
                guard !hasMailbox else {
                    throw .invalidArgument(field: "\(prefix)to_mailbox_id", reason: "does not apply to set_state")
                }
                out.append(.setState(try stateChange(item, prefix: prefix)))
            case .archive, .trash:
                guard !hasMailbox, !hasState else {
                    throw .invalidArgument(field: prefix + "type", reason: "\(type.rawValue) takes no other fields")
                }
                out.append(type == .archive ? .archive : .trash)
            }
        }
        return out
    }
}

// MARK: - Argument access for write tools

extension ToolArguments {
    func bool(_ key: String, default fallback: Bool? = nil) throws(MailServiceError) -> Bool {
        guard let value = try optionalBool(key) else {
            if let fallback { return fallback }
            throw .invalidArgument(field: key, reason: "required argument is missing")
        }
        return value
    }

    func optionalBool(_ key: String) throws(MailServiceError) -> Bool? {
        guard let value = values[key] else { return nil }
        guard case .bool(let flag) = value else {
            throw .invalidArgument(field: key, reason: "argument has the wrong type or value")
        }
        return flag
    }

    func optionalInteger(_ key: String) throws(MailServiceError) -> Int? {
        guard values[key] != nil else { return nil }
        return try integer(key)
    }

    func optionalStringArray(_ key: String) throws(MailServiceError) -> [String]? {
        values[key] == nil ? nil : try stringArray(key)
    }

    func stringArray(_ key: String, default fallback: [String]) throws(MailServiceError) -> [String] {
        try optionalStringArray(key) ?? fallback
    }

    func objectArray(_ key: String) throws(MailServiceError) -> [[String: Value]] {
        guard case .array(let items)? = values[key] else {
            throw .invalidArgument(field: key, reason: "argument has the wrong type or value")
        }
        return try items.map { (item) throws(MailServiceError) in
            guard case .object(let fields) = item else {
                throw .invalidArgument(field: key, reason: "argument has the wrong type or value")
            }
            return fields
        }
    }

    func addresses(_ key: String) throws(MailServiceError) -> [Address] {
        guard let parsed = try optionalAddresses(key) else {
            throw .invalidArgument(field: key, reason: "required argument is missing")
        }
        return parsed
    }

    func addresses(_ key: String, default fallback: [Address]) throws(MailServiceError) -> [Address] {
        try optionalAddresses(key) ?? fallback
    }

    /// Addresses must look like one mailbox: an `@`, and no line breaks that could inject headers.
    func optionalAddresses(_ key: String) throws(MailServiceError) -> [Address]? {
        guard values[key] != nil else { return nil }
        var out: [Address] = []
        for (index, item) in try objectArray(key).enumerated() {
            let entry = ToolArguments(values: item)
            let email = try entry.string("email")
            let name = try entry.optionalString("name")
            for text in [email, name ?? ""] where text.contains(where: \.isNewline) {
                throw .invalidArgument(field: "\(key)[\(index)]", reason: "line breaks are not allowed")
            }
            guard email.contains("@"), !email.contains(where: \.isWhitespace) else {
                throw .invalidArgument(field: "\(key)[\(index)].email", reason: "not an email address")
            }
            out.append(Address(name: name, email: email))
        }
        return out
    }
}
