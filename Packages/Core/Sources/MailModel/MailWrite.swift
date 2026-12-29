import Foundation

// Write and send contracts (PRD §5 Organize/Compose/Send; decisions 0002, 0003, 0012).
// Every write is applied through Mail.app, read back, and reported with its verification outcome.

/// Fields of a draft. Bodies are plain text. Attachment paths must sit inside the allowlisted folder (PRD §6).
public struct DraftInput: Codable, Sendable, Hashable {
    /// Sending account; nil lets Mail choose its default.
    public var accountID: String?
    /// Sender address when the account has several.
    public var from: String?
    public var to: [Address]
    public var cc: [Address]
    public var bcc: [Address]
    public var subject: String
    public var body: String
    public var attachmentPaths: [String]
    /// A signature from Mail, by name (decision 0023); Mail places it below the body.
    public var signature: String?

    public init(
        accountID: String? = nil, from: String? = nil, to: [Address] = [], cc: [Address] = [], bcc: [Address] = [],
        subject: String = "", body: String = "", attachmentPaths: [String] = [], signature: String? = nil
    ) {
        self.accountID = accountID
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.attachmentPaths = attachmentPaths
        self.signature = signature
    }
}

/// Partial update of a draft: nil fields stay as they are.
public struct DraftPatch: Codable, Sendable, Hashable {
    public var to: [Address]?
    public var cc: [Address]?
    public var bcc: [Address]?
    public var subject: String?
    public var body: String?
    public var attachmentPaths: [String]?

    public init(
        to: [Address]? = nil, cc: [Address]? = nil, bcc: [Address]? = nil, subject: String? = nil,
        body: String? = nil, attachmentPaths: [String]? = nil
    ) {
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.attachmentPaths = attachmentPaths
    }
}

/// Which fields the read-back check confirmed (PRD §6).
public struct DraftVerification: Codable, Sendable, Hashable {
    public var recipientsMatch: Bool
    public var subjectMatches: Bool
    public var bodyDigestMatches: Bool
    /// For replies: In-Reply-To and References point at the original. Nil when not a reply.
    public var threadingHeadersMatch: Bool?
    public var attachmentsMatch: Bool
    /// For replies and forwards: the requested text is not inside the quoted part of the message Mail will send (its
    /// MIME source). Nil when not checked.
    public var bodyOutsideQuote: Bool?
    /// With a signature: Mail placed it below the body (decision 0023). Nil when none was asked for.
    public var signatureMatches: Bool?

    public var allMatch: Bool {
        recipientsMatch && subjectMatches && bodyDigestMatches && (threadingHeadersMatch ?? true) && attachmentsMatch
            && (bodyOutsideQuote ?? true) && (signatureMatches ?? true)
    }

    public init(
        recipientsMatch: Bool, subjectMatches: Bool, bodyDigestMatches: Bool, threadingHeadersMatch: Bool?,
        attachmentsMatch: Bool, bodyOutsideQuote: Bool? = nil, signatureMatches: Bool? = nil
    ) {
        self.recipientsMatch = recipientsMatch
        self.subjectMatches = subjectMatches
        self.bodyDigestMatches = bodyDigestMatches
        self.threadingHeadersMatch = threadingHeadersMatch
        self.attachmentsMatch = attachmentsMatch
        self.bodyOutsideQuote = bodyOutsideQuote
        self.signatureMatches = signatureMatches
    }
}

/// A saved draft and how its read-back went. A failed verification is reported as an error, never as success.
public struct DraftResult: Codable, Sendable, Hashable {
    public var draft: MessageSummary
    public var verification: DraftVerification

    public init(draft: MessageSummary, verification: DraftVerification) {
        self.draft = draft
        self.verification = verification
    }
}

/// State changes for `set_message_state`; nil fields stay as they are.
public struct MessageStateChange: Codable, Sendable, Hashable {
    public var read: Bool?
    public var flagged: Bool?
    /// Mail flag colour index 0–6. Setting a colour also flags the message.
    public var flagColor: Int?
    public var junk: Bool?

    public init(read: Bool? = nil, flagged: Bool? = nil, flagColor: Int? = nil, junk: Bool? = nil) {
        self.read = read
        self.flagged = flagged
        self.flagColor = flagColor
        self.junk = junk
    }
}

