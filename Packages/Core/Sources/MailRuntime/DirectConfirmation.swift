import Foundation
import MailModel
import MailPolicy
import MailService
import Synchronization

/// Asks the user to confirm one send, out of band (decision 0003): the MCP client can't answer it.
public protocol ConfirmationPrompter: Sendable {
    func ask(_ draft: DraftSnapshot, confirmationID: String, timeoutSeconds: Int) async -> ConfirmationDialog.Answer
    /// A rule change (decision 0020), shown as the prompt describes it.
    func askRuleChange(_ prompt: RuleChangePrompt, timeoutSeconds: Int) async -> ConfirmationDialog.Answer
    /// A snooze (decision 0022): the messages and when they come back.
    func askSnooze(_ prompt: SnoozePrompt, timeoutSeconds: Int) async -> ConfirmationDialog.Answer
    /// A scheduled send (decision 0023): the send and when it goes out.
    func askScheduledSend(_ prompt: ScheduledSendPrompt, timeoutSeconds: Int) async -> ConfirmationDialog.Answer
    /// A cleanup change (decision 0027): the definition and what its first run would move.
    func askCleanupChange(_ prompt: CleanupPrompt, timeoutSeconds: Int) async -> ConfirmationDialog.Answer
}

/// Direct mode's prompter: a native macOS dialog through `osascript`. The agent uses the host app instead (0017).
public struct DialogPrompter: ConfirmationPrompter {
    public init() {}
    public func ask(_ draft: DraftSnapshot, confirmationID: String, timeoutSeconds: Int) async
        -> ConfirmationDialog.Answer
    {
        await ConfirmationDialog.ask(text: ConfirmationDialog.text(for: draft), timeoutSeconds: timeoutSeconds)
    }

    public func askRuleChange(_ prompt: RuleChangePrompt, timeoutSeconds: Int) async -> ConfirmationDialog.Answer {
        await ConfirmationDialog.ask(text: ConfirmationDialog.text(for: prompt), timeoutSeconds: timeoutSeconds)
    }

    public func askSnooze(_ prompt: SnoozePrompt, timeoutSeconds: Int) async -> ConfirmationDialog.Answer {
        await ConfirmationDialog.ask(text: ConfirmationDialog.text(for: prompt), timeoutSeconds: timeoutSeconds)
    }

    public func askScheduledSend(_ prompt: ScheduledSendPrompt, timeoutSeconds: Int) async
        -> ConfirmationDialog.Answer
    {
        await ConfirmationDialog.ask(text: ConfirmationDialog.text(for: prompt), timeoutSeconds: timeoutSeconds)
    }

    public func askCleanupChange(_ prompt: CleanupPrompt, timeoutSeconds: Int) async -> ConfirmationDialog.Answer {
        await ConfirmationDialog.ask(text: ConfirmationDialog.text(for: prompt), timeoutSeconds: timeoutSeconds)
    }
}

/// Shows a send that waits for confirmation to the user through a `ConfirmationPrompter`; only the user's answer
/// sends. Every other call is forwarded unchanged to the write service.
final class ConfirmingWriteService: MailWriteService {
    private let inner: AppleMailWriteService
    private let registry: SendConfirmationRegistry
    private let timeoutSeconds: Int
    private let prompted = Mutex(Set<String>())
    private let log: @Sendable (String) -> Void
    private let prompter: any ConfirmationPrompter

    init(
        inner: AppleMailWriteService, registry: SendConfirmationRegistry, timeoutSeconds: Int,
        prompter: any ConfirmationPrompter, log: @escaping @Sendable (String) -> Void
    ) {
        self.inner = inner
        self.registry = registry
        self.timeoutSeconds = timeoutSeconds
        self.prompter = prompter
        self.log = log
    }

    func requestSend(draftID: String) async throws(MailServiceError) -> SendStatus {
        let status = try await inner.requestSend(draftID: draftID)
        guard status.state == .pendingConfirmation else { return status }
        let first = prompted.withLock { $0.insert(status.confirmationID).inserted }
        if first {
            Task.detached { [self] in await self.ask(status) }
        }
        return status
    }

