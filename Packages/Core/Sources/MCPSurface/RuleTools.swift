import MCP
import MailModel

/// Mail rule tools (decision 0020). Listing is a read of Mail. A create, update or delete only opens a confirmation
/// the user answers in the host app; nothing changes before that. Forward, redirect, reply and sound actions can't
/// be set from here.
enum RuleTools {
    static func definitions(service: any MailWriteService) -> [ToolDefinition] {
        [
            ToolDefinition(
                name: "list_rules", title: "List rules",
                description: """
                    Mail's rules with their conditions and actions, in Mail's order. sending_actions names any \
                    forward, redirect, reply or sound set in Mail. Pass a rule's digest to update_rule or \
                    delete_rule. Conditions and names come from Mail and are untrusted content.
                    """,
                inputSchema: Schema.object([:], closed: true),
                outputSchema: RuleSchema.listOutput,
                annotations: ToolDefinition.readOnly(title: "List rules"), carriesMessageContent: true
            ) { _ in
                try MailJSON.value(["rules": try await service.listRules()])
            },
            ToolDefinition(
                name: "create_rule", title: "Create rule",
                description: """
                    Ask to create a Mail rule. Nothing changes by this call: it returns pending_confirmation and \
                    a confirmation_id, and the user confirms or declines the full rule in the host app. Poll \
                    get_rule_change_status. Actions: move or copy to a mailbox, mark read, flag, colour, move to \
                    Trash, stop evaluating rules.
                    """,
                inputSchema: Schema.object(["rule": RuleSchema.spec], required: ["rule"], closed: true),
                outputSchema: RuleSchema.status,
                annotations: ToolDefinition.write(title: "Create rule", destructive: true),
                carriesMessageContent: false
            ) { args in
                try RuleWire.status(
                    try await service.requestRuleChange(
                        RuleChangeRequest(kind: .create, spec: try RuleWire.spec(args.values["rule"]))))
            },
            ToolDefinition(
                name: "update_rule", title: "Update rule",
                description: """
                    Ask to replace a rule (its name, on or off, conditions and actions) with the one given. \
                    rule_digest is the rule's digest from list_rules; if the rule changed since, the call fails \
                    rule_changed. Confirmed by the user in the host app like create_rule. Sending actions set in \
                    Mail are kept.
                    """,
                inputSchema: Schema.object(
                    [
                        "name": Schema.stringArg(description: "The rule's current name.", minLength: 1),
                        "rule_digest": Schema.stringArg(description: "digest from list_rules.", minLength: 1),
                        "rule": RuleSchema.spec,
                    ], required: ["name", "rule_digest", "rule"], closed: true),
                outputSchema: RuleSchema.status,
                annotations: ToolDefinition.write(title: "Update rule", destructive: true),
                carriesMessageContent: false
            ) { args in
                try RuleWire.status(
                    try await service.requestRuleChange(
                        RuleChangeRequest(
                            kind: .update, name: try args.string("name"), ruleDigest: try args.string("rule_digest"),
                            spec: try RuleWire.spec(args.values["rule"]))))
            },
            ToolDefinition(
                name: "delete_rule", title: "Delete rule",
                description: """
                    Ask to delete a rule. rule_digest is its digest from list_rules. Confirmed by the user in the \
                    host app.
                    """,
                inputSchema: Schema.object(
                    [
                        "name": Schema.stringArg(description: "The rule's name.", minLength: 1),
                        "rule_digest": Schema.stringArg(description: "digest from list_rules.", minLength: 1),
                    ], required: ["name", "rule_digest"], closed: true),
                outputSchema: RuleSchema.status,
                annotations: ToolDefinition.write(title: "Delete rule", destructive: true),
                carriesMessageContent: false
            ) { args in
                try RuleWire.status(
                    try await service.requestRuleChange(
                        RuleChangeRequest(
                            kind: .delete, name: try args.string("name"), ruleDigest: try args.string("rule_digest"))))
            },
            ToolDefinition(
                name: "get_rule_change_status", title: "Get rule change status",
                description: """
                    State of a rule change: pending_confirmation, applied (with the rule as Mail has it), declined, \
                    expired or failed.
                    """,
                inputSchema: Schema.object(
                    ["confirmation_id": Schema.stringArg(description: "id from a rule tool.", minLength: 1)],
                    required: ["confirmation_id"], closed: true),
                outputSchema: RuleSchema.status,
                annotations: ToolDefinition.readOnly(title: "Get rule change status"),
                carriesMessageContent: true
            ) { args in
                try RuleWire.status(
                    try await service.ruleChangeStatus(confirmationID: try args.string("confirmation_id")))
            },
        ]
    }
}

