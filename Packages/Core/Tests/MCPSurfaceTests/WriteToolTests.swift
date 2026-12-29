import Foundation
import MCP
import MailModel
import Testing

@testable import MCPSurface

// MARK: Fake write service

actor FakeWriteService: MailWriteService {
    var failure: MailServiceError?
    var verification = DraftVerification(
        recipientsMatch: true, subjectMatches: true, bodyDigestMatches: true, threadingHeadersMatch: nil,
        attachmentsMatch: true)
    var outcomeStatus: WriteOutcome.Status = .verified
    var outcomeError: MailServiceError?
    private(set) var calls: [String] = []
    private(set) var draftInputs: [DraftInput] = []
    private(set) var patches: [DraftPatch] = []
    private(set) var replyArgs: [(String, String?, Bool, String, [String])] = []
    private(set) var forwardArgs: [(String, String?, [Address], String, Bool)] = []
    private(set) var organizeArgs: [(String, [String], String?)] = []
    private(set) var stateChanges: [MessageStateChange] = []
    private(set) var plannedActions: [BatchAction] = []

    func setFailure(_ error: MailServiceError?) { failure = error }
    func setVerification(_ value: DraftVerification) { verification = value }
    func setOutcome(_ status: WriteOutcome.Status, error: MailServiceError? = nil) {
        outcomeStatus = status
        outcomeError = error
    }

    private func enter(_ name: String) throws(MailServiceError) {
        calls.append(name)
        if let failure { throw failure }
    }

    private func draftResult() -> DraftResult {
        DraftResult(draft: Fixture.summary("msg_d", subject: "Draft"), verification: verification)
    }

    private func writeResult(_ ids: [String]) -> WriteResult {
        WriteResult(
            outcomes: ids.map {
                WriteOutcome(id: $0, status: .verified)
            } + [WriteOutcome(id: "msg_bad", status: .failed, error: .notFound(id: "msg_bad"))])
    }

    func createDraft(_ input: DraftInput) async throws(MailServiceError) -> DraftResult {
        draftInputs.append(input)
        try enter("createDraft")
        return draftResult()
    }

    func updateDraft(id: String, patch: DraftPatch) async throws(MailServiceError) -> DraftResult {
        patches.append(patch)
        try enter("updateDraft")
        return draftResult()
    }

    func createReplyDraft(
        messageID: String, mailboxID: String?, replyAll: Bool, body: String, attachmentPaths: [String],
        signature: String?
    ) async throws(MailServiceError) -> DraftResult {
        replyArgs.append((messageID, mailboxID, replyAll, body, attachmentPaths))
        signatureArgs.append(signature)
        try enter("createReplyDraft")
        return draftResult()
    }

    func createForwardDraft(
        messageID: String, mailboxID: String?, to: [Address], body: String, includeAttachments: Bool,
        signature: String?
    ) async throws(MailServiceError) -> DraftResult {
        forwardArgs.append((messageID, mailboxID, to, body, includeAttachments))
        signatureArgs.append(signature)
        try enter("createForwardDraft")
        return draftResult()
    }

    func createRedirectDraft(messageID: String, mailboxID: String?, to: [Address]) async throws(MailServiceError)
        -> DraftResult
    {
        try enter("createRedirectDraft")
        return draftResult()
    }

    func discardDraft(id: String) async throws(MailServiceError) -> WriteOutcome {
        try enter("discardDraft")
        return WriteOutcome(id: id, status: outcomeStatus, error: outcomeError)
    }

    func moveMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult {
        organizeArgs.append(("move", ids, toMailboxID))
        try enter("moveMessages")
        return writeResult(ids)
    }

    func copyMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult {
        organizeArgs.append(("copy", ids, toMailboxID))
        try enter("copyMessages")
        return writeResult(ids)
    }

    func setMessageState(ids: [String], change: MessageStateChange) async throws(MailServiceError) -> WriteResult {
        organizeArgs.append(("state", ids, nil))
        stateChanges.append(change)
        try enter("setMessageState")
        return writeResult(ids)
    }

    func organizeMessages(_ request: OrganizeRequest) async throws(MailServiceError) -> OrganizeReceipt {
        try enter("organizeMessages")
        organizeArgs.append((request.action.rawValue, request.ids, request.destinationID))
        return journalReceipt(request)
    }
    func pendingOrganize() async throws(MailServiceError) -> [OrganizeReceipt] {
        try enter("pendingOrganize")
        return []
    }
    func organizeStatus(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        try enter("organizeStatus")
        return journalReceipt(OrganizeRequest(key: key, action: .archive, ids: ["msg_1"]))
    }
    func resumeOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        try await organizeStatus(key: key)
    }
    func reconcileOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        try await organizeStatus(key: key)
    }
    func cancelOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        try await organizeStatus(key: key)
    }
    private func journalReceipt(_ request: OrganizeRequest) -> OrganizeReceipt {
        OrganizeReceipt(
            operationID: "00000000-0000-0000-0000-000000000002", action: request.action,
            createdAt: Fixture.date, updatedAt: Fixture.date, accountIDs: ["acc_1"],
            items: request.ids.enumerated().map { ordinal, id in
                OrganizeItemReceipt(
                    ordinal: ordinal, messageID: id, accountID: "acc_1", sourceID: "mbx_1",
                    destinationID: request.destinationID ?? "mbx_2", destinationAccountID: "acc_1", state: .verified)
            })
    }

    func archiveMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        organizeArgs.append(("archive", ids, nil))
        try enter("archiveMessages")
        return writeResult(ids)
    }

    func trashMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        organizeArgs.append(("trash", ids, nil))
        try enter("trashMessages")
        return writeResult(ids)
    }

    func planBatch(query: String, actions: [BatchAction]) async throws(MailServiceError) -> BatchPlan {
        plannedActions = actions
        try enter("planBatch")
        return BatchPlan(
            id: "pln_1", query: query, actions: actions, matchedCount: 7, sample: [Fixture.summary()],
            snapshotDigest: "dg1", expiresAt: Fixture.date)
    }

    func applyPlan(id: String) async throws(MailServiceError) -> WriteResult {
        try enter("applyPlan")
        return writeResult(["msg_1"])
    }

    func createMailbox(accountID: String, path: String) async throws(MailServiceError) -> Mailbox {
        try enter("createMailbox")
        return Mailbox(id: "mbx_9", accountID: accountID, path: path, role: nil, totalCount: 0, unreadCount: 0)
    }

    func renameMailbox(id: String, newPath: String) async throws(MailServiceError) -> Mailbox {
        try enter("renameMailbox")
        return Mailbox(id: id, accountID: "acc_1", path: newPath, role: nil, totalCount: 0, unreadCount: 0)
    }

    func deleteMailbox(id: String) async throws(MailServiceError) -> WriteOutcome {
        try enter("deleteMailbox")
        return WriteOutcome(id: id, status: outcomeStatus, error: outcomeError)
    }

    private func sendStatus(state: SendState, confirmationID: String, draftID: String) -> SendStatus {
        SendStatus(
            confirmationID: confirmationID, draftID: draftID, state: state, draftDigest: "dd1",
            recipients: [Address(name: nil, email: "ann@example.test")], subject: UntrustedText("Hello"),
            updatedAt: Fixture.date,
            error: state == .failed ? .mailUnavailable(reason: "Mail is not running") : nil)
    }

    func requestSend(draftID: String) async throws(MailServiceError) -> SendStatus {
        try enter("requestSend")
        return sendStatus(state: .pendingConfirmation, confirmationID: "cnf_1", draftID: draftID)
    }

    private(set) var statusState: SendState = .sent
    func setStatusState(_ state: SendState) { statusState = state }

    func sendStatus(confirmationID: String) async throws(MailServiceError) -> SendStatus {
        try enter("sendStatus")
        return sendStatus(state: statusState, confirmationID: confirmationID, draftID: "msg_d")
    }

    static let rule = MailRule(
        name: "Invoices", enabled: true, allConditionsMustBeMet: true, stopEvaluatingRules: false,
        conditions: [RuleCondition(type: .from, qualifier: .contains, expression: "billing")],
        actions: RuleActions(
            moveTo: RuleTarget(mailboxID: "mbx_2", accountID: "acc_1", path: ["Receipts"]), markRead: true,
            markFlagged: true, flagColor: 2),
        sendingActions: ["redirect"], digest: String(repeating: "a", count: 64))

    func listRules() async throws(MailServiceError) -> [MailRule] {
        try enter("listRules")
        return [Self.rule]
    }

    func requestRuleChange(_ request: RuleChangeRequest) async throws(MailServiceError) -> RuleChangeStatus {
        try enter("requestRuleChange")
        return RuleChangeStatus(
            confirmationID: "rul_1", state: .pendingConfirmation, kind: request.kind,
            name: request.spec?.name ?? request.name ?? "")
    }

    func ruleChangeStatus(confirmationID: String) async throws(MailServiceError) -> RuleChangeStatus {
        try enter("ruleChangeStatus")
        return RuleChangeStatus(
            confirmationID: confirmationID, state: .applied, kind: .create, name: "Invoices", rule: Self.rule)
    }

    func setFollowUp(_ request: FollowUpRequest) async throws(MailServiceError) -> FollowUp {
        try enter("setFollowUp")
        return Self.followUp
    }

    func listFollowUps() async throws(MailServiceError) -> FollowUpList {
        try enter("listFollowUps")
        return FollowUpList(followUps: [Self.followUp], awaitingReply: [Fixture.summary("msg_waiting")])
    }

    func cancelFollowUp(id: String) async throws(MailServiceError) -> WriteOutcome {
        try enter("cancelFollowUp")
        return WriteOutcome(id: id, status: .verified)
    }

    func requestSnooze(_ request: SnoozeRequest) async throws(MailServiceError) -> SnoozeStatus {
        try enter("requestSnooze")
        return SnoozeStatus(confirmationID: "snz_1", state: .pendingConfirmation, until: request.until)
    }

    func snoozeStatus(confirmationID: String) async throws(MailServiceError) -> SnoozeStatus {
        try enter("snoozeStatus")
        return SnoozeStatus(
            confirmationID: confirmationID, state: .applied, until: Fixture.date,
            outcomes: [WriteOutcome(id: "msg_1", status: .verified)])
    }

    func listSnoozed() async throws(MailServiceError) -> [SnoozedMessage] {
        try enter("listSnoozed")
        return [
            SnoozedMessage(
                messageID: "msg_1", accountID: "acc_1", subject: UntrustedText("Lease"), until: Fixture.date,
                state: .snoozed)
        ]
    }

    func unsnoozeMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        try enter("unsnoozeMessages")
        return WriteResult(outcomes: ids.map { WriteOutcome(id: $0, status: .verified) })
    }

    private(set) var signatureArgs: [String?] = []

    func listSignatures() async throws(MailServiceError) -> [MailSignature] {
        try enter("listSignatures")
        return [MailSignature(name: "Work", text: UntrustedText("Ann Example\nAcme"))]
    }

    func listTemplates() async throws(MailServiceError) -> [MailTemplate] {
        try enter("listTemplates")
        return [Self.template]
    }

    func saveTemplate(_ input: TemplateInput) async throws(MailServiceError) -> MailTemplate {
        try enter("saveTemplate")
        return Self.template
    }

    func deleteTemplate(name: String) async throws(MailServiceError) -> WriteOutcome {
        try enter("deleteTemplate")
        return WriteOutcome(id: name, status: .verified)
    }

    private(set) var templateRequests: [TemplateDraftRequest] = []

    func createDraftFromTemplate(_ request: TemplateDraftRequest) async throws(MailServiceError) -> DraftResult {
        templateRequests.append(request)
        try enter("createDraftFromTemplate")
        return draftResult()
    }

    func scheduleSend(draftID: String, at: Date) async throws(MailServiceError) -> ScheduledSend {
        try enter("scheduleSend")
        return ScheduledSend(id: "sch_1", draftID: draftID, accountID: "acc_1", at: at, state: .pendingConfirmation)
    }

    func scheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend {
        try enter("scheduledSend")
        return ScheduledSend(
            id: id, draftID: "msg_d", accountID: "acc_1", at: Fixture.date, state: .failed,
            error: .policyDenied(reason: "the draft changed after it was scheduled; nothing was sent"))
    }

    func listScheduledSends() async throws(MailServiceError) -> [ScheduledSend] {
        try enter("listScheduledSends")
        return [ScheduledSend(id: "sch_1", draftID: "msg_d", accountID: "acc_1", at: Fixture.date, state: .scheduled)]
    }

    static let cleanup = Cleanup(
        id: "cln_1",
        definition: CleanupDefinition(
            name: "Jobs", query: "from:jobs@example.com", mailboxID: "mbx_in", keep: .period(.day), action: .trash),
        accountID: "acc_1", state: .active, confirmedCount: 3, createdAt: Fixture.date, updatedAt: Fixture.date,
        lastRunAt: Fixture.date, lastRunMoved: 2)

    func listCleanups() async throws(MailServiceError) -> [Cleanup] {
        try enter("listCleanups")
        return [Self.cleanup]
    }

    func previewCleanup(_ definition: CleanupDefinition) async throws(MailServiceError) -> CleanupPreview {
        try enter("previewCleanup")
        return CleanupPreview(
            cutoff: Fixture.date, count: 1, truncated: false,
            samples: [
                CleanupMessage(
                    messageID: "msg_1", from: Address(name: "Jobs", email: "jobs@example.com"),
                    subject: UntrustedText("New roles"), dateReceived: Fixture.date)
            ])
    }

    func requestCleanupChange(_ request: CleanupChangeRequest) async throws(MailServiceError) -> CleanupChangeStatus {
        try enter("requestCleanupChange")
        return CleanupChangeStatus(confirmationID: "clc_1", kind: request.kind, state: .pendingConfirmation)
    }

    func cleanupChangeStatus(confirmationID: String) async throws(MailServiceError) -> CleanupChangeStatus {
        try enter("cleanupChangeStatus")
        return CleanupChangeStatus(
            confirmationID: confirmationID, kind: .create, state: .failed, error: .policyDenied(reason: "changed"))
    }

    func runCleanup(id: String) async throws(MailServiceError) -> CleanupRun {
        try enter("runCleanup")
        return CleanupRun(
            runID: "run_1", cleanupID: id, at: Fixture.date, moved: 1,
            outcomes: [WriteOutcome(id: "msg_1", status: .verified)], skipped: "")
    }

    func reviewCleanups(period: CleanupPeriod, cleanupID: String?) async throws(MailServiceError) -> CleanupReview {
        try enter("reviewCleanups")
        let message = CleanupMessage(
            messageID: "msg_1", from: nil, subject: UntrustedText("New roles"), dateReceived: Fixture.date)
        return CleanupReview(
            period: period, since: Fixture.date, moved: 1, byCleanup: [CleanupCount(key: "Jobs", count: 1)],
            bySender: [CleanupCount(key: "jobs@example.com", count: 1)],
            items: [
                CleanupReviewItem(
                    runID: "run_1", cleanupID: "cln_1", cleanupName: "Jobs", at: Fixture.date, message: message,
                    fromMailboxID: "mbx_in", toMailboxID: "mbx_trash", restored: false)
            ])
    }

    func restoreCleanupMessages(runID: String?, messageIDs: [String]) async throws(MailServiceError) -> WriteResult {
        try enter("restoreCleanupMessages")
        return WriteResult(outcomes: [WriteOutcome(id: "msg_1", status: .verified)])
    }

    func triageInbox(_ request: TriageRequest) async throws(MailServiceError) -> TriageResult {
        try enter("triageInbox")
        var counts = TriageCounts()
        counts.add(.needsReply)
        return TriageResult(
            items: [
                TriageItem(
                    message: Fixture.summary("msg_triage"), bucket: .needsReply,
                    reasons: [.youWroteToSender, .mailCategoryUpdates])
            ], counts: counts, truncated: request.limit == 1)
    }

    func cancelScheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend {
        try enter("cancelScheduledSend")
        return ScheduledSend(id: id, draftID: "msg_d", accountID: "acc_1", at: Fixture.date, state: .cancelled)
    }

    static let template = MailTemplate(
        name: "Intro", subject: "Hello {{first}}", body: "Hi {{first}},", placeholders: ["first"],
        updatedAt: Fixture.date)

    static let followUp = FollowUp(
        id: "fup_1", threadID: "thr_1", messageID: "msg_1", subject: UntrustedText("Lease"), setAt: Fixture.date,
        due: Fixture.date.addingTimeInterval(86_400), note: nil, reminderID: nil, state: .waiting)
}