/// Outcome for one message in an organize call. A bounded pass may leave IDs unattempted.
/// `failed/cancelled` means the organize item was not dispatched; `unverified/timeout` or
/// `unverified/cancelled` means it may have applied. Reconcile before retrying uncertain items.
public struct WriteOutcome: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable, Hashable {
        /// Applied and confirmed by read-back.
        case verified
        /// The write may have applied, but completion or read-back did not confirm it.
        case unverified
        case failed
        /// Already in the requested state; nothing was done.
        case unchanged
    }

    public var id: String
    public var status: Status
    public var error: MailServiceError?
    /// Journal key for a covered workflow item; retain for status after a partial result.
    public var operationKey: String?

    public init(id: String, status: Status, error: MailServiceError? = nil, operationKey: String? = nil) {
        self.id = id
        self.status = status
        self.error = error
        self.operationKey = operationKey
    }
}

/// Result of an organize call over many IDs.
public struct WriteResult: Codable, Sendable, Hashable {
    public static let maxIDs = 50
    public var outcomes: [WriteOutcome]

    public init(outcomes: [WriteOutcome]) { self.outcomes = outcomes }
}

/// One action in a batch plan.
public enum BatchAction: Codable, Sendable, Hashable {
    case move(toMailboxID: String)
    case copy(toMailboxID: String)
    case setState(MessageStateChange)
    case archive
    case trash
}

/// Dry-run plan: what `apply_plan` would touch. `snapshotDigest` covers the matched IDs and their state;
/// `apply_plan` refuses with `planStale` if the digest no longer matches.
public struct BatchPlan: Codable, Sendable, Hashable {
    public static let maxMessages = 500
    public var id: String
    public var query: String
    public var actions: [BatchAction]
    public var matchedCount: Int
    public var sample: [MessageSummary]
    public var snapshotDigest: String
    public var expiresAt: Date

    public init(
        id: String, query: String, actions: [BatchAction], matchedCount: Int, sample: [MessageSummary],
        snapshotDigest: String, expiresAt: Date
    ) {
        self.id = id
        self.query = query
        self.actions = actions
        self.matchedCount = matchedCount
        self.sample = sample
        self.snapshotDigest = snapshotDigest
        self.expiresAt = expiresAt
    }
}

/// Where a send stands (decision 0003; 0012 choice A).
public enum SendState: String, Codable, Sendable, Hashable, CaseIterable {
    /// Waiting for the user's click in the host app dialog.
    case pendingConfirmation = "pending_confirmation"
    case sent
    case declined
    case expired
    case failed
}

/// Status of one send request. `confirmationID` is stable for the request's lifetime.
public struct SendStatus: Codable, Sendable, Hashable {
    public var confirmationID: String
    public var draftID: String
    public var state: SendState
    /// Digest of the exact draft the confirmation covers (0003); any edit invalidates it.
    public var draftDigest: String
    public var recipients: [Address]
    public var subject: UntrustedText
    public var updatedAt: Date
    public var error: MailServiceError?

    public init(
        confirmationID: String, draftID: String, state: SendState, draftDigest: String, recipients: [Address],
        subject: UntrustedText, updatedAt: Date, error: MailServiceError? = nil
    ) {
        self.confirmationID = confirmationID
        self.draftID = draftID
        self.state = state
        self.draftDigest = draftDigest
        self.recipients = recipients
        self.subject = subject
        self.updatedAt = updatedAt
        self.error = error
    }
}

/// Write operations (0.2–0.3). Implemented by the agent; called by the shim over XPC.
public protocol MailWriteService: Sendable {
    func organizeMessages(_ request: OrganizeRequest) async throws(MailServiceError) -> OrganizeReceipt
    func pendingOrganize() async throws(MailServiceError) -> [OrganizeReceipt]
    func organizeStatus(key: String) async throws(MailServiceError) -> OrganizeReceipt
    func resumeOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt
    func cancelOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt
    func reconcileOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt
    func createDraft(_ input: DraftInput) async throws(MailServiceError) -> DraftResult
    func updateDraft(id: String, patch: DraftPatch) async throws(MailServiceError) -> DraftResult
    func createReplyDraft(
        messageID: String, mailboxID: String?, replyAll: Bool, body: String, attachmentPaths: [String],
        signature: String?
    ) async throws(MailServiceError) -> DraftResult
    func createForwardDraft(
        messageID: String, mailboxID: String?, to: [Address], body: String, includeAttachments: Bool,
        signature: String?
    ) async throws(MailServiceError) -> DraftResult
    func createRedirectDraft(messageID: String, mailboxID: String?, to: [Address]) async throws(MailServiceError)
        -> DraftResult
    func discardDraft(id: String) async throws(MailServiceError) -> WriteOutcome

    func moveMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult
    func copyMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult
    func setMessageState(ids: [String], change: MessageStateChange) async throws(MailServiceError) -> WriteResult
    func archiveMessages(ids: [String]) async throws(MailServiceError) -> WriteResult
    func trashMessages(ids: [String]) async throws(MailServiceError) -> WriteResult