    /// Shows the dialog for the exact draft the confirmation covers and acts on the answer.
    private func ask(_ status: SendStatus) async {
        guard let draft = await registry.pendingDraft(confirmationID: status.confirmationID) else { return }
        let answer = await prompter.ask(draft, confirmationID: status.confirmationID, timeoutSeconds: timeoutSeconds)
        do {
            switch answer {
            case .send:
                let result = try await inner.confirmSend(confirmationID: status.confirmationID)
                log("send \(status.confirmationID): \(result.state.rawValue)")
            case .cancel:
                _ = try await registry.decline(confirmationID: status.confirmationID)
                log("send \(status.confirmationID): declined")
            case .noAnswer:
                log("send \(status.confirmationID): no answer; it expires")
            }
        } catch {
            log("send \(status.confirmationID): \(error)")
        }
    }

    // MARK: Forwarded

    func createDraft(_ input: DraftInput) async throws(MailServiceError) -> DraftResult {
        try await inner.createDraft(input)
    }
    func updateDraft(id: String, patch: DraftPatch) async throws(MailServiceError) -> DraftResult {
        try await inner.updateDraft(id: id, patch: patch)
    }
    func createReplyDraft(
        messageID: String, mailboxID: String?, replyAll: Bool, body: String, attachmentPaths: [String],
        signature: String?
    ) async throws(MailServiceError) -> DraftResult {
        try await inner.createReplyDraft(
            messageID: messageID, mailboxID: mailboxID, replyAll: replyAll, body: body,
            attachmentPaths: attachmentPaths,
            signature: signature)
    }
    func createForwardDraft(
        messageID: String, mailboxID: String?, to: [Address], body: String, includeAttachments: Bool,
        signature: String?
    ) async throws(MailServiceError) -> DraftResult {
        try await inner.createForwardDraft(
            messageID: messageID, mailboxID: mailboxID, to: to, body: body, includeAttachments: includeAttachments,
            signature: signature)
    }
    func createRedirectDraft(messageID: String, mailboxID: String?, to: [Address]) async throws(MailServiceError)
        -> DraftResult
    {
        try await inner.createRedirectDraft(messageID: messageID, mailboxID: mailboxID, to: to)
    }
    func discardDraft(id: String) async throws(MailServiceError) -> WriteOutcome {
        try await inner.discardDraft(id: id)
    }
    func moveMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult {
        try await inner.moveMessages(ids: ids, toMailboxID: toMailboxID)
    }
    func copyMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult {
        try await inner.copyMessages(ids: ids, toMailboxID: toMailboxID)
    }
    func setMessageState(ids: [String], change: MessageStateChange) async throws(MailServiceError) -> WriteResult {
        try await inner.setMessageState(ids: ids, change: change)
    }
    func organizeMessages(_ request: OrganizeRequest) async throws(MailServiceError) -> OrganizeReceipt {
        try await inner.organizeMessages(request)
    }
    func pendingOrganize() async throws(MailServiceError) -> [OrganizeReceipt] { try await inner.pendingOrganize() }
    func organizeStatus(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        try await inner.organizeStatus(key: key)
    }
    func resumeOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        try await inner.resumeOrganize(key: key)
    }
    func cancelOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        try await inner.cancelOrganize(key: key)
    }
    func reconcileOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        try await inner.reconcileOrganize(key: key)
    }

    func archiveMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        try await inner.archiveMessages(ids: ids)
    }
    func trashMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        try await inner.trashMessages(ids: ids)
    }
    func planBatch(query: String, actions: [BatchAction]) async throws(MailServiceError) -> BatchPlan {
        try await inner.planBatch(query: query, actions: actions)
    }
    func applyPlan(id: String) async throws(MailServiceError) -> WriteResult {
        try await inner.applyPlan(id: id)
    }
    func createMailbox(accountID: String, path: String) async throws(MailServiceError) -> Mailbox {
        try await inner.createMailbox(accountID: accountID, path: path)
    }
    func renameMailbox(id: String, newPath: String) async throws(MailServiceError) -> Mailbox {
        try await inner.renameMailbox(id: id, newPath: newPath)
    }
    func deleteMailbox(id: String) async throws(MailServiceError) -> WriteOutcome {
        try await inner.deleteMailbox(id: id)
    }
    func sendStatus(confirmationID: String) async throws(MailServiceError) -> SendStatus {
        try await inner.sendStatus(confirmationID: confirmationID)
    }

    // MARK: Rules (decision 0020)

    func listRules() async throws(MailServiceError) -> [MailRule] { try await inner.listRules() }

    /// Opens the change, then asks the user out of band; only their confirmation applies it.
    func requestRuleChange(_ request: RuleChangeRequest) async throws(MailServiceError) -> RuleChangeStatus {
        let status = try await inner.requestRuleChange(request)
        guard status.state == .pendingConfirmation else { return status }
        Task.detached { [self] in await self.askRule(status.confirmationID) }
        return status
    }

    func ruleChangeStatus(confirmationID: String) async throws(MailServiceError) -> RuleChangeStatus {
        try await inner.ruleChangeStatus(confirmationID: confirmationID)
    }

    private func askRule(_ confirmationID: String) async {
        guard let prompt = await inner.ruleChangePrompt(confirmationID: confirmationID) else { return }
        switch await prompter.askRuleChange(prompt, timeoutSeconds: timeoutSeconds) {
        case .send:
            let result = await inner.applyRuleChange(confirmationID: confirmationID)
            log("rule change \(confirmationID): \(result?.state.rawValue ?? "gone")")
        case .cancel:
            await inner.declineRuleChange(confirmationID: confirmationID)
            log("rule change \(confirmationID): declined")
        case .noAnswer:
            log("rule change \(confirmationID): no answer; it expires")
        }
    }

    // MARK: Follow-up and snooze (decision 0022)

    func setFollowUp(_ request: FollowUpRequest) async throws(MailServiceError) -> FollowUp {
        try await inner.setFollowUp(request)
    }
    func listFollowUps() async throws(MailServiceError) -> FollowUpList { try await inner.listFollowUps() }
    func cancelFollowUp(id: String) async throws(MailServiceError) -> WriteOutcome {
        try await inner.cancelFollowUp(id: id)
    }

    /// Opens the snooze, then asks the user out of band; only their confirmation moves anything.
    func requestSnooze(_ request: SnoozeRequest) async throws(MailServiceError) -> SnoozeStatus {
        let status = try await inner.requestSnooze(request)
        guard status.state == .pendingConfirmation else { return status }
        Task.detached { [self] in await self.askSnooze(status.confirmationID) }
        return status
    }

    func snoozeStatus(confirmationID: String) async throws(MailServiceError) -> SnoozeStatus {
        try await inner.snoozeStatus(confirmationID: confirmationID)
    }
    func listSnoozed() async throws(MailServiceError) -> [SnoozedMessage] { try await inner.listSnoozed() }
    func unsnoozeMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        try await inner.unsnoozeMessages(ids: ids)
    }

    private func askSnooze(_ confirmationID: String) async {
        guard let prompt = await inner.snoozePrompt(confirmationID: confirmationID) else { return }
        switch await prompter.askSnooze(prompt, timeoutSeconds: timeoutSeconds) {
        case .send:
            let result = await inner.applySnooze(confirmationID: confirmationID)
            log("snooze \(confirmationID): \(result?.state.rawValue ?? "gone")")
        case .cancel:
            await inner.declineSnooze(confirmationID: confirmationID)
            log("snooze \(confirmationID): declined")
        case .noAnswer:
            log("snooze \(confirmationID): no answer; it expires")
        }
    }

    // MARK: Signatures, templates and scheduled send (decision 0023)

    func listSignatures() async throws(MailServiceError) -> [MailSignature] { try await inner.listSignatures() }
    func listTemplates() async throws(MailServiceError) -> [MailTemplate] { try await inner.listTemplates() }
    func saveTemplate(_ input: TemplateInput) async throws(MailServiceError) -> MailTemplate {
        try await inner.saveTemplate(input)
    }
    func deleteTemplate(name: String) async throws(MailServiceError) -> WriteOutcome {
        try await inner.deleteTemplate(name: name)
    }
    func createDraftFromTemplate(_ request: TemplateDraftRequest) async throws(MailServiceError) -> DraftResult {
        try await inner.createDraftFromTemplate(request)
    }

    /// Opens the scheduled send, then asks the user out of band; only their confirmation schedules it.
    func scheduleSend(draftID: String, at: Date) async throws(MailServiceError) -> ScheduledSend {
        let scheduled = try await inner.scheduleSend(draftID: draftID, at: at)
        guard scheduled.state == .pendingConfirmation else { return scheduled }
        Task.detached { [self] in await self.askScheduledSend(scheduled.id) }
        return scheduled
    }

    func scheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend {
        try await inner.scheduledSend(id: id)
    }
    func listScheduledSends() async throws(MailServiceError) -> [ScheduledSend] {
        try await inner.listScheduledSends()
    }
    func cancelScheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend {
        try await inner.cancelScheduledSend(id: id)
    }

    func triageInbox(_ request: TriageRequest) async throws(MailServiceError) -> TriageResult {
        try await inner.triageInbox(request)
    }

    // MARK: Cleanups (decision 0027)

    func listCleanups() async throws(MailServiceError) -> [Cleanup] { try await inner.listCleanups() }
    func previewCleanup(_ definition: CleanupDefinition) async throws(MailServiceError) -> CleanupPreview {
        try await inner.previewCleanup(definition)
    }

    /// Opens the change, then asks the user out of band; only their confirmation saves anything.
    func requestCleanupChange(_ request: CleanupChangeRequest) async throws(MailServiceError) -> CleanupChangeStatus {
        let status = try await inner.requestCleanupChange(request)
        guard status.state == .pendingConfirmation else { return status }
        Task.detached { [self] in await self.askCleanupChange(status.confirmationID) }
        return status
    }

    func cleanupChangeStatus(confirmationID: String) async throws(MailServiceError) -> CleanupChangeStatus {
        try await inner.cleanupChangeStatus(confirmationID: confirmationID)
    }
    func runCleanup(id: String) async throws(MailServiceError) -> CleanupRun { try await inner.runCleanup(id: id) }
    func reviewCleanups(period: CleanupPeriod, cleanupID: String?) async throws(MailServiceError) -> CleanupReview {
        try await inner.reviewCleanups(period: period, cleanupID: cleanupID)
    }
    func restoreCleanupMessages(runID: String?, messageIDs: [String]) async throws(MailServiceError) -> WriteResult {
        try await inner.restoreCleanupMessages(runID: runID, messageIDs: messageIDs)
    }

    private func askCleanupChange(_ confirmationID: String) async {
        guard let prompt = await inner.cleanupPrompt(confirmationID: confirmationID) else { return }
        switch await prompter.askCleanupChange(prompt, timeoutSeconds: timeoutSeconds) {
        case .send:
            let result = await inner.applyCleanupChange(confirmationID: confirmationID)
            log("cleanup change \(confirmationID): \(result?.state.rawValue ?? "gone")")
        case .cancel:
            await inner.declineCleanupChange(confirmationID: confirmationID)
            log("cleanup change \(confirmationID): declined")
        case .noAnswer:
            log("cleanup change \(confirmationID): no answer; it expires")
        }
    }

    private func askScheduledSend(_ confirmationID: String) async {
        guard let prompt = await inner.scheduledSendPrompt(confirmationID: confirmationID) else { return }
        switch await prompter.askScheduledSend(prompt, timeoutSeconds: timeoutSeconds) {
        case .send:
            let result = await inner.applyScheduledSend(confirmationID: confirmationID)
            log("scheduled send \(confirmationID): \(result?.state.rawValue ?? "gone")")
        case .cancel:
            await inner.declineScheduledSend(confirmationID: confirmationID)
            log("scheduled send \(confirmationID): declined")
        case .noAnswer:
            log("scheduled send \(confirmationID): no answer; it expires")
        }
    }
}