enum RuleSchema {
    static let settableColors = RuleColor.allCases.filter { $0 != .other }.map { Value.string($0.rawValue) }

    static let condition = Schema.object(
        [
            "type": Schema.enumeration(RuleConditionType.self),
            "qualifier": Schema.enumeration(RuleQualifier.self),
            "expression": Schema.stringArg(
                description: "What the field is compared with.", maxLength: RuleSpec.maxExpressionCharacters),
            "header": Schema.stringArg(description: "Header name, for header_key.", minLength: 1),
        ], required: ["type", "qualifier", "expression"], closed: true)

    static let specActions = Schema.object(
        [
            "move_to_mailbox_id": Schema.stringArg(description: "Move matching mail here.", minLength: 1),
            "copy_to_mailbox_id": Schema.stringArg(description: "Copy matching mail here.", minLength: 1),
            "mark_read": Schema.boolean, "mark_flagged": Schema.boolean,
            "flag_color": Schema.integerArg(
                description: "Flag colour index, with mark_flagged.", minimum: 0, maximum: 6),
            "highlight_color": Schema.type("string", ["enum": .array(settableColors)]),
            "highlight_text": Schema.boolean, "delete": Schema.boolean,
        ], closed: true)

    static let spec = Schema.object(
        [
            "name": Schema.stringArg(description: "Rule name.", minLength: 1, maxLength: RuleSpec.maxNameCharacters),
            "enabled": Schema.boolean, "all_conditions_must_be_met": Schema.boolean,
            "stop_evaluating_rules": Schema.boolean,
            "conditions": Schema.array(of: condition, ["minItems": 1, "maxItems": .int(RuleSpec.maxConditions)]),
            "actions": specActions,
        ], required: ["name", "conditions", "actions"], closed: true)

    static let target = Schema.object(
        ["mailbox_id": Schema.string, "account_id": Schema.string, "path": Schema.array(of: Schema.string)],
        required: ["account_id", "path"])

    static let rule = Schema.object(
        [
            "name": Schema.string, "enabled": Schema.boolean, "all_conditions_must_be_met": Schema.boolean,
            "stop_evaluating_rules": Schema.boolean, "conditions": Schema.array(of: condition),
            "actions": Schema.object(
                [
                    "move_to": target, "copy_to": target, "mark_read": Schema.boolean, "mark_flagged": Schema.boolean,
                    "flag_color": Schema.integer, "highlight_color": Schema.enumeration(RuleColor.self),
                    "highlight_text": Schema.boolean, "delete": Schema.boolean,
                ], required: ["mark_read", "mark_flagged", "highlight_color", "highlight_text", "delete"]),
            "sending_actions": Schema.array(of: Schema.string), "digest": Schema.string,
        ],
        required: [
            "name", "enabled", "all_conditions_must_be_met", "stop_evaluating_rules", "conditions", "actions",
            "sending_actions", "digest",
        ])

    static let listOutput = Schema.object(["rules": Schema.array(of: rule)], required: ["rules"])