    func planBatch(query: String, actions: [BatchAction]) async throws(MailServiceError) -> BatchPlan
    func applyPlan(id: String) async throws(MailServiceError) -> WriteResult

    func createMailbox(accountID: String, path: String) async throws(MailServiceError) -> Mailbox
    func renameMailbox(id: String, newPath: String) async throws(MailServiceError) -> Mailbox
    /// Refuses with `policyDenied` unless the mailbox is empty.
    func deleteMailbox(id: String) async throws(MailServiceError) -> WriteOutcome

    func requestSend(draftID: String) async throws(MailServiceError) -> SendStatus
    func sendStatus(confirmationID: String) async throws(MailServiceError) -> SendStatus

    /// Mail's rules, read from Mail (decision 0020).
    func listRules() async throws(MailServiceError) -> [MailRule]
    /// Opens a confirmation for a rule change; nothing changes until the user confirms it in the host app.
    func requestRuleChange(_ request: RuleChangeRequest) async throws(MailServiceError) -> RuleChangeStatus
    func ruleChangeStatus(confirmationID: String) async throws(MailServiceError) -> RuleChangeStatus

    /// Watches a thread until `due` (decision 0022); with `remind`, also adds a reminder in Reminders. Changes no mail.
    func setFollowUp(_ request: FollowUpRequest) async throws(MailServiceError) -> FollowUp
    /// Follow-ups set through the server, with their state, and threads awaiting someone else's reply.
    func listFollowUps() async throws(MailServiceError) -> FollowUpList
    /// Removes a follow-up and the reminder the server made for it.
    func cancelFollowUp(id: String) async throws(MailServiceError) -> WriteOutcome
    /// Opens a confirmation to move messages to Snoozed now and back to the Inbox at `until`.
    func requestSnooze(_ request: SnoozeRequest) async throws(MailServiceError) -> SnoozeStatus
    func snoozeStatus(confirmationID: String) async throws(MailServiceError) -> SnoozeStatus
    /// Snoozed messages, newest first, including those already returned.
    func listSnoozed() async throws(MailServiceError) -> [SnoozedMessage]
    /// Moves snoozed messages back to the Inbox now.
    func unsnoozeMessages(ids: [String]) async throws(MailServiceError) -> WriteResult

    /// Mail's signatures (decision 0023).
    func listSignatures() async throws(MailServiceError) -> [MailSignature]
    /// Templates kept by the server, by name.
    func listTemplates() async throws(MailServiceError) -> [MailTemplate]
    /// Creates or replaces a template.
    func saveTemplate(_ input: TemplateInput) async throws(MailServiceError) -> MailTemplate
    func deleteTemplate(name: String) async throws(MailServiceError) -> WriteOutcome
    /// Fills a template's placeholders and creates the draft; refused when any placeholder or value is unmatched.
    func createDraftFromTemplate(_ request: TemplateDraftRequest) async throws(MailServiceError) -> DraftResult
    /// Opens a confirmation to send a draft at `at`; it goes out then only if the draft is unchanged.
    func scheduleSend(draftID: String, at: Date) async throws(MailServiceError) -> ScheduledSend
    func scheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend
    /// Scheduled sends, soonest first, including settled ones.
    func listScheduledSends() async throws(MailServiceError) -> [ScheduledSend]
    func cancelScheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend

    /// Standing cleanups (decision 0027), in the allowed accounts.
    func listCleanups() async throws(MailServiceError) -> [Cleanup]
    /// What a definition would move now. Changes nothing.
    func previewCleanup(_ definition: CleanupDefinition) async throws(MailServiceError) -> CleanupPreview
    /// Opens a confirmation to create, update or delete a cleanup; nothing is saved until the user confirms it in the
    /// host app.
    func requestCleanupChange(_ request: CleanupChangeRequest) async throws(MailServiceError) -> CleanupChangeStatus
    func cleanupChangeStatus(confirmationID: String) async throws(MailServiceError) -> CleanupChangeStatus
    /// Runs a cleanup now.
    func runCleanup(id: String) async throws(MailServiceError) -> CleanupRun
    /// What cleanups moved in the last day, week or month.
    func reviewCleanups(period: CleanupPeriod, cleanupID: String?) async throws(MailServiceError) -> CleanupReview
    /// Moves messages a cleanup moved back to where they came from: a run, or the listed messages.
    func restoreCleanupMessages(runID: String?, messageIDs: [String]) async throws(MailServiceError) -> WriteResult

    /// Inbox messages sorted into buckets by fixed rules, each with the reasons (decision 0024). Changes no mail.
    func triageInbox(_ request: TriageRequest) async throws(MailServiceError) -> TriageResult
}