// MARK: Cases

let ann: Value = .object(["name": "Ann", "email": "ann@example.test"])

let writeToolCases: [ToolCase] = [
    ToolCase(
        name: "create_draft",
        arguments: ["to": [ann], "subject": "Hi", "body": "Text", "attachments": ["/Users/test/Downloads/a.pdf"]],
        carriesMessageContent: true),
    ToolCase(name: "update_draft", arguments: ["draft_id": "msg_d", "subject": "New"], carriesMessageContent: true),
    ToolCase(
        name: "create_reply_draft", arguments: ["message_id": "msg_1", "reply_all": true, "body": "Thanks"],
        carriesMessageContent: true),
    ToolCase(
        name: "create_forward_draft", arguments: ["message_id": "msg_1", "to": [ann], "body": "FYI"],
        carriesMessageContent: true),
    ToolCase(
        name: "create_redirect_draft", arguments: ["message_id": "msg_1", "to": [ann]], carriesMessageContent: true),
    ToolCase(name: "discard_draft", arguments: ["draft_id": "msg_d"], carriesMessageContent: false),
    ToolCase(
        name: "move_messages",
        arguments: [
            "operation_key": "00000000-0000-0000-0000-000000000001", "ids": ["msg_1", "msg_2"],
            "to_mailbox_id": "mbx_2",
        ],
        carriesMessageContent: false),
    ToolCase(
        name: "copy_messages", arguments: ["ids": ["msg_1"], "to_mailbox_id": "mbx_2"], carriesMessageContent: false),
    ToolCase(
        name: "set_message_state", arguments: ["ids": ["msg_1"], "read": true, "flag_color": 3],
        carriesMessageContent: false),
    ToolCase(
        name: "archive_messages",
        arguments: ["operation_key": "00000000-0000-0000-0000-000000000001", "ids": ["msg_1"]],
        carriesMessageContent: false),
    ToolCase(
        name: "trash_messages", arguments: ["operation_key": "00000000-0000-0000-0000-000000000001", "ids": ["msg_1"]],
        carriesMessageContent: false),
    ToolCase(name: "list_pending_organize_operations", arguments: [:], carriesMessageContent: false),
    ToolCase(
        name: "get_organize_operation", arguments: ["operation_key": "00000000-0000-0000-0000-000000000001"],
        carriesMessageContent: false),
    ToolCase(
        name: "resume_organize_operation", arguments: ["operation_key": "00000000-0000-0000-0000-000000000001"],
        carriesMessageContent: false),
    ToolCase(
        name: "reconcile_organize_operation", arguments: ["operation_key": "00000000-0000-0000-0000-000000000001"],
        carriesMessageContent: false),
    ToolCase(
        name: "cancel_organize_operation", arguments: ["operation_key": "00000000-0000-0000-0000-000000000001"],
        carriesMessageContent: false),
    ToolCase(
        name: "plan_batch",
        arguments: [
            "query": "from:ann",
            "actions": [
                ["type": "move", "to_mailbox_id": "mbx_2"], ["type": "set_state", "read": true],
                ["type": "archive"],
            ],
        ], carriesMessageContent: true),
    ToolCase(name: "apply_plan", arguments: ["plan_id": "pln_1"], carriesMessageContent: false),
    ToolCase(name: "request_send", arguments: ["draft_id": "msg_d"], carriesMessageContent: true),
    ToolCase(name: "get_send_status", arguments: ["confirmation_id": "cnf_1"], carriesMessageContent: true),
    ToolCase(name: "list_rules", arguments: [:], carriesMessageContent: true),
    ToolCase(name: "create_rule", arguments: ["rule": ruleArgument], carriesMessageContent: false),
    ToolCase(
        name: "update_rule", arguments: ["name": "Invoices", "rule_digest": "aaaa", "rule": ruleArgument],
        carriesMessageContent: false),
    ToolCase(
        name: "delete_rule", arguments: ["name": "Invoices", "rule_digest": "aaaa"], carriesMessageContent: false),
    ToolCase(name: "get_rule_change_status", arguments: ["confirmation_id": "rul_1"], carriesMessageContent: true),
    ToolCase(
        name: "set_follow_up", arguments: ["thread_id": "thr_1", "due": "2027-01-15T09:00:00Z", "remind": true],
        carriesMessageContent: true),
    ToolCase(name: "list_follow_ups", arguments: [:], carriesMessageContent: true),
    ToolCase(name: "cancel_follow_up", arguments: ["id": "fup_1"], carriesMessageContent: false),
    ToolCase(
        name: "snooze_messages", arguments: ["ids": ["msg_1"], "until": "2027-01-15T09:00:00+01:00"],
        carriesMessageContent: false),
    ToolCase(name: "get_snooze_status", arguments: ["confirmation_id": "snz_1"], carriesMessageContent: false),
    ToolCase(name: "list_snoozed", arguments: [:], carriesMessageContent: true),
    ToolCase(name: "unsnooze_messages", arguments: ["ids": ["msg_1"]], carriesMessageContent: false),
    ToolCase(name: "list_signatures", arguments: [:], carriesMessageContent: true),
    ToolCase(name: "list_templates", arguments: [:], carriesMessageContent: true),
    ToolCase(
        name: "save_template", arguments: ["name": "Intro", "subject": "Hello {{first}}", "body": "Hi {{first}},"],
        carriesMessageContent: false),
    ToolCase(name: "delete_template", arguments: ["name": "Intro"], carriesMessageContent: false),
    ToolCase(
        name: "create_draft_from_template",
        arguments: [
            "name": "Intro", "values": ["first": "Ann"], "to": [["email": "ann@example.com"]], "signature": "Work",
        ],
        carriesMessageContent: true),
    ToolCase(
        name: "schedule_send", arguments: ["draft_id": "msg_d", "at": "2027-01-15T09:00:00Z"],
        carriesMessageContent: false),
    ToolCase(name: "get_scheduled_send", arguments: ["id": "sch_1"], carriesMessageContent: false),
    ToolCase(name: "list_scheduled_sends", arguments: [:], carriesMessageContent: false),
    ToolCase(name: "cancel_scheduled_send", arguments: ["id": "sch_1"], carriesMessageContent: false),
    ToolCase(name: "triage_inbox", arguments: ["days": 3, "include_read": true], carriesMessageContent: true),
    ToolCase(name: "list_cleanups", arguments: [:], carriesMessageContent: false),
    ToolCase(
        name: "preview_cleanup", arguments: ["query": "from:jobs@example.com", "mailbox_id": "mbx_in", "keep": "day"],
        carriesMessageContent: true),
    ToolCase(
        name: "create_cleanup",
        arguments: [
            "name": "Jobs", "query": "from:jobs@example.com", "mailbox_id": "mbx_in", "keep": "week", "action": "trash",
        ], carriesMessageContent: false),
    ToolCase(
        name: "update_cleanup",
        arguments: [
            "cleanup_id": "cln_1", "name": "Jobs", "query": "from:jobs@example.com", "mailbox_id": "mbx_in",
            "keep": "3", "action": "archive",
        ], carriesMessageContent: false),
    ToolCase(name: "delete_cleanup", arguments: ["cleanup_id": "cln_1"], carriesMessageContent: false),
    ToolCase(name: "get_cleanup_change_status", arguments: ["confirmation_id": "clc_1"], carriesMessageContent: false),
    ToolCase(name: "run_cleanup", arguments: ["cleanup_id": "cln_1"], carriesMessageContent: false),
    ToolCase(name: "review_cleanups", arguments: ["period": "month"], carriesMessageContent: true),
    ToolCase(name: "restore_cleanup_messages", arguments: ["run_id": "run_1"], carriesMessageContent: false),
]