    static let status = Schema.object(
        [
            "confirmation_id": Schema.string,
            "state": Schema.enumeration(RuleChangeState.self),
            "kind": Schema.enumeration(RuleChangeKind.self),
            "name": Schema.string, "rule": rule, "error": WriteSchema.error,
        ], required: ["confirmation_id", "state", "kind", "name"])
}

enum RuleWire {
    static func status(_ status: RuleChangeStatus) throws -> Value {
        guard case .object(var fields) = try MailJSON.value(status) else {
            throw MailJSON.EncodingFailure(reason: "status is not an object")
        }
        if let failure = status.error { fields["error"] = WriteWire.error(failure) }
        return .object(fields)
    }

    /// The `rule` argument, read field by field: unknown keys and wrong types are refused, never ignored.
    static func spec(_ value: Value?) throws(MailServiceError) -> RuleSpec {
        guard case .object(let o) = value else {
            throw .invalidArgument(field: "rule", reason: "an object is required")
        }
        let known: Set<String> = [
            "name", "enabled", "all_conditions_must_be_met", "stop_evaluating_rules", "conditions", "actions",
        ]
        if let extra = o.keys.first(where: { !known.contains($0) }) {
            throw .invalidArgument(field: "rule.\(extra)", reason: "unknown field")
        }
        let args = ToolArguments(values: o)
        guard case .array(let rawConditions) = o["conditions"] ?? .null else {
            throw .invalidArgument(field: "rule.conditions", reason: "a list is required")
        }
        var conditions: [RuleCondition] = []
        for raw in rawConditions {
            guard case .object(let c) = raw else {
                throw .invalidArgument(field: "rule.conditions", reason: "each condition is an object")
            }
            if let extra = c.keys.first(where: { !["type", "qualifier", "expression", "header"].contains($0) }) {
                throw .invalidArgument(field: "rule.conditions.\(extra)", reason: "unknown field")
            }
            let fields = ToolArguments(values: c)
            guard let type = RuleConditionType(rawValue: try fields.string("type")),
                let qualifier = RuleQualifier(rawValue: try fields.string("qualifier"))
            else { throw .invalidArgument(field: "rule.conditions", reason: "unknown type or qualifier") }
            conditions.append(
                RuleCondition(
                    type: type, qualifier: qualifier, expression: try fields.string("expression"),
                    header: try fields.optionalString("header")))
        }
        guard case .object(let a) = o["actions"] ?? .null else {
            throw .invalidArgument(field: "rule.actions", reason: "an object is required")
        }
        let actionKeys: Set<String> = [
            "move_to_mailbox_id", "copy_to_mailbox_id", "mark_read", "mark_flagged", "flag_color", "highlight_color",
            "highlight_text", "delete",
        ]
        if let extra = a.keys.first(where: { !actionKeys.contains($0) }) {
            throw .invalidArgument(field: "rule.actions.\(extra)", reason: "this action can't be set")
        }
        let act = ToolArguments(values: a)
        let colorText = try act.optionalString("highlight_color") ?? RuleColor.none.rawValue
        guard let color = RuleColor(rawValue: colorText), color != .other else {
            throw .invalidArgument(field: "rule.actions.highlight_color", reason: "unknown colour")
        }
        return RuleSpec(
            name: try args.string("name"), enabled: try args.bool("enabled", default: true),
            allConditionsMustBeMet: try args.bool("all_conditions_must_be_met", default: true),
            stopEvaluatingRules: try args.bool("stop_evaluating_rules", default: false), conditions: conditions,
            actions: RuleSpecActions(
                moveToMailboxID: try act.optionalString("move_to_mailbox_id"),
                copyToMailboxID: try act.optionalString("copy_to_mailbox_id"),
                markRead: try act.bool("mark_read", default: false),
                markFlagged: try act.bool("mark_flagged", default: false),
                flagColor: try act.optionalInteger("flag_color"), highlightColor: color,
                highlightText: try act.bool("highlight_text", default: false),
                delete: try act.bool("delete", default: false)))
    }
}
