import Foundation
import MailModel
import Synchronization
import Testing

@testable import XPCProtocol

// MARK: Fixtures

private let addressAnn = Address(name: "Ann", email: "ann@example.com")

private func outcome(_ id: String) -> WriteOutcome { WriteOutcome(id: id, status: .verified) }

private func writeResult(_ ids: [String]) -> WriteResult { WriteResult(outcomes: ids.map(outcome)) }

private let verification = DraftVerification(
    recipientsMatch: true, subjectMatches: true, bodyDigestMatches: true, threadingHeadersMatch: nil,
    attachmentsMatch: true)

private func draftResult(_ id: String) -> DraftResult { DraftResult(draft: summary(id), verification: verification) }

private func mailbox(_ path: String) -> Mailbox {
    Mailbox(id: "mbx_new", accountID: "acc_1", path: path, role: nil, totalCount: 0, unreadCount: 0)
}

private func fixtureSend(_ state: SendState) -> SendStatus {
    SendStatus(
        confirmationID: "cnf_1", draftID: "d1", state: state, draftDigest: "dg", recipients: [addressAnn],
        subject: UntrustedText("Hi"), updatedAt: fixtureDate)
}

private let samplePlan = BatchPlan(
    id: "plan_1", query: "from:ann",
    actions: [
        .move(toMailboxID: "m"), .copy(toMailboxID: "n"), .setState(MessageStateChange(read: true)), .archive, .trash,
    ],
    matchedCount: 2, sample: [summary("a")], snapshotDigest: "sd", expiresAt: fixtureDate)

/// Deterministic fake. Every call is recorded as "name|args"; the id "hang" blocks until cancelled.
final class FakeWriteService: MailWriteService, Sendable {
    let log = Mutex<[String]>([])
    private let hangStarted = Mutex(0)
    private let hangCancelled = Mutex(0)
    var started: Int { hangStarted.withLock { $0 } }
    var cancelled: Int { hangCancelled.withLock { $0 } }

    private func note(_ entry: String) { log.withLock { $0.append(entry) } }

    private func hang() async throws(MailServiceError) {
        hangStarted.withLock { $0 += 1 }
        do { try await Task.sleep(for: .seconds(120)) } catch {
            hangCancelled.withLock { $0 += 1 }
            throw .cancelled
        }
        throw .internalError(reason: "hang was not cancelled")
    }

    func createDraft(_ input: DraftInput) async throws(MailServiceError) -> DraftResult {
        note(
            "create_draft|\(input.accountID ?? "-")|\(input.subject)|\(input.body)|\(input.to.count)|\(input.attachmentPaths)"
        )
        if input.subject == "hang" { try await hang() }
        return draftResult("d1")
    }

    func updateDraft(id: String, patch: DraftPatch) async throws(MailServiceError) -> DraftResult {
        note("update_draft|\(id)|\(patch.subject ?? "-")|\(patch.to?.count ?? -1)")
        if id == "missing" { throw .notFound(id: id) }
        return draftResult(id)
    }

    func createReplyDraft(
        messageID: String, mailboxID: String?, replyAll: Bool, body: String, attachmentPaths: [String],
        signature: String?
    ) async throws(MailServiceError) -> DraftResult {
        note(
            "create_reply_draft|\(messageID)|\(mailboxID ?? "-")|\(replyAll)|\(body)|\(attachmentPaths)|\(signature ?? "-")"
        )
        return draftResult("r1")
    }

    func createForwardDraft(
        messageID: String, mailboxID: String?, to: [Address], body: String, includeAttachments: Bool,
        signature: String?
    ) async throws(MailServiceError) -> DraftResult {
        note(
            "create_forward_draft|\(messageID)|\(mailboxID ?? "-")|\(to.count)|\(body)|\(includeAttachments)|\(signature ?? "-")"
        )
        return draftResult("f1")
    }

    func createRedirectDraft(messageID: String, mailboxID: String?, to: [Address]) async throws(MailServiceError)
        -> DraftResult
    {
        note("create_redirect_draft|\(messageID)|\(mailboxID ?? "-")|\(to.count)")
        return draftResult("rd1")
    }