let ruleArgument: Value = .object([
    "name": "Invoices",
    "conditions": [["type": "from", "qualifier": "contains", "expression": "billing"]],
    "actions": ["move_to_mailbox_id": "mbx_2", "mark_read": true, "mark_flagged": true, "flag_color": 2],
])

let mailboxToolCases: [ToolCase] = [
    ToolCase(
        name: "create_mailbox", arguments: ["account_id": "acc_1", "path": "Projects/2026"],
        carriesMessageContent: false),
    ToolCase(
        name: "rename_mailbox", arguments: ["mailbox_id": "mbx_9", "new_path": "Projects/2027"],
        carriesMessageContent: false),
    ToolCase(name: "delete_mailbox", arguments: ["mailbox_id": "mbx_9"], carriesMessageContent: false),
]

struct Hints: Sendable, Equatable {
    var destructive: Bool
    var idempotent: Bool
    var openWorld: Bool
}

/// readOnlyHint false on all except get_send_status, which only reads (PRD §5); destructive for trash_messages, discard_draft,
/// delete_mailbox, apply_plan, request_send; idempotent only set_message_state and get_send_status; openWorld
/// only request_send.
let expectedHints: [String: Hints] = {
    var table: [String: Hints] = [:]
    for name in (writeToolCases + mailboxToolCases).map(\.name) {
        table[name] = Hints(
            destructive: [
                "trash_messages", "discard_draft", "delete_mailbox", "apply_plan", "request_send", "create_rule",
                "update_rule", "delete_rule", "delete_template", "schedule_send", "create_cleanup", "update_cleanup",
                "delete_cleanup", "run_cleanup",
            ].contains(name),
            idempotent: [
                "move_messages", "archive_messages", "trash_messages", "get_organize_operation",
                "list_pending_organize_operations",
                "resume_organize_operation",
                "reconcile_organize_operation", "cancel_organize_operation",
                "set_message_state", "get_send_status", "list_rules", "get_rule_change_status", "list_follow_ups",
                "get_snooze_status", "list_snoozed", "list_signatures", "list_templates", "save_template",
                "get_scheduled_send", "list_scheduled_sends", "triage_inbox", "list_cleanups", "preview_cleanup",
                "get_cleanup_change_status", "review_cleanups",
            ].contains(name),
            openWorld: ["request_send", "schedule_send"].contains(name))
    }
    return table
}()

