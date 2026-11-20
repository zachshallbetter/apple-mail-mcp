import Foundation
import MailModel

/// Wire format of every message crossing the XPC boundary (decision 0006).
///
/// Each direction carries exactly one JSON document in an `Data` argument:
/// keys sorted, dates as seconds since 1970, at most `XPCCodec.maxMessageBytes` (8 MiB).
/// The top level always has an integer `version`; a peer refuses any version it does not know
/// before it looks at the rest of the document.
public enum XPCEnvelopeVersion {
    public static let current = 1
}

/// Exhaustive list of `MailReadService` and `MailWriteService` calls. Raw values are the wire names.
public enum XPCMethod: String, Codable, Sendable, Hashable, CaseIterable {
    case listAccounts = "list_accounts"
    case listMailboxes = "list_mailboxes"
    case search
    case getMessage = "get_message"
    case getMessages = "get_messages"
    case getThread = "get_thread"
    case getAttachment = "get_attachment"
    case listDrafts = "list_drafts"
    case findAwaitingReply = "find_awaiting_reply"
    case listChanges = "list_changes"
    case semanticSearch = "semantic_search"
    case getThreadSummary = "get_thread_summary"
    case searchPeople = "search_people"
    case getPerson = "get_person"
    case resolveRecipients = "resolve_recipients"
    case listSubscriptions = "list_subscriptions"
    case listInvites = "list_invites"
    case getInvite = "get_invite"
    case checkInvite = "check_invite"
    case status

    // MailWriteService. A server without a write service answers these with `policyDenied`.
    case createDraft = "create_draft"
    case updateDraft = "update_draft"
    case createReplyDraft = "create_reply_draft"
    case createForwardDraft = "create_forward_draft"
    case createRedirectDraft = "create_redirect_draft"
    case discardDraft = "discard_draft"
    case organizeMessages = "organize_messages_v1"
    case pendingOrganize = "pending_organize_v1"
    case organizeStatus = "organize_status_v1"
    case resumeOrganize = "resume_organize_v1"
    case cancelOrganize = "cancel_organize_v1"
    case reconcileOrganize = "reconcile_organize_v1"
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
    case getSendStatus = "get_send_status"
    case listRules = "list_rules"
    case requestRuleChange = "request_rule_change"
    case getRuleChangeStatus = "get_rule_change_status"
    case setFollowUp = "set_follow_up"
    case listFollowUps = "list_follow_ups"
    case cancelFollowUp = "cancel_follow_up"
    case requestSnooze = "request_snooze"
    case getSnoozeStatus = "get_snooze_status"
    case listSnoozed = "list_snoozed"
    case unsnoozeMessages = "unsnooze_messages"
    case listSignatures = "list_signatures"
    case listTemplates = "list_templates"
    case saveTemplate = "save_template"
    case deleteTemplate = "delete_template"
    case createDraftFromTemplate = "create_draft_from_template"
    case scheduleSend = "schedule_send"
    case getScheduledSend = "get_scheduled_send"
    case listScheduledSends = "list_scheduled_sends"
    case cancelScheduledSend = "cancel_scheduled_send"
    case triageInbox = "triage_inbox"
    case listCleanups = "list_cleanups"
    case previewCleanup = "preview_cleanup"
    case requestCleanupChange = "request_cleanup_change"
    case getCleanupChangeStatus = "get_cleanup_change_status"
    case runCleanup = "run_cleanup"
    case reviewCleanups = "review_cleanups"
    case restoreCleanupMessages = "restore_cleanup_messages"
}

/// Client to server message.
///
/// `method` stays a string on the wire so that an unknown method is a typed refusal rather than a
/// decoding failure. `deadlineUnixMillis` is an absolute deadline; both processes run on one host.
public struct XPCRequestEnvelope: Codable, Sendable, Hashable {
    public var version: Int
    public var requestID: String
    public var method: String
    public var deadlineUnixMillis: Int64
    public var payload: Data

    public init(
        version: Int = XPCEnvelopeVersion.current, requestID: String, method: String, deadlineUnixMillis: Int64,
        payload: Data
    ) {
        self.version = version
        self.requestID = requestID
        self.method = method
        self.deadlineUnixMillis = deadlineUnixMillis
        self.payload = payload
    }
}

/// Why a peer refused to process a message. Refusals are about the message, never about mail.
public enum XPCRefusal: Error, Codable, Sendable, Hashable {
    case messageTooLarge(limit: Int)
    case responseTooLarge(limit: Int)
    case unsupportedVersion(received: Int, supported: Int)
    case unknownMethod(String)
    case malformedMessage
    case duplicateRequest
    case tooManyInFlight(limit: Int)
}

/// Result carried by a response.
public enum XPCResponseOutcome: Codable, Sendable, Hashable {
    case success(payload: Data)
    case serviceError(MailServiceError)
    case refusal(XPCRefusal)
}

/// Server to client message. `requestID` is empty when the request could not be parsed far enough to know it.
public struct XPCResponseEnvelope: Codable, Sendable, Hashable {
    public var version: Int
    public var requestID: String
    public var outcome: XPCResponseOutcome

    public init(version: Int = XPCEnvelopeVersion.current, requestID: String, outcome: XPCResponseOutcome) {
        self.version = version
        self.requestID = requestID
        self.outcome = outcome
    }
}
