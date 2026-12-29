/// Every operation the gate decides on: each `MailWriteService` method, plus the host-app click that confirms a send.
public enum WriteOperation: String, Sendable, Hashable, CaseIterable {
    /// Internal durability checkpoint; never a Mail mutation or client-callable action.
    case organizeCheckpoint = "organize_journal_checkpoint"
    case createDraft = "create_draft"
    case updateDraft = "update_draft"
    case createReplyDraft = "create_reply_draft"
    case createForwardDraft = "create_forward_draft"
    case createRedirectDraft = "create_redirect_draft"
    case discardDraft = "discard_draft"
    case moveMessages = "move_messages"
    case copyMessages = "copy_messages"
    case setMessageState = "set_message_state"
    case archiveMessages = "archive_messages"
    case trashMessages = "trash_messages"
    case planBatch = "plan_batch"
    case applyPlan = "apply_plan"
    case createMailbox = "create_mailbox"
    case renameMailbox = "rename_mailbox"
    case deleteMailbox = "delete_mailbox"
    case requestSend = "request_send"
    case confirmSend = "confirm_send"
    case sendStatus = "send_status"
    case listRules = "list_rules"
    case createRule = "create_rule"
    case updateRule = "update_rule"
    case deleteRule = "delete_rule"
    case ruleChangeStatus = "rule_change_status"
    case setFollowUp = "set_follow_up"
    case cancelFollowUp = "cancel_follow_up"
    case listFollowUps = "list_follow_ups"
    case snoozeMessages = "snooze_messages"
    case snoozeStatus = "snooze_status"
    case listSnoozed = "list_snoozed"
    case unsnoozeMessages = "unsnooze_messages"
    /// The agent moving a snoozed message back at its time (decision 0022).
    case returnSnoozed = "return_snoozed"
    case listSignatures = "list_signatures"
    case listTemplates = "list_templates"
    case saveTemplate = "save_template"
    case deleteTemplate = "delete_template"
    case scheduleSend = "schedule_send"
    /// The agent sending a scheduled draft at its time (decision 0023).
    case sendScheduled = "send_scheduled"
    case scheduledSendStatus = "scheduled_send_status"
    case cancelScheduledSend = "cancel_scheduled_send"
    case triageInbox = "triage_inbox"
    // Standing cleanups (decision 0027).
    case listCleanups = "list_cleanups"
    case previewCleanup = "preview_cleanup"
    case createCleanup = "create_cleanup"
    case updateCleanup = "update_cleanup"
    case deleteCleanup = "delete_cleanup"
    case cleanupChangeStatus = "cleanup_change_status"
    case runCleanup = "run_cleanup"
    /// The agent running a cleanup on its schedule.
    case runScheduledCleanup = "run_scheduled_cleanup"
    case reviewCleanups = "review_cleanups"
    case restoreCleanupMessages = "restore_cleanup_messages"

    public enum Kind: Sendable, Hashable {
        /// Changes mail or drafts.
        case mutation
        /// Starts or completes a send.
        case send
        /// Changes nothing: a dry-run plan or a status lookup.
        case query
    }

    public var kind: Kind {
        switch self {
        case .createDraft, .updateDraft, .createReplyDraft, .createForwardDraft, .createRedirectDraft,
            .discardDraft, .moveMessages, .copyMessages, .setMessageState, .archiveMessages, .trashMessages,
            .applyPlan, .createMailbox, .renameMailbox, .deleteMailbox, .createRule, .updateRule, .deleteRule,
            .setFollowUp,
            .cancelFollowUp, .snoozeMessages, .unsnoozeMessages, .returnSnoozed, .saveTemplate, .deleteTemplate,
            .createCleanup, .updateCleanup, .deleteCleanup, .runCleanup, .runScheduledCleanup,
            .restoreCleanupMessages:
            return .mutation
        case .requestSend, .confirmSend, .scheduleSend, .sendScheduled:
            return .send
        // Cancelling a scheduled send only stops one: it stays allowed when sending or writing is turned off.
        case .organizeCheckpoint, .planBatch, .sendStatus, .listRules, .ruleChangeStatus, .listFollowUps, .snoozeStatus,
            .listSnoozed,
            .listSignatures, .listTemplates, .scheduledSendStatus, .cancelScheduledSend, .triageInbox, .listCleanups,
            .previewCleanup, .cleanupChangeStatus, .reviewCleanups:
            return .query
        }
    }
}

public struct WriteRequest: Sendable, Hashable {
    public var operation: WriteOperation
    /// Every account the call touches, resolved by the caller. Needed whenever an account allowlist is set.
    public var accountIDs: [String]

    public init(operation: WriteOperation, accountIDs: [String] = []) {
        self.operation = operation
        self.accountIDs = accountIDs
    }
}

public enum DenyReason: String, Sendable, Hashable, CaseIterable {
    case readOnly = "read_only"
    case sendDisabled = "send_disabled"
    /// An account allowlist is set but the call did not name its account.
    case accountUnspecified = "account_unspecified"
    case accountNotAllowed = "account_not_allowed"
}

public enum PolicyDecision: Sendable, Hashable {
    case allow
    case deny(DenyReason)
}

/// Deny-by-default gate: `.allow` is reached only after every applicable check passes.
public struct PolicyGate: Sendable {
    public let settings: PolicySettings

    public init(settings: PolicySettings) { self.settings = settings }

    public func decide(_ request: WriteRequest) -> PolicyDecision {
        switch request.operation.kind {
        case .query:
            return .allow
        case .mutation:
            if settings.readOnly { return .deny(.readOnly) }
        case .send:
            if settings.readOnly { return .deny(.readOnly) }
            if !settings.sendEnabled { return .deny(.sendDisabled) }
        }
        if let allowed = settings.accountAllowlist {
            if request.accountIDs.isEmpty { return .deny(.accountUnspecified) }
            if !request.accountIDs.allSatisfy(allowed.contains) { return .deny(.accountNotAllowed) }
        }
        return .allow
    }
}