@Suite("Write tools")
struct WriteToolTests {
    let allCases = writeToolCases + mailboxToolCases

    @Test func readOnlyBuildRegistersNoWriteTool() async throws {
        try await Harness.run { h in
            let names = try await h.tools().map(\.name)
            #expect(names == toolCases.map(\.name))
            let result = try? await h.call("create_draft", [:])
            #expect(result == nil)
        }
        // Mailbox option without a write service changes nothing.
        try await Harness.run(mailboxManagement: true) { h in
            let names = try await h.tools().map(\.name)
            #expect(names == toolCases.map(\.name))
        }
    }

    @Test func writeBuildListsReadThenWriteThenSendTools() async throws {
        try await Harness.run(writeService: FakeWriteService(), mailboxManagement: false) { h in
            let names = try await h.tools().map(\.name)
            #expect(names == (toolCases + writeToolCases).map(\.name))
            #expect(h.connection.instructions?.contains("confirmation") == true)
        }
    }

    @Test func mailboxToolsAreOnByDefault() async throws {
        try await Harness.run(writeService: FakeWriteService()) { h in
            let names = try await h.tools().map(\.name)
            #expect(names == (toolCases + writeToolCases + mailboxToolCases).map(\.name))
        }
    }

    @Test func annotationTable() async throws {
        try await Harness.run(writeService: FakeWriteService(), mailboxManagement: true) { h in
            let tools = try await h.tools().filter { expectedHints[$0.name] != nil }
            #expect(tools.count == expectedHints.count)
            for tool in tools {
                let expected = try #require(expectedHints[tool.name])
                #expect(
                    tool.annotations.readOnlyHint
                        == [
                            "get_organize_operation", "list_pending_organize_operations", "get_send_status",
                            "list_rules", "get_rule_change_status",
                            "list_follow_ups",
                            "get_snooze_status", "list_snoozed", "list_signatures", "list_templates",
                            "get_scheduled_send", "list_scheduled_sends", "triage_inbox", "list_cleanups",
                            "preview_cleanup", "get_cleanup_change_status", "review_cleanups",
                        ].contains(tool.name),
                    "\(tool.name)")
                #expect(tool.annotations.destructiveHint == expected.destructive, "\(tool.name)")
                #expect(tool.annotations.idempotentHint == expected.idempotent, "\(tool.name)")
                #expect(tool.annotations.openWorldHint == expected.openWorld, "\(tool.name)")
                #expect(tool.outputSchema != nil)
                #expect(tool.inputSchema.objectValue?["additionalProperties"] == .bool(false), "\(tool.name)")
                #expect(SchemaValidator.unsupportedKeywords(in: tool.inputSchema).isEmpty, "\(tool.name)")
                #expect(SchemaValidator.unsupportedKeywords(in: tool.outputSchema ?? .null).isEmpty, "\(tool.name)")
            }
        }
    }

    @Test(arguments: writeToolCases + mailboxToolCases)
    func structuredContentValidatesAgainstOutputSchema(_ testCase: ToolCase) async throws {
        try await Harness.run(writeService: FakeWriteService(), mailboxManagement: true) { h in
            let tool = try #require(try await h.tools().first { $0.name == testCase.name })
            let schema = try #require(tool.outputSchema)
            let result = try await h.call(testCase.name, testCase.arguments)
            #expect(result.isError != true, "\(result.firstText ?? "")")
            let structured = try #require(result.structuredContent)
            #expect(throws: Never.self) { try SchemaValidator.validate(structured, against: schema) }
            #expect(undeclaredKeys(structured, schema).isEmpty, "\(undeclaredKeys(structured, schema))")
            let reparsed = try JSONDecoder().decode(Value.self, from: Data(try #require(result.firstText).utf8))
            #expect(reparsed == structured)
            #expect(
                result.firstTextMeta?["untrusted_content"] == (testCase.carriesMessageContent ? .bool(true) : nil))
        }
    }

    @Test func requestSendReturnsPendingConfirmationNotSent() async throws {
        let fake = FakeWriteService()
        try await Harness.run(writeService: fake) { h in
            let sent = try #require(
                try await h.call("request_send", ["draft_id": "msg_d"]).structuredContent?.objectValue)
            #expect(sent["state"] == "pending_confirmation")
            #expect(sent["confirmation_id"] == "cnf_1")
            #expect(sent["subject"]?.objectValue?["untrusted_content"] == .bool(true))
            await fake.setStatusState(.failed)
            let failed = try #require(
                try await h.call("get_send_status", ["confirmation_id": "cnf_1"]).structuredContent?.objectValue)
            #expect(failed["state"] == "failed")
            #expect(failed["error"]?.objectValue?["code"] == "mail_unavailable")
        }
        #expect(await fake.calls == ["requestSend", "sendStatus"])
    }

    @Test func draftVerificationMismatchIsVerificationFailedNeverSuccess() async throws {
        let fake = FakeWriteService()
        await fake.setVerification(
            DraftVerification(
                recipientsMatch: true, subjectMatches: false, bodyDigestMatches: true, threadingHeadersMatch: false,
                attachmentsMatch: true))
        try await Harness.run(writeService: fake) { h in
            for testCase in writeToolCases.prefix(5) {
                let result = try await h.call(testCase.name, testCase.arguments)
                #expect(result.isError == true, "\(testCase.name)")
                #expect(result.errorCode == "verification_failed", "\(testCase.name)")
                #expect(result.structuredContent == nil)
                #expect(result.errorDetails?["id"] == "msg_d")
                #expect(result.errorDetails?["reason"]?.stringValue?.contains("subject, threading headers") == true)
            }
        }
    }

    @Test func singleTargetOutcomes() async throws {
        let fake = FakeWriteService()
        try await Harness.run(writeService: fake, mailboxManagement: true) { h in
            await fake.setOutcome(.unverified)
            for (name, args) in [("discard_draft", ["draft_id": "x"]), ("delete_mailbox", ["mailbox_id": "x"])] {
                let result = try await h.call(name, args.mapValues { .string($0) })
                #expect(result.errorCode == "verification_failed", "\(name)")
                #expect(result.errorDetails?["id"] == "x")
            }
            await fake.setOutcome(.failed, error: .policyDenied(reason: "mailbox is not empty"))
            let denied = try await h.call("delete_mailbox", ["mailbox_id": "x"])
            #expect(denied.errorCode == "policy_denied")
            await fake.setOutcome(.unchanged)
            let unchanged = try await h.call("discard_draft", ["draft_id": "x"])
            #expect(unchanged.structuredContent?.objectValue?["status"] == "unchanged")
        }
    }

    @Test func organizeResultsKeepPerMessageOutcomes() async throws {
        try await Harness.run(writeService: FakeWriteService()) { h in
            let result = try #require(
                try await h.call("copy_messages", ["ids": ["msg_1"], "to_mailbox_id": "mbx_2"]).structuredContent?
                    .objectValue)
            let outcomes = try #require(result["outcomes"]?.arrayValue)
            #expect(outcomes.count == 2)
            let bad = try #require(outcomes[1].objectValue)
            #expect(bad["status"] == "failed")
            #expect(bad["error"]?.objectValue?["code"] == "not_found")
        }
    }

    @Test func argumentsReachTheService() async throws {
        let fake = FakeWriteService()
        try await Harness.run(writeService: fake) { h in
            _ = try await h.call(
                "create_draft",
                [
                    "account_id": "acc_1", "from": "me@example.test", "to": [ann], "cc": [], "subject": "S",
                    "body": "B",
                ])
            _ = try await h.call("update_draft", ["draft_id": "d", "cc": [ann], "body": "B2"])
            _ = try await h.call(
                "create_reply_draft",
                ["message_id": "m", "mailbox_id": "mbx_1", "reply_all": false, "body": "R", "attachments": ["/a"]])
            _ = try await h.call("create_forward_draft", ["message_id": "m", "to": [ann], "body": "F"])
            _ = try await h.call(
                "create_forward_draft",
                ["message_id": "m", "to": [ann], "body": "F", "include_attachments": false])
            _ = try await h.call(
                "set_message_state", ["ids": ["a", "b"], "flagged": true, "flag_color": 6, "junk": false])
            _ = try await h.call(
                "move_messages",
                ["operation_key": "00000000-0000-0000-0000-000000000001", "ids": ["a"], "to_mailbox_id": "mbx_2"])
        }
        let drafts = await fake.draftInputs
        #expect(drafts[0].accountID == "acc_1" && drafts[0].from == "me@example.test")
        #expect(drafts[0].to == [Address(name: "Ann", email: "ann@example.test")] && drafts[0].cc.isEmpty)
        #expect(drafts[0].bcc.isEmpty && drafts[0].attachmentPaths.isEmpty)
        let patch = try #require(await fake.patches.first)
        #expect(patch.to == nil && patch.cc?.count == 1 && patch.body == "B2" && patch.subject == nil)
        let reply = try #require(await fake.replyArgs.first)
        #expect(reply.0 == "m" && reply.1 == "mbx_1" && reply.2 == false && reply.3 == "R" && reply.4 == ["/a"])
        let forwards = await fake.forwardArgs
        #expect(forwards[0].4 == true && forwards[1].4 == false)
        #expect(
            await fake.stateChanges == [MessageStateChange(read: nil, flagged: true, flagColor: 6, junk: false)])
        let organize = await fake.organizeArgs
        #expect(organize[0].1 == ["a", "b"] && organize[1].2 == "mbx_2")
    }

    @Test func planActionsParseAndRoundTripWithTypeDiscriminator() async throws {
        let fake = FakeWriteService()
        try await Harness.run(writeService: fake) { h in
            let result = try #require(
                try await h.call(
                    "plan_batch",
                    [
                        "query": "x",
                        "actions": [
                            ["type": "copy", "to_mailbox_id": "mbx_2"],
                            ["type": "set_state", "flagged": true, "flag_color": 2], ["type": "trash"],
                        ],
                    ]
                ).structuredContent?.objectValue)
            #expect(
                result["actions"]
                    == [
                        ["type": "copy", "to_mailbox_id": "mbx_2"],
                        ["type": "set_state", "flagged": true, "flag_color": 2], ["type": "trash"],
                    ])
            #expect(result["matched_count"] == 7)
            #expect(result["snapshot_digest"] == "dg1")
            #expect(result["expires_at"]?.stringValue?.hasSuffix("Z") == true)
        }
        #expect(
            await fake.plannedActions == [
                .copy(toMailboxID: "mbx_2"), .setState(MessageStateChange(flagged: true, flagColor: 2)), .trash,
            ])
    }

    @Test func applyPlanStaleMapsToPlanStale() async throws {
        let fake = FakeWriteService()
        await fake.setFailure(.planStale(planID: "pln_1"))
        try await Harness.run(writeService: fake) { h in
            let result = try await h.call("apply_plan", ["plan_id": "pln_1"])
            #expect(result.errorCode == "plan_stale")
        }
    }

    @Test func everyServiceErrorMapsOnEveryWriteTool() async throws {
        for sample in ErrorSamples.all {
            let fake = FakeWriteService()
            await fake.setFailure(sample.error)
            try await Harness.run(writeService: fake, mailboxManagement: true) { h in
                for testCase in writeToolCases + mailboxToolCases {
                    let result = try await h.call(testCase.name, testCase.arguments)
                    #expect(result.errorCode == sample.code, "\(testCase.name)")
                    #expect(result.structuredContent == nil)
                }
            }
        }
    }

    struct Bad: Sendable, CustomTestStringConvertible {
        var tool: String
        var arguments: [String: Value]
        var field: String
        var testDescription: String { "\(tool) \(field)" }
    }

    static let ids51: Value = .array((0..<51).map { .string("m\($0)") })
    static let bad: [Bad] = [
        Bad(tool: "archive_messages", arguments: ["ids": ["msg_1"]], field: "operation_key"),
        // Limits and shapes
        Bad(
            tool: "move_messages",
            arguments: ["operation_key": "00000000-0000-0000-0000-000000000001", "ids": ids51, "to_mailbox_id": "b"],
            field: "ids"),
        Bad(
            tool: "trash_messages", arguments: ["operation_key": "00000000-0000-0000-0000-000000000001", "ids": ids51],
            field: "ids"),
        Bad(
            tool: "archive_messages", arguments: ["operation_key": "00000000-0000-0000-0000-000000000001", "ids": []],
            field: "ids"),
        Bad(tool: "copy_messages", arguments: ["ids": ["a"]], field: "to_mailbox_id"),
        Bad(tool: "set_message_state", arguments: ["ids": ["a"], "flag_color": 7], field: "flag_color"),
        Bad(tool: "set_message_state", arguments: ["ids": ["a"], "flag_color": -1], field: "flag_color"),
        Bad(tool: "set_message_state", arguments: ["ids": ["a"], "read": "yes"], field: "read"),
        Bad(tool: "set_message_state", arguments: ["ids": ["a"]], field: "arguments"),
        Bad(
            tool: "set_message_state", arguments: ["ids": ["a"], "flagged": false, "flag_color": 1],
            field: "flag_color"),
        Bad(tool: "create_draft", arguments: ["subject": "s", "body": "b"], field: "to"),
        Bad(tool: "create_draft", arguments: ["to": [["name": "x"]], "subject": "s", "body": "b"], field: "email"),
        Bad(
            tool: "create_draft", arguments: ["to": [["email": "no-at-sign"]], "subject": "s", "body": "b"],
            field: "to[0].email"),
        Bad(
            tool: "create_draft",
            arguments: ["to": [["email": "a@b.test\nBcc: x@y.test"]], "subject": "s", "body": "b"],
            field: "to[0]"),
        Bad(
            tool: "create_draft", arguments: ["to": [ann], "subject": "s", "body": "b", "send": true], field: "send"),
        Bad(tool: "update_draft", arguments: ["draft_id": "d"], field: "arguments"),
        Bad(tool: "create_reply_draft", arguments: ["message_id": "m", "body": "b"], field: "reply_all"),
        Bad(tool: "create_forward_draft", arguments: ["message_id": "m", "to": [], "body": "b"], field: "to"),
        Bad(tool: "create_redirect_draft", arguments: ["message_id": "m", "to": []], field: "to"),
        Bad(tool: "request_send", arguments: [:], field: "draft_id"),
        Bad(tool: "request_send", arguments: ["draft_id": ""], field: "draft_id"),
        Bad(tool: "get_send_status", arguments: ["confirmation_id": 3], field: "confirmation_id"),
        // plan_batch discriminator and per-type fields
        Bad(tool: "plan_batch", arguments: ["query": "q", "actions": []], field: "actions"),
        Bad(tool: "plan_batch", arguments: ["query": "q", "actions": [["type": "delete"]]], field: "actions[0].type"),
        Bad(tool: "plan_batch", arguments: ["query": "q", "actions": [[:]]], field: "actions[0].type"),
        Bad(tool: "plan_batch", arguments: ["query": "q", "actions": [["type": "move"]]], field: "to_mailbox_id"),
        Bad(
            tool: "plan_batch",
            arguments: ["query": "q", "actions": [["type": "archive", "to_mailbox_id": "b"]]], field: "actions[0]"),
        Bad(
            tool: "plan_batch", arguments: ["query": "q", "actions": [["type": "set_state"]]], field: "actions[0]"),
        Bad(
            tool: "plan_batch",
            arguments: ["query": "q", "actions": [["type": "set_state", "read": true, "to_mailbox_id": "b"]]],
            field: "to_mailbox_id"),
        Bad(
            tool: "plan_batch",
            arguments: ["query": "q", "actions": [["type": "move", "to_mailbox_id": "b", "read": true]]],
            field: "actions[0]"),
        Bad(
            tool: "plan_batch", arguments: ["query": "q", "actions": [["type": "trash", "extra": 1]]],
            field: "extra"),
        Bad(tool: "create_mailbox", arguments: ["account_id": "a", "path": ""], field: "path"),
        Bad(tool: "delete_mailbox", arguments: [:], field: "mailbox_id"),
        // Size limits (security review 2026-11-17).
        Bad(
            tool: "create_draft",
            arguments: ["to": [ann], "subject": .string(String(repeating: "s", count: 999)), "body": "b"],
            field: "subject"),
        Bad(
            tool: "create_draft",
            arguments: ["to": [ann], "subject": "s", "body": .string(String(repeating: "b", count: 1_048_577))],
            field: "body"),
        Bad(
            tool: "update_draft",
            arguments: ["draft_id": "d", "body": .string(String(repeating: "b", count: 1_048_577))], field: "body"),
        Bad(
            tool: "create_reply_draft",
            arguments: [
                "message_id": "m", "reply_all": false, "body": .string(String(repeating: "b", count: 1_048_577)),
            ], field: "body"),
        Bad(
            tool: "create_draft",
            arguments: ["to": .array(Array(repeating: ann, count: 101)), "subject": "s", "body": "b"], field: "to"),
        Bad(
            tool: "create_draft",
            arguments: [
                "to": [ann], "cc": .array(Array(repeating: ann, count: 101)), "subject": "s", "body": "b",
            ], field: "cc"),
        Bad(
            tool: "create_forward_draft",
            arguments: ["message_id": "m", "to": .array(Array(repeating: ann, count: 101)), "body": "b"],
            field: "to"),
    ]

    @Test(arguments: bad)
    func rejectedBeforeReachingTheService(_ bad: Bad) async throws {
        let fake = FakeWriteService()
        try await Harness.run(writeService: fake, mailboxManagement: true) { h in
            let result = try await h.call(bad.tool, bad.arguments)
            #expect(result.isError == true)
            #expect(result.errorCode == "invalid_argument", "\(result.firstText ?? "")")
            #expect(result.structuredContent == nil)
            let field = result.errorDetails?["field"]?.stringValue ?? ""
            #expect(field.contains(bad.field), "field was \(field)")
        }
        #expect(await fake.calls.isEmpty)
    }

    @Test func fiftyIDsAreAccepted() async throws {
        let fake = FakeWriteService()
        try await Harness.run(writeService: fake) { h in
            let ids: Value = .array((0..<50).map { .string("m\($0)") })
            let result = try await h.call(
                "move_messages",
                ["operation_key": "00000000-0000-0000-0000-000000000001", "ids": ids, "to_mailbox_id": "b"])
            #expect(result.isError != true)
        }
    }

    @Test func limitsAreAcceptedAtTheBoundary() async throws {
        let fake = FakeWriteService()
        try await Harness.run(writeService: fake) { h in
            let result = try await h.call(
                "create_draft",
                [
                    "to": .array(Array(repeating: ann, count: 100)),
                    "subject": .string(String(repeating: "s", count: 998)),
                    "body": .string(String(repeating: "b", count: 1_048_576)),
                ])
            #expect(result.isError != true, "\(result.firstText ?? "")")
        }
    }
}
