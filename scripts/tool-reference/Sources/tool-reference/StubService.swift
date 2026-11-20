import Foundation
import MailModel

/// Satisfies both service protocols; listing tools never calls them.
struct StubService: MailReadService, MailWriteService {
    private static let unused = MailServiceError.internalError(reason: "tool-reference stub")

    func listAccounts() async throws(MailServiceError) -> [Account] { throw Self.unused }
    func listMailboxes(accountID: String?) async throws(MailServiceError) -> [Mailbox] { throw Self.unused }
    func search(_ request: SearchRequest) async throws(MailServiceError) -> SearchPage { throw Self.unused }
    func getMessage(id: String, mailboxID: String?, format: MessageFormat) async throws(MailServiceError)
        -> MessageDetail
    { throw Self.unused }
    func getMessages(ids: [String]) async throws(MailServiceError) -> [MessageDetail] { throw Self.unused }
    func getThread(id: String) async throws(MailServiceError) -> ThreadDetail { throw Self.unused }
    func getAttachment(messageID: String, index: Int, mode: AttachmentMode) async throws(MailServiceError)
        -> AttachmentContent
    { throw Self.unused }
    func listDrafts(accountID: String?) async throws(MailServiceError) -> [MessageSummary] { throw Self.unused }
    func findAwaitingReply(_ request: AwaitingReplyRequest) async throws(MailServiceError) -> [MessageSummary] {
        throw Self.unused
    }
    func listChanges(_ request: ChangesRequest) async throws(MailServiceError) -> ChangePage { throw Self.unused }
    func semanticSearch(_ request: SemanticSearchRequest) async throws(MailServiceError) -> [ScoredMessage] {
        throw Self.unused
    }
    func getThreadSummary(id: String) async throws(MailServiceError) -> ThreadSummary { throw Self.unused }
    func searchPeople(_ request: PeopleRequest) async throws(MailServiceError) -> PeoplePage { throw Self.unused }
    func getPerson(email: String) async throws(MailServiceError) -> PersonDetail { throw Self.unused }
    func resolveRecipients(names: [String]) async throws(MailServiceError) -> RecipientResolutionPage {
        throw Self.unused
    }
    func listSubscriptions(_ request: SubscriptionsRequest) async throws(MailServiceError) -> [Subscription] {
        throw Self.unused
    }
    func listInvites(_ request: InvitesRequest) async throws(MailServiceError) -> [InviteSummary] { throw Self.unused }
    func getInvite(messageID: String) async throws(MailServiceError) -> InviteDetail { throw Self.unused }
    func checkInvite(messageID: String) async throws(MailServiceError) -> InviteCheck { throw Self.unused }
    func status() async throws(MailServiceError) -> ServerStatus { throw Self.unused }