    func discardDraft(id: String) async throws(MailServiceError) -> WriteOutcome {
        note("discard_draft|\(id)")
        return outcome(id)
    }

    func moveMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult {
        note("move_messages|\(ids)|\(toMailboxID)")
        if ids.first == "hang" { try await hang() }
        return writeResult(ids)
    }

    func copyMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult {
        note("copy_messages|\(ids)|\(toMailboxID)")
        return writeResult(ids)
    }

    func setMessageState(ids: [String], change: MessageStateChange) async throws(MailServiceError) -> WriteResult {
        note("set_message_state|\(ids)|\(change.read.map(String.init(describing:)) ?? "-")|\(change.flagColor ?? -1)")
        return writeResult(ids)
    }

    func archiveMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        note("archive_messages|\(ids)")
        return writeResult(ids)
    }

    func trashMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        note("trash_messages|\(ids)")
        return writeResult(ids)
    }

    func planBatch(query: String, actions: [BatchAction]) async throws(MailServiceError) -> BatchPlan {
        note("plan_batch|\(query)|\(actions.count)")
        return samplePlan
    }

    func applyPlan(id: String) async throws(MailServiceError) -> WriteResult {
        note("apply_plan|\(id)")
        if id == "stale" { throw .planStale(planID: id) }
        return writeResult(["a", "b"])
    }

    func createMailbox(accountID: String, path: String) async throws(MailServiceError) -> Mailbox {
        note("create_mailbox|\(accountID)|\(path)")
        return mailbox(path)
    }

    func renameMailbox(id: String, newPath: String) async throws(MailServiceError) -> Mailbox {
        note("rename_mailbox|\(id)|\(newPath)")
        return mailbox(newPath)
    }

    func deleteMailbox(id: String) async throws(MailServiceError) -> WriteOutcome {
        note("delete_mailbox|\(id)")
        if id == "full" { throw .policyDenied(reason: "mailbox not empty") }
        return outcome(id)
    }

    func requestSend(draftID: String) async throws(MailServiceError) -> SendStatus {
        note("request_send|\(draftID)")
        return fixtureSend(.pendingConfirmation)
    }

    func sendStatus(confirmationID: String) async throws(MailServiceError) -> SendStatus {
        note("get_send_status|\(confirmationID)")
        return fixtureSend(.sent)
    }

    func listRules() async throws(MailServiceError) -> [MailRule] {
        note("list_rules")
        return []
    }

    func requestRuleChange(_ request: RuleChangeRequest) async throws(MailServiceError) -> RuleChangeStatus {
        note("request_rule_change|\(request.kind.rawValue)")
        return RuleChangeStatus(confirmationID: "rul_1", state: .pendingConfirmation, kind: request.kind, name: "R")
    }

    func ruleChangeStatus(confirmationID: String) async throws(MailServiceError) -> RuleChangeStatus {
        note("get_rule_change_status|\(confirmationID)")
        return RuleChangeStatus(confirmationID: confirmationID, state: .declined, kind: .delete, name: "R")
    }

    func setFollowUp(_ request: FollowUpRequest) async throws(MailServiceError) -> FollowUp {
        note("set_follow_up|\(request.threadID)|\(request.remind)")
        return FollowUp(
            id: "fup_1", threadID: request.threadID, messageID: "m1", subject: UntrustedText("S"),
            setAt: Date(timeIntervalSince1970: 1_700_000_000), due: request.due, note: request.note, reminderID: nil,
            state: .waiting)
    }

    func listFollowUps() async throws(MailServiceError) -> FollowUpList {
        note("list_follow_ups")
        return FollowUpList(followUps: [], awaitingReply: [])
    }

    func cancelFollowUp(id: String) async throws(MailServiceError) -> WriteOutcome {
        note("cancel_follow_up|\(id)")
        return outcome(id)
    }

    func requestSnooze(_ request: SnoozeRequest) async throws(MailServiceError) -> SnoozeStatus {
        note("request_snooze|\(request.ids)")
        return SnoozeStatus(confirmationID: "snz_1", state: .pendingConfirmation, until: request.until)
    }

    func snoozeStatus(confirmationID: String) async throws(MailServiceError) -> SnoozeStatus {
        note("get_snooze_status|\(confirmationID)")
        return SnoozeStatus(
            confirmationID: confirmationID, state: .applied, until: Date(timeIntervalSince1970: 1_700_000_000),
            outcomes: [outcome("a")])
    }

    func listSnoozed() async throws(MailServiceError) -> [SnoozedMessage] {
        note("list_snoozed")
        return []
    }

    func unsnoozeMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        note("unsnooze_messages|\(ids)")
        return writeResult(ids)
    }

    func listSignatures() async throws(MailServiceError) -> [MailSignature] {
        note("list_signatures")
        return [MailSignature(name: "Work", text: UntrustedText("Ann"))]
    }

    func listTemplates() async throws(MailServiceError) -> [MailTemplate] {
        note("list_templates")
        return []
    }

    func saveTemplate(_ input: TemplateInput) async throws(MailServiceError) -> MailTemplate {
        note("save_template|\(input.name)")
        return MailTemplate(
            name: input.name, subject: input.subject, body: input.body, placeholders: ["x"],
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    func deleteTemplate(name: String) async throws(MailServiceError) -> WriteOutcome {
        note("delete_template|\(name)")
        return outcome(name)
    }

    func createDraftFromTemplate(_ request: TemplateDraftRequest) async throws(MailServiceError) -> DraftResult {
        note(
            "create_draft_from_template|\(request.name)|\(request.values.sorted { $0.key < $1.key })|\(request.draft.signature ?? "-")"
        )
        return draftResult("t1")
    }

    func scheduleSend(draftID: String, at: Date) async throws(MailServiceError) -> ScheduledSend {
        note("schedule_send|\(draftID)")
        return ScheduledSend(id: "sch_1", draftID: draftID, accountID: "acc_1", at: at, state: .pendingConfirmation)
    }

    func scheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend {
        note("get_scheduled_send|\(id)")
        return ScheduledSend(
            id: id, draftID: "d1", accountID: "acc_1", at: Date(timeIntervalSince1970: 1_800_000_000), state: .missed)
    }

    func listScheduledSends() async throws(MailServiceError) -> [ScheduledSend] {
        note("list_scheduled_sends")
        return []
    }

    static let cleanup = Cleanup(
        id: "cln_1",
        definition: CleanupDefinition(
            name: "Jobs", query: "from:jobs@example.com", mailboxID: "mbx_in", keep: .period(.day), action: .trash),
        accountID: "acc_1", state: .active, confirmedCount: 3, createdAt: Date(timeIntervalSince1970: 1_800_000_000),
        updatedAt: Date(timeIntervalSince1970: 1_800_000_000))

    func listCleanups() async throws(MailServiceError) -> [Cleanup] {
        note("list_cleanups")
        return [Self.cleanup]
    }

    func previewCleanup(_ definition: CleanupDefinition) async throws(MailServiceError) -> CleanupPreview {
        note("preview_cleanup|\(definition.keep.text)")
        return CleanupPreview(
            cutoff: Date(timeIntervalSince1970: 1_800_000_000), count: 2, truncated: false, samples: [])
    }

    func requestCleanupChange(_ request: CleanupChangeRequest) async throws(MailServiceError) -> CleanupChangeStatus {
        note("request_cleanup_change|\(request.kind.rawValue)")
        return CleanupChangeStatus(confirmationID: "clc_1", kind: request.kind, state: .pendingConfirmation)
    }

    func cleanupChangeStatus(confirmationID: String) async throws(MailServiceError) -> CleanupChangeStatus {
        note("get_cleanup_change_status|\(confirmationID)")
        return CleanupChangeStatus(
            confirmationID: confirmationID, kind: .create, state: .applied, cleanup: Self.cleanup)
    }

    func runCleanup(id: String) async throws(MailServiceError) -> CleanupRun {
        note("run_cleanup|\(id)")
        return CleanupRun(
            runID: "run_1", cleanupID: id, at: Date(timeIntervalSince1970: 1_800_000_000), moved: 1,
            outcomes: [WriteOutcome(id: "m1", status: .verified)], skipped: "")
    }

    func reviewCleanups(period: CleanupPeriod, cleanupID: String?) async throws(MailServiceError) -> CleanupReview {
        note("review_cleanups|\(period.rawValue)|\(cleanupID ?? "-")")
        return CleanupReview(
            period: period, since: Date(timeIntervalSince1970: 1_799_900_000), moved: 0, byCleanup: [], bySender: [],
            items: [])
    }

    func restoreCleanupMessages(runID: String?, messageIDs: [String]) async throws(MailServiceError) -> WriteResult {
        note("restore_cleanup_messages|\(runID ?? "-")|\(messageIDs)")
        return WriteResult(outcomes: [WriteOutcome(id: "m1", status: .verified)])
    }

    func triageInbox(_ request: TriageRequest) async throws(MailServiceError) -> TriageResult {
        note("triage_inbox|\(request.days)|\(request.includeRead)")
        return TriageResult(items: [], counts: TriageCounts(), truncated: false)
    }

    func cancelScheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend {
        note("cancel_scheduled_send|\(id)")
        return ScheduledSend(
            id: id, draftID: "d1", accountID: "acc_1", at: Date(timeIntervalSince1970: 1_800_000_000), state: .cancelled
        )
    }
}

let writeWireNames = [
    "organize_messages_v1", "pending_organize_v1", "organize_status_v1", "resume_organize_v1", "reconcile_organize_v1",
    "cancel_organize_v1",
    "create_draft", "update_draft", "create_reply_draft", "create_forward_draft", "create_redirect_draft",
    "discard_draft", "move_messages", "copy_messages", "set_message_state", "archive_messages", "trash_messages",
    "plan_batch", "apply_plan", "create_mailbox", "rename_mailbox", "delete_mailbox", "request_send",
    "get_send_status",
    "list_rules", "request_rule_change", "get_rule_change_status",
    "set_follow_up", "list_follow_ups", "cancel_follow_up", "request_snooze", "get_snooze_status", "list_snoozed",
    "unsnooze_messages", "list_signatures", "list_templates", "save_template", "delete_template",
    "create_draft_from_template", "schedule_send", "get_scheduled_send", "list_scheduled_sends",
    "cancel_scheduled_send", "triage_inbox", "list_cleanups", "preview_cleanup", "request_cleanup_change",
    "get_cleanup_change_status", "run_cleanup", "review_cleanups", "restore_cleanup_messages",
]

// MARK: Tests

@Test func writeWireNamesAreStable() {
    let all = Set(XPCMethod.allCases.map(\.rawValue))
    #expect(writeWireNames.allSatisfy(all.contains))
    #expect(all.count == 20 + writeWireNames.count)
    for read in [
        "list_accounts", "list_mailboxes", "search", "get_message", "get_messages", "get_thread",
        "get_attachment", "list_drafts", "find_awaiting_reply", "list_changes", "semantic_search", "get_thread_summary",
        "search_people", "get_person", "resolve_recipients", "list_subscriptions", "list_invites", "get_invite",
        "check_invite", "status",
    ] {
        #expect(all.contains(read))
    }
}

@Test func everyWriteMethodRoundTrips() async throws {
    let writes = FakeWriteService()
    try await withHarness(writeService: writes) { harness, _ async throws in
        let c = harness.client
        let input = DraftInput(
            accountID: "acc_1", to: [addressAnn], subject: "S", body: "B", attachmentPaths: ["/a/b.txt"])
        #expect(try await c.createDraft(input) == draftResult("d1"))
        let patch = DraftPatch(to: [addressAnn, addressAnn], subject: "S2")
        #expect(try await c.updateDraft(id: "d1", patch: patch) == draftResult("d1"))
        #expect(
            try await c.createReplyDraft(
                messageID: "m1", mailboxID: "mbx_1", replyAll: true, body: "ok", attachmentPaths: ["/x"],
                signature: "Work") == draftResult("r1"))
        #expect(
            try await c.createForwardDraft(
                messageID: "m1", mailboxID: nil, to: [addressAnn], body: "fyi", includeAttachments: true,
                signature: nil) == draftResult("f1"))
        #expect(
            try await c.createRedirectDraft(messageID: "m1", mailboxID: nil, to: [addressAnn]) == draftResult("rd1"))
        #expect(try await c.discardDraft(id: "d1") == outcome("d1"))
        #expect(try await c.moveMessages(ids: ["a", "b"], toMailboxID: "mbx_2") == writeResult(["a", "b"]))
        #expect(try await c.copyMessages(ids: ["a"], toMailboxID: "mbx_3") == writeResult(["a"]))
        #expect(
            try await c.setMessageState(ids: ["a"], change: MessageStateChange(read: true, flagColor: 3))
                == writeResult(["a"]))
        #expect(try await c.archiveMessages(ids: ["a", "b"]) == writeResult(["a", "b"]))
        #expect(try await c.trashMessages(ids: ["c"]) == writeResult(["c"]))
        let actions: [BatchAction] = samplePlan.actions
        #expect(try await c.planBatch(query: "from:ann", actions: actions) == samplePlan)
        #expect(try await c.applyPlan(id: "plan_1") == writeResult(["a", "b"]))
        #expect(try await c.createMailbox(accountID: "acc_1", path: "A/B") == mailbox("A/B"))
        #expect(try await c.renameMailbox(id: "mbx_new", newPath: "C") == mailbox("C"))
        #expect(try await c.deleteMailbox(id: "mbx_new") == outcome("mbx_new"))
        #expect(try await c.requestSend(draftID: "d1") == fixtureSend(.pendingConfirmation))
        #expect(try await c.sendStatus(confirmationID: "cnf_1") == fixtureSend(.sent))
        let due = Date(timeIntervalSince1970: 1_800_000_000)
        let followUp = try await c.setFollowUp(FollowUpRequest(threadID: "thr_1", due: due, note: "n", remind: true))
        #expect(followUp.due == due && followUp.note == "n")
        let listed = try await c.listFollowUps()
        #expect(listed.followUps.isEmpty)
        #expect(try await c.cancelFollowUp(id: "fup_1") == outcome("fup_1"))
        let snooze = try await c.requestSnooze(SnoozeRequest(ids: ["a", "b"], until: due))
        #expect(snooze.state == .pendingConfirmation && snooze.until == due)
        let snoozeStatus = try await c.snoozeStatus(confirmationID: "snz_1")
        #expect(snoozeStatus.outcomes == [outcome("a")])
        #expect(try await c.listSnoozed().isEmpty)
        #expect(try await c.unsnoozeMessages(ids: ["a"]) == writeResult(["a"]))
        let signatures = try await c.listSignatures()
        #expect(signatures.map(\.name) == ["Work"])
        #expect(try await c.listTemplates().isEmpty)
        let saved = try await c.saveTemplate(TemplateInput(name: "Intro", subject: "S {{x}}", body: "B"))
        #expect(saved.placeholders == ["x"])
        #expect(try await c.deleteTemplate(name: "Intro") == outcome("Intro"))
        let fromTemplate = try await c.createDraftFromTemplate(
            TemplateDraftRequest(
                name: "Intro", values: ["x": "1"], draft: DraftInput(to: [addressAnn], signature: "Work")))
        #expect(fromTemplate == draftResult("t1"))
        let scheduled = try await c.scheduleSend(draftID: "d1", at: due)
        #expect(scheduled.state == .pendingConfirmation && scheduled.at == due)
        let missed = try await c.scheduledSend(id: "sch_1")
        #expect(missed.state == .missed)
        #expect(try await c.listScheduledSends().isEmpty)
        let cancelled = try await c.cancelScheduledSend(id: "sch_1")
        #expect(cancelled.state == .cancelled)
        let triage = try await c.triageInbox(TriageRequest(days: 3, includeRead: true))
        #expect(triage.items.isEmpty && !triage.truncated)
        #expect(try await c.listCleanups().map(\.id) == ["cln_1"])
        let definition = FakeWriteService.cleanup.definition
        #expect(try await c.previewCleanup(definition).count == 2)
        #expect(
            try await c.requestCleanupChange(CleanupChangeRequest(kind: .create, definition: definition)).state
                == .pendingConfirmation)
        #expect(try await c.cleanupChangeStatus(confirmationID: "clc_1").cleanup?.definition.keep == .period(.day))
        #expect(try await c.runCleanup(id: "cln_1").moved == 1)
        #expect(try await c.reviewCleanups(period: .week, cleanupID: nil).period == .week)
        #expect(try await c.restoreCleanupMessages(runID: "run_1", messageIDs: []).outcomes.count == 1)

        #expect(
            writes.log.withLock { $0 } == [
                "create_draft|acc_1|S|B|1|[\"/a/b.txt\"]",
                "update_draft|d1|S2|2",
                "create_reply_draft|m1|mbx_1|true|ok|[\"/x\"]|Work",
                "create_forward_draft|m1|-|1|fyi|true|-",
                "create_redirect_draft|m1|-|1",
                "discard_draft|d1",
                "move_messages|[\"a\", \"b\"]|mbx_2",
                "copy_messages|[\"a\"]|mbx_3",
                "set_message_state|[\"a\"]|true|3",
                "archive_messages|[\"a\", \"b\"]",
                "trash_messages|[\"c\"]",
                "plan_batch|from:ann|5",
                "apply_plan|plan_1",
                "create_mailbox|acc_1|A/B",
                "rename_mailbox|mbx_new|C",
                "delete_mailbox|mbx_new",
                "request_send|d1",
                "get_send_status|cnf_1",
                "set_follow_up|thr_1|true",
                "list_follow_ups",
                "cancel_follow_up|fup_1",
                "request_snooze|[\"a\", \"b\"]",
                "get_snooze_status|snz_1",
                "list_snoozed",
                "unsnooze_messages|[\"a\"]",
                "list_signatures",
                "list_templates",
                "save_template|Intro",
                "delete_template|Intro",
                "create_draft_from_template|Intro|[(key: \"x\", value: \"1\")]|Work",
                "schedule_send|d1",
                "get_scheduled_send|sch_1",
                "list_scheduled_sends",
                "cancel_scheduled_send|sch_1",
                "triage_inbox|3|true",
                "list_cleanups",
                "preview_cleanup|day",
                "request_cleanup_change|create",
                "get_cleanup_change_status|clc_1",
                "run_cleanup|cln_1",
                "review_cleanups|week|-",
                "restore_cleanup_messages|run_1|[]",
            ])
    }
}