    func createDraft(_ input: DraftInput) async throws(MailServiceError) -> DraftResult { throw Self.unused }
    func updateDraft(id: String, patch: DraftPatch) async throws(MailServiceError) -> DraftResult { throw Self.unused }
    func createReplyDraft(
        messageID: String, mailboxID: String?, replyAll: Bool, body: String, attachmentPaths: [String],
        signature: String?
    ) async throws(MailServiceError) -> DraftResult { throw Self.unused }
    func createForwardDraft(
        messageID: String, mailboxID: String?, to: [Address], body: String, includeAttachments: Bool,
        signature: String?
    ) async throws(MailServiceError) -> DraftResult { throw Self.unused }
    func createRedirectDraft(messageID: String, mailboxID: String?, to: [Address]) async throws(MailServiceError)
        -> DraftResult
    { throw Self.unused }
    func discardDraft(id: String) async throws(MailServiceError) -> WriteOutcome { throw Self.unused }
    func moveMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult {
        throw Self.unused
    }
    func copyMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult {
        throw Self.unused
    }
    func setMessageState(ids: [String], change: MessageStateChange) async throws(MailServiceError) -> WriteResult {
        throw Self.unused
    }
    func archiveMessages(ids: [String]) async throws(MailServiceError) -> WriteResult { throw Self.unused }
    func trashMessages(ids: [String]) async throws(MailServiceError) -> WriteResult { throw Self.unused }
    func planBatch(query: String, actions: [BatchAction]) async throws(MailServiceError) -> BatchPlan {
        throw Self.unused
    }
    func applyPlan(id: String) async throws(MailServiceError) -> WriteResult { throw Self.unused }
    func createMailbox(accountID: String, path: String) async throws(MailServiceError) -> Mailbox { throw Self.unused }
    func renameMailbox(id: String, newPath: String) async throws(MailServiceError) -> Mailbox { throw Self.unused }
    func deleteMailbox(id: String) async throws(MailServiceError) -> WriteOutcome { throw Self.unused }
    func requestSend(draftID: String) async throws(MailServiceError) -> SendStatus { throw Self.unused }
    func sendStatus(confirmationID: String) async throws(MailServiceError) -> SendStatus { throw Self.unused }
    func listRules() async throws(MailServiceError) -> [MailRule] { throw Self.unused }
    func requestRuleChange(_ request: RuleChangeRequest) async throws(MailServiceError) -> RuleChangeStatus {
        throw Self.unused
    }
    func ruleChangeStatus(confirmationID: String) async throws(MailServiceError) -> RuleChangeStatus {
        throw Self.unused
    }
    func setFollowUp(_ request: FollowUpRequest) async throws(MailServiceError) -> FollowUp { throw Self.unused }
    func listFollowUps() async throws(MailServiceError) -> FollowUpList { throw Self.unused }
    func cancelFollowUp(id: String) async throws(MailServiceError) -> WriteOutcome { throw Self.unused }
    func requestSnooze(_ request: SnoozeRequest) async throws(MailServiceError) -> SnoozeStatus { throw Self.unused }
    func snoozeStatus(confirmationID: String) async throws(MailServiceError) -> SnoozeStatus { throw Self.unused }
    func listSnoozed() async throws(MailServiceError) -> [SnoozedMessage] { throw Self.unused }
    func unsnoozeMessages(ids: [String]) async throws(MailServiceError) -> WriteResult { throw Self.unused }
    func listSignatures() async throws(MailServiceError) -> [MailSignature] { throw Self.unused }
    func listTemplates() async throws(MailServiceError) -> [MailTemplate] { throw Self.unused }
    func saveTemplate(_ input: TemplateInput) async throws(MailServiceError) -> MailTemplate { throw Self.unused }
    func deleteTemplate(name: String) async throws(MailServiceError) -> WriteOutcome { throw Self.unused }
    func createDraftFromTemplate(_ request: TemplateDraftRequest) async throws(MailServiceError) -> DraftResult {
        throw Self.unused
    }
    func scheduleSend(draftID: String, at: Date) async throws(MailServiceError) -> ScheduledSend { throw Self.unused }
    func scheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend { throw Self.unused }
    func listScheduledSends() async throws(MailServiceError) -> [ScheduledSend] { throw Self.unused }
    func cancelScheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend { throw Self.unused }
    func triageInbox(_ request: TriageRequest) async throws(MailServiceError) -> TriageResult { throw Self.unused }
    func listCleanups() async throws(MailServiceError) -> [Cleanup] { throw Self.unused }
    func previewCleanup(_ definition: CleanupDefinition) async throws(MailServiceError) -> CleanupPreview {
        throw Self.unused
    }
    func requestCleanupChange(_ request: CleanupChangeRequest) async throws(MailServiceError) -> CleanupChangeStatus {
        throw Self.unused
    }
    func cleanupChangeStatus(confirmationID: String) async throws(MailServiceError) -> CleanupChangeStatus {
        throw Self.unused
    }
    func runCleanup(id: String) async throws(MailServiceError) -> CleanupRun { throw Self.unused }
    func reviewCleanups(period: CleanupPeriod, cleanupID: String?) async throws(MailServiceError) -> CleanupReview {
        throw Self.unused
    }
    func restoreCleanupMessages(runID: String?, messageIDs: [String]) async throws(MailServiceError) -> WriteResult {
        throw Self.unused
    }
}