@Test func writeMethodsWithoutAServiceArePolicyDenied() async throws {
    try await withHarness { harness, service async throws in
        let c = harness.client
        let denied = MailServiceError.policyDenied(reason: "write operations are not enabled")
        do throws(MailServiceError) {
            _ = try await c.createDraft(DraftInput())
            Issue.record("expected policyDenied")
        } catch { #expect(error == denied) }
        do throws(MailServiceError) {
            _ = try await c.requestSend(draftID: "d1")
            Issue.record("expected policyDenied")
        } catch { #expect(error == denied) }
        do throws(MailServiceError) {
            _ = try await c.trashMessages(ids: ["a"])
            Issue.record("expected policyDenied")
        } catch { #expect(error == denied) }
        // Reads still work and the read service never saw a write.
        #expect(try await c.status() == fixtureStatus)
        #expect(service.recorded.withLock { $0.calls } == 1)
    }
}

@Test func writeServiceErrorsPropagateTyped() async throws {
    try await withHarness(writeService: FakeWriteService()) { harness, _ async throws in
        let c = harness.client
        do throws(MailServiceError) {
            _ = try await c.applyPlan(id: "stale")
            Issue.record("expected planStale")
        } catch { #expect(error == .planStale(planID: "stale")) }
        do throws(MailServiceError) {
            _ = try await c.deleteMailbox(id: "full")
            Issue.record("expected policyDenied")
        } catch { #expect(error == .policyDenied(reason: "mailbox not empty")) }
        do throws(MailServiceError) {
            _ = try await c.updateDraft(id: "missing", patch: DraftPatch())
            Issue.record("expected notFound")
        } catch { #expect(error == .notFound(id: "missing")) }
    }
}

@Test func badWritePayloadIsMalformed() async throws {
    try await withHarness(writeService: FakeWriteService()) { harness, _ async throws in
        for name in writeWireNames {
            let response = await harness.sendRaw(request(method: name, id: "bad_\(name)", payload: Data("[]".utf8)))
            #expect(response?.outcome == .refusal(.malformedMessage), "\(name)")
        }
    }
}

@Test func oversizeWriteRequestIsRefusedByTheClient() async throws {
    let writes = FakeWriteService()
    try await withHarness(writeService: writes) { harness, _ async throws in
        let body = String(repeating: "x", count: XPCCodec.maxMessageBytes)
        do throws(MailServiceError) {
            _ = try await harness.client.createDraft(DraftInput(body: body))
            Issue.record("expected invalidArgument")
        } catch {
            #expect(error == .invalidArgument(field: "request", reason: "exceeds \(XPCCodec.maxMessageBytes) bytes"))
        }
        #expect(writes.log.withLock { $0.isEmpty })
    }
}

@Test func cancellingASlowWriteReachesTheServerTask() async throws {
    let writes = FakeWriteService()
    try await withHarness(writeService: writes) { harness, _ async throws in
        let client = harness.client
        let call = Task { () -> MailServiceError? in
            do throws(MailServiceError) {
                _ = try await client.moveMessages(ids: ["hang"], toMailboxID: "mbx_2")
                return nil
            } catch { return error }
        }
        #expect(await waitUntil { writes.started == 1 })
        call.cancel()
        #expect(await call.value == .cancelled)
        #expect(await waitUntil { writes.cancelled == 1 })
        #expect(try await client.archiveMessages(ids: ["a"]) == writeResult(["a"]))
    }
}

@Test func slowWriteHitsTheDeadline() async throws {
    let writes = FakeWriteService()
    // The deadline must outlast delivery of the request (see deadlineExpiryIsTimeoutAndCancelsServerWork).
    let configuration = try XPCConfiguration(defaultTimeout: .seconds(5))
    try await withHarness(writeService: writes, configuration: configuration) { harness, _ async throws in
        await openConnection(harness)
        do throws(MailServiceError) {
            _ = try await harness.client.createDraft(DraftInput(subject: "hang"))
            Issue.record("expected timeout")
        } catch { #expect(error == .timeout) }
        #expect(await waitUntil { writes.cancelled == 1 })
    }
}

/// Follow-up calls may wait on Reminders' first-use prompt, so they outlast the default deadline (decision 0022).
@Test func followUpCallsGetALongerDeadline() {
    #expect(XPCMailClient.timeout(for: .setFollowUp, default: .seconds(30)) == .seconds(120))
    #expect(XPCMailClient.timeout(for: .cancelFollowUp, default: .seconds(30)) == .seconds(120))
    #expect(XPCMailClient.timeout(for: .moveMessages, default: .seconds(30)) == .seconds(120))
    #expect(XPCMailClient.timeout(for: .setFollowUp, default: .seconds(200)) == .seconds(200))
}

@Suite struct OrganizeDeadlineTests {
    @Test func organizeTransportLeavesRoomForTheFinalScriptReceipt() {
        for method: XPCMethod in [.moveMessages, .copyMessages, .setMessageState, .archiveMessages, .trashMessages] {
            #expect(XPCMailClient.timeout(for: method, default: .seconds(30)) == .seconds(120))
            #expect(XPCMailClient.timeout(for: method, default: .seconds(180)) == .seconds(180))
        }
        #expect(XPCMailClient.timeout(for: .listAccounts, default: .seconds(30)) == .seconds(30))
    }
}
