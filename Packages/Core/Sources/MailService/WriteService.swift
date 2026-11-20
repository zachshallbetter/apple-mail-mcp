import CryptoKit
import Foundation
import MailIdentity
import MailIndex
import MailModel
import MailPolicy
import MailScripting

/// What Mail reports for a draft (MailScripting) versus what a send confirmation covers (MailPolicy). Different types,
/// mapped explicitly.
typealias MailDraft = MailScripting.DraftSnapshot
typealias PolicyDraft = MailPolicy.DraftSnapshot

/// `MailWriteService` for real (decisions 0002, 0003, 0004, 0012): every call resolves its IDs through the index,
/// asks `PolicyGate`, is audited, runs through `MailScriptBridge`, is verified by read-back, and refreshes the index.
///
/// - The bridge is never called when the gate denies. Allowed and denied attempts are both audited; an allowed
///   attempt is audited before the script runs (if that audit write fails nothing runs), its result afterwards.
/// - Organize calls take up to `WriteResult.maxIDs` IDs, resolve each independently and return one outcome per ID;
///   definitive failures do not stop the rest; uncertainty blocks further organize writes. Read-only mode and a disabled send policy refuse the whole call; an account
///   allowlist is applied per ID.
/// - A message ID with copies in several mailboxes is `ambiguous` (0004) because organize calls take no mailbox.
/// - Sends re-compose the message from the draft read back from Mail (see `requestSend`).
public actor AppleMailWriteService: MailWriteService {
    /// Called once after a call that wrote to Mail, so reads see the change. `touched` names the existing messages the
    /// write changed (empty when it only created something new), so the sync engine reads them first instead of
    /// waiting for its rolling scan. It must not throw: a failing refresh does not undo a write.
    public typealias Refresh = @Sendable (_ touched: [String]) async -> Void

    /// How long a plan from `planBatch` can be applied.
    public static let planLifetime: TimeInterval = 600
    static let maxStoredPlans = 32
    static let sampleSize = 10

    private struct StoredPlan {
        var plan: BatchPlan
        var messageIDs: [String]
    }

    let resolver: MailResolver
    let reader: any MailReadService
    let bridge: MailScriptBridge
    let settings: PolicySettings
    private let gate: PolicyGate
    let audit: any AuditSink
    private let registry: SendConfirmationRegistry
    let clock: any PolicyClock
    private let planIDs: @Sendable () -> String
    let refresh: Refresh
    private var plans: [String: StoredPlan] = [:]
    // Production defaults fail closed; only @testable legacy fixtures enable the pre-journal path.
    var allowsUnjournaledOrganize = false
    var journalStartup: Task<MailServiceError?, Never>?
    var journalRunning: Set<String> = []
    var journalBootSession: @Sendable () throws(MailServiceError) -> String = SystemBootSession.current
    let journalScope: String
    let validateJournalOwnership: @Sendable () throws(MailServiceError) -> Void

    // Never evict an uncertain receipt to make room: that could permit a duplicate write.
    private var uncertainOrganize: [String: (action: BatchAction, outcome: WriteOutcome)] = [:]
    private var organizing: Set<String> = []
    var organizeWindow: Duration = .seconds(20)
    var organizeNow: @Sendable () -> ContinuousClock.Instant = { .now }

    /// Rule changes waiting for, or finished with, the user's confirmation (decision 0020; RuleChanges.swift).
    var ruleChanges: [String: RuleChangeRecord] = [:]
    /// Follow-ups and snoozes (decision 0022; FollowUps.swift). Nil refuses those tools.
    let timedActions: TimedActionStore?
    /// Snoozes waiting for, or finished with, the user's confirmation.
    var snoozeRequests: [String: SnoozeRecord] = [:]
    /// Cleanup changes waiting for, or finished with, the user's confirmation (decision 0027; Cleanups.swift).
    var cleanupChanges: [String: CleanupChangeRecord] = [:]
    /// Scheduled sends waiting for the user's confirmation (decision 0023; ComposePower.swift).
    var scheduleRequests: [String: ScheduleRecord] = [:]
    /// Scheduled sends being handed to Mail right now; they can't be cancelled mid-send.
    var sendingNow: Set<String> = []

    /// - Parameters:
    ///   - resolver: project ID to Mail address, over the same index as `reader`.
    ///   - reader: search and message reads (plan matching, attachment names, saved draft lookup).
    ///   - registry: the send confirmation registry; build it with the same `settings` and `audit`.
    ///   - planIDs: produces plan IDs; the default is random.
    ///   - refresh: the index refresh hook.
    ///   - timedActions: where follow-ups and snoozes are kept; nil refuses those tools.
    public init(
        resolver: MailResolver, reader: any MailReadService, bridge: MailScriptBridge, settings: PolicySettings,
        audit: any AuditSink, registry: SendConfirmationRegistry, clock: any PolicyClock = SystemPolicyClock(),
        planIDs: @escaping @Sendable () -> String = AppleMailWriteService.randomPlanID,
        refresh: @escaping Refresh = { _ in }, timedActions: TimedActionStore? = nil,
        journalScope: String = "authenticated-local-service",
        validateJournalOwnership: @escaping @Sendable () throws(MailServiceError) -> Void = {}
    ) {
        self.resolver = resolver
        self.reader = reader
        self.bridge = bridge
        self.settings = settings
        self.gate = PolicyGate(settings: settings)
        self.audit = audit
        self.registry = registry
        self.clock = clock
        self.planIDs = planIDs
        self.refresh = refresh
        self.timedActions = timedActions
        self.journalScope = journalScope
        self.validateJournalOwnership = validateJournalOwnership
    }

    /// `plan_` plus 32 lower-case hex characters from `SystemRandomNumberGenerator`.
    public static func randomPlanID() -> String {
        var generator = SystemRandomNumberGenerator()
        return "plan_" + [generator.next(), generator.next()].map { String(format: "%016llx", $0) }.joined()
    }

    // MARK: Drafts

    public func createDraft(_ input: DraftInput) async throws(MailServiceError) -> DraftResult {
        try Self.checkRecipients(["to": input.to, "cc": input.cc, "bcc": input.bcc])
        try Self.checkSender(from: input.from, accountID: input.accountID)
        let digests = try Self.draftDigests(input.subject, input.body, input.to + input.cc + input.bcc)
        return try await guarded(.createDraft, accounts: input.accountID.map { [$0] } ?? [], ids: [], digests) {
            () async throws(MailServiceError) in
            var prepared = input
            prepared.attachmentPaths = try self.validated(input.attachmentPaths).map(\.path)
            let signature = try await self.signatureText(input.signature)
            let back = try await self.bridge.composeNew(prepared, disposition: .save)
            return try await self.finishDraft(
                back,
                DraftExpectation(
                    to: input.to, cc: input.cc, bcc: input.bcc, subject: input.subject, body: input.body,
                    bodyMatch: .prefix, attachmentPaths: prepared.attachmentPaths, signatureText: signature),
                accountID: input.accountID, replaced: false)
        }
    }

    public func updateDraft(id: String, patch: DraftPatch) async throws(MailServiceError) -> DraftResult {
        try Self.checkRecipients(["to": patch.to ?? [], "cc": patch.cc ?? [], "bcc": patch.bcc ?? []])
        let draft = try await resolver.draft(id: id)
        let digests = try Self.draftDigests(patch.subject ?? "", patch.body ?? "", (patch.to ?? []) + (patch.cc ?? []))
        return try await guarded(.updateDraft, accounts: [draft.accountID], ids: [draft.id], digests) {
            () async throws(MailServiceError) in
            let current = try await self.bridge.readMessage(self.messageRef(draft))
            let paths: [String]
            if let requested = patch.attachmentPaths {
                paths = try self.validated(requested).map(\.path)
            } else {
                paths = try self.attachmentFiles(named: current.attachmentNames).map(\.path)
            }
            let merged = DraftInput(
                accountID: draft.mailbox.isLocal ? nil : draft.accountID,
                from: draft.mailbox.isLocal ? nil : Self.address(current.sender)?.email,
                to: patch.to ?? current.to, cc: patch.cc ?? current.cc, bcc: patch.bcc ?? current.bcc,
                subject: patch.subject ?? current.subject, body: patch.body ?? current.body, attachmentPaths: paths)
            let trash = try await self.resolver.specialMailbox(accountID: draft.accountID, role: .trash)
            let back = try await self.bridge.composeNew(
                merged, disposition: .save, replacing: self.messageRef(draft), trash: trash.map(self.mailboxRef))
            return try await self.finishDraft(
                back,
                DraftExpectation(
                    to: merged.to, cc: merged.cc, bcc: merged.bcc, subject: merged.subject, body: merged.body,
                    bodyMatch: .prefix, attachmentPaths: paths),
                accountID: draft.accountID, replaced: true)
        }
    }

    public func createReplyDraft(
        messageID: String, mailboxID: String?, replyAll: Bool, body: String, attachmentPaths: [String],
        signature: String? = nil
    ) async throws(MailServiceError) -> DraftResult {
        let original = try await resolver.message(id: messageID, mailboxID: mailboxID)
        let digests = try Self.draftDigests("", body, [])
        return try await guarded(.createReplyDraft, accounts: [original.accountID], ids: [original.id], digests) {
            () async throws(MailServiceError) in
            let paths = try self.validated(attachmentPaths).map(\.path)
            let signatureText = try await self.signatureText(signature)
            let back = try await self.bridge.composeReply(
                to: self.messageRef(original), replyAll: replyAll, body: body, attachmentPaths: paths,
                disposition: .save, signature: signature)
            return try await self.finishDraft(
                back,
                DraftExpectation(
                    to: nil, cc: nil, bcc: nil, subject: nil, body: body, bodyMatch: .prefix, attachmentPaths: paths,
                    inReplyTo: original.messageIDHeader, requireUnquotedBody: true, signatureText: signatureText),
                accountID: original.accountID, replaced: false)
        }
    }

    public func createForwardDraft(
        messageID: String, mailboxID: String?, to: [Address], body: String, includeAttachments: Bool,
        signature: String? = nil
    ) async throws(MailServiceError) -> DraftResult {
        try Self.checkRecipients(["to": to])
        let original = try await resolver.message(id: messageID, mailboxID: mailboxID)
        let digests = try Self.draftDigests("", body, to)
        return try await guarded(.createForwardDraft, accounts: [original.accountID], ids: [original.id], digests) {
            () async throws(MailServiceError) in
            let kept = includeAttachments ? try await self.attachmentNames(of: original) : []
            let signatureText = try await self.signatureText(signature)
            let back = try await self.bridge.composeForward(
                self.messageRef(original), to: to, body: body, includeAttachments: includeAttachments,
                disposition: .save, signature: signature)
            return try await self.finishDraft(
                back,
                DraftExpectation(
                    to: to, cc: [], bcc: [], subject: nil, body: body, bodyMatch: .prefix, attachmentPaths: kept,
                    requireUnquotedBody: true, signatureText: signatureText),
                accountID: original.accountID, replaced: false)
        }
    }

    public func createRedirectDraft(messageID: String, mailboxID: String?, to: [Address]) async throws(MailServiceError)
        -> DraftResult
    {
        try Self.checkRecipients(["to": to])
        let original = try await resolver.message(id: messageID, mailboxID: mailboxID)
        let digests = try Self.draftDigests("", "", to)
        return try await guarded(.createRedirectDraft, accounts: [original.accountID], ids: [original.id], digests) {
            () async throws(MailServiceError) in
            let kept = try await self.attachmentNames(of: original)
            let back = try await self.bridge.composeRedirect(self.messageRef(original), to: to, disposition: .save)
            return try await self.finishDraft(
                back,
                DraftExpectation(
                    to: to, cc: nil, bcc: nil, subject: nil, body: "", bodyMatch: .prefix, attachmentPaths: kept),
                accountID: original.accountID, replaced: false)
        }
    }

    public func discardDraft(id: String) async throws(MailServiceError) -> WriteOutcome {
        let draft = try await resolver.draft(id: id)
        return try await guarded(.discardDraft, accounts: [draft.accountID], ids: [draft.id], [:]) {
            () async throws(MailServiceError) in
            let trash = try await self.resolver.specialMailbox(accountID: draft.accountID, role: .trash)
            let back = try await self.bridge.discardDraft(self.messageRef(draft), trash: trash.map(self.mailboxRef))
            let outcome = WriteVerifier.moveOutcome(id: draft.id, readBack: back)
            await self.refresh([draft.id])
            return (outcome, Self.auditOutcome(outcome), [draft.id])
        }
    }

    // MARK: Organize

    public func moveMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult {
        try await organize(.moveMessages, ids: ids, action: .move(toMailboxID: toMailboxID))
    }

    public func copyMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult {
        try await organize(.copyMessages, ids: ids, action: .copy(toMailboxID: toMailboxID))
    }

    public func setMessageState(ids: [String], change: MessageStateChange) async throws(MailServiceError)
        -> WriteResult
    {
        guard change.read != nil || change.flagged != nil || change.flagColor != nil || change.junk != nil else {
            throw .invalidArgument(field: "change", reason: "no state change requested")
        }
        return try await organize(.setMessageState, ids: ids, action: .setState(change))
    }

    public func archiveMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        try await organize(.archiveMessages, ids: ids, action: .archive)
    }

    public func trashMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        try await organize(.trashMessages, ids: ids, action: .trash)
    }

    // MARK: Batch plans

    public func planBatch(query: String, actions: [BatchAction]) async throws(MailServiceError) -> BatchPlan {
        guard !actions.isEmpty else { throw .invalidArgument(field: "actions", reason: "at least one action") }
        for action in actions {
            switch action {
            case .move(let id), .copy(let id): _ = try await resolver.mailbox(id: id)
            case .setState(let change):
                guard change.read != nil || change.flagged != nil || change.flagColor != nil || change.junk != nil
                else { throw .invalidArgument(field: "actions", reason: "a set_state action changes nothing") }
            case .archive, .trash: break
            }
        }
        let matched = try await matches(query: query)
        let plan = BatchPlan(
            id: planIDs(), query: query, actions: actions, matchedCount: matched.count,
            sample: Array(matched.prefix(Self.sampleSize)), snapshotDigest: try Self.snapshotDigest(matched),
            expiresAt: clock.now().addingTimeInterval(Self.planLifetime))
        let digests = [AuditDigestField.query: AuditDigest.sha256Hex(query)]
        try await record(.planBatch, .allowed, ids: [plan.id], digests: digests)
        let now = clock.now()
        plans = plans.filter { $0.value.plan.expiresAt > now }
        if plans.count >= Self.maxStoredPlans,
            let oldest = plans.min(by: { $0.value.plan.expiresAt < $1.value.plan.expiresAt })
        {
            plans[oldest.key] = nil
        }
        plans[plan.id] = StoredPlan(plan: plan, messageIDs: matched.map(\.id))
        return plan
    }

    /// Applies a plan once. The query is run again and the matched IDs and their state must still hash to the plan's
    /// digest, else `planStale` (the plan is spent either way). Actions run one pass at a time over all messages, with
    /// an index refresh between passes, so a later action sees the earlier one's result. A message that fails a pass
    /// is skipped by later passes and reports that failure.
    public func applyPlan(id: String) async throws(MailServiceError) -> WriteResult {
        guard let stored = plans.removeValue(forKey: id) else { throw .notFound(id: id) }
        let plan = stored.plan
        let digests = [AuditDigestField.query: AuditDigest.sha256Hex(plan.query)]
        try await callGate(.applyPlan, ids: [plan.id], digests)
        guard plan.expiresAt > clock.now() else {
            try await record(.applyPlan, .failed, ids: [plan.id], digests: digests)
            throw .planStale(planID: id)
        }
        let current = try await matches(query: plan.query)
        guard try Self.snapshotDigest(current) == plan.snapshotDigest else {
            try await record(.applyPlan, .failed, ids: [plan.id], digests: digests)
            throw .planStale(planID: id)
        }
        try await record(.applyPlan, .allowed, ids: [plan.id], digests: digests)

        // A message in one mailbox is addressed there; one with several copies is left ambiguous.
        var hints: [String: String] = [:]
        for message in current where message.mailboxIDs.count == 1 { hints[message.id] = message.mailboxIDs[0] }
        var final: [String: WriteOutcome] = [:]
        var active = current.map(\.id)
        let admissionDeadline = organizeNow().advanced(by: organizeWindow)
        for (actionIndex, action) in plan.actions.enumerated() {
            let outcomes = try await performWorkflow(
                action, ids: active, hints: hints, context: "plan:\(plan.id):\(actionIndex)",
                admissionDeadline: admissionDeadline)
            if outcomes.contains(where: { $0.status == .verified || $0.status == .unverified }) {
                await refresh(active)
            }
            for outcome in outcomes {
                final[outcome.id] = Self.combined(final[outcome.id], outcome)
                if outcome.status == .verified, let key = outcome.operationKey,
                    let receipt = try? await organizeStatus(key: key), let item = receipt.items.first
                {
                    hints[outcome.id] = item.destinationID
                }
            }
            active = active.filter { final[$0]?.status == .verified || final[$0]?.status == .unchanged }
        }
        let result = WriteResult(outcomes: current.compactMap { final[$0.id] })
        let overall: AuditOutcome =
            result.outcomes.contains { $0.status == .failed }
            ? .failed : result.outcomes.contains { $0.status == .unverified } ? .unverified : .verified
        try await record(.applyPlan, overall, ids: [plan.id], digests: digests)
        return result
    }

    // MARK: Mailboxes

    public func createMailbox(accountID: String, path: String) async throws(MailServiceError) -> Mailbox {
        let components = try Self.components(path, field: "path")
        let account = try await resolver.account(id: accountID)
        return try await guarded(.createMailbox, accounts: [account.id], ids: [account.id], [:]) {
            () async throws(MailServiceError) in
            let ref = MailboxRef(
                accountID: account.isLocal ? MailboxRef.onMyMacAccountID : account.id, path: components)
            let back = try await self.bridge.createMailbox(ref)
            await self.refresh([])
            let created = try await self.resolver.newMailbox(accountID: account.id, path: components)
            return (self.mailbox(created, back), .verified, [account.id, created.id])
        }
    }

    /// Renames in place. `newPath` is either the new name alone, or the full new path, which must keep the parent.
    public func renameMailbox(id: String, newPath: String) async throws(MailServiceError) -> Mailbox {
        let existing = try await resolver.mailbox(id: id)
        let components = try Self.components(newPath, field: "new_path")
        if components.count > 1, Array(components.dropLast()) != Array(existing.path.dropLast()) {
            throw .invalidArgument(
                field: "new_path", reason: "a mailbox can only be renamed in place, not moved to another parent")
        }
        guard let leaf = components.last else { throw .invalidArgument(field: "new_path", reason: "empty path") }
        return try await guarded(.renameMailbox, accounts: [existing.accountID], ids: [existing.id], [:]) {
            () async throws(MailServiceError) in
            let back = try await self.bridge.renameMailbox(self.mailboxRef(existing), newName: leaf)
            await self.refresh([])
            let renamed = try self.resolver.renamedMailbox(existing, leaf: leaf)
            return (self.mailbox(renamed, back), .verified, [existing.id, renamed.id])
        }
    }

    public func deleteMailbox(id: String) async throws(MailServiceError) -> WriteOutcome {
        let existing = try await resolver.mailbox(id: id)
        return try await guarded(.deleteMailbox, accounts: [existing.accountID], ids: [existing.id], [:]) {
            () async throws(MailServiceError) in
            try await self.bridge.deleteMailbox(self.mailboxRef(existing))
            await self.refresh([])
            return (WriteOutcome(id: existing.id, status: .verified), .verified, [existing.id])
        }
    }

    // MARK: Send

    /// Reads the draft back from Mail and opens a confirmation bound to its digest. When every recipient is trusted
    /// (0012 choice A option 2) the send happens now; otherwise the status is `pending_confirmation` and the host app
    /// completes it with `confirmSend(confirmationID:)`.
    ///
    /// A send re-composes the message from the draft as read back (the same content the digest covers) and moves the
    /// old draft to Trash. Mail's scripting interface has no "send this saved draft", and sending from the read-back
    /// is what makes the digest bind what is sent. Reply and forward threading headers are not carried over, and
    /// attachments are re-attached by name from the attachment folder: a draft whose attachments are not there is
    /// refused.
    public func requestSend(draftID: String) async throws(MailServiceError) -> SendStatus {
        let draft = try await resolver.draft(id: draftID)
        // An On My Mac draft has no account, so Mail would choose the sender itself and the From the user confirms
        // could differ from the From that goes out.
        guard !draft.mailbox.isLocal else {
            throw .policyDenied(reason: "drafts stored On My Mac cannot be sent; move the draft to an account's Drafts")
        }
        try await authorize(.requestSend, accounts: [draft.accountID], ids: [draft.id])
        let prepared: PreparedSend
        let outcome: SendRequestOutcome
        do throws(MailServiceError) {
            prepared = try await prepareSend(draft)
            do throws(PolicyError) {
                outcome = try await registry.requestSend(prepared.policy)
            } catch {
                throw error.serviceError
            }
        } catch {
            await settleFailure(.requestSend, error, ids: [draft.id])
            throw error
        }
        switch outcome {
        case .pending(let status): return status
        case .authorized(let status, _): return try await deliver(status.confirmationID, prepared)
        }
    }

    /// The host app's click: reads the draft back, confirms by digest, sends, records the result. A draft that
    /// changed since the request declines the confirmation and throws `policyDenied`.
    public func confirmSend(confirmationID: String) async throws(MailServiceError) -> SendStatus {
        let status = try await sendStatus(confirmationID: confirmationID)
        guard status.state == .pendingConfirmation else {
            throw .policyDenied(reason: "confirmation is \(status.state.rawValue)")
        }
        let draft = try await resolver.draft(id: status.draftID)
        try await authorize(.confirmSend, accounts: [draft.accountID], ids: [confirmationID, draft.id])
        let prepared: PreparedSend
        do throws(MailServiceError) {
            prepared = try await prepareSend(draft)
            do throws(PolicyError) {
                _ = try await registry.confirm(confirmationID: confirmationID, current: prepared.policy)
            } catch {
                throw error.serviceError
            }
        } catch {
            await settleFailure(.confirmSend, error, ids: [confirmationID, draft.id])
            throw error
        }
        return try await deliver(confirmationID, prepared)
    }

    public func sendStatus(confirmationID: String) async throws(MailServiceError) -> SendStatus {
        do throws(PolicyError) {
            return try await registry.status(confirmationID: confirmationID)
        } catch {
            throw error.serviceError
        }
    }

    // MARK: Send internals

    struct PreparedSend {
        var draft: ResolvedMessage
        var mail: MailDraft
        var policy: PolicyDraft
        var attachments: [ValidatedAttachment]
    }

    func prepareSend(_ draft: ResolvedMessage) async throws(MailServiceError) -> PreparedSend {
        let mail = try await bridge.readMessage(messageRef(draft))
        let files = try attachmentFiles(named: mail.attachmentNames)
        var snapshots: [AttachmentSnapshot] = []
        for file in files {
            do throws(PolicyError) {
                let content = try AttachmentHasher.hash(path: file.path)
                snapshots.append(AttachmentSnapshot(name: file.name, size: content.size, sha256: content.sha256))
            } catch {
                throw error.serviceError
            }
        }
        let policy = PolicyDraft(
            draftID: draft.id, accountID: draft.accountID, from: Self.address(mail.sender)?.email, to: mail.to,
            cc: mail.cc, bcc: mail.bcc, subject: mail.subject, body: mail.body,
            attachments: snapshots)
        return PreparedSend(draft: draft, mail: mail, policy: policy, attachments: files)
    }

    /// Sends exactly the prepared draft (the one the confirmation digest covers) and records the result.
    private func deliver(_ confirmationID: String, _ prepared: PreparedSend) async throws(MailServiceError)
        -> SendStatus
    {
        let failure = await transmit(prepared)
        do throws(PolicyError) {
            if let failure { return try await registry.recordFailed(confirmationID: confirmationID, error: failure) }
            return try await registry.recordSent(confirmationID: confirmationID)
        } catch {
            throw error.serviceError
        }
    }

    /// Hands exactly the prepared draft to Mail to send; nil when Mail reports it sent. Shared by sends confirmed now
    /// and scheduled sends (decision 0023).
    func transmit(_ prepared: PreparedSend) async -> MailServiceError? {
        let draft = prepared.draft
        let input = DraftInput(
            accountID: draft.mailbox.isLocal ? nil : draft.accountID,
            from: draft.mailbox.isLocal ? nil : prepared.policy.from, to: prepared.mail.to, cc: prepared.mail.cc,
            bcc: prepared.mail.bcc, subject: prepared.mail.subject,
            body: prepared.mail.body, attachmentPaths: prepared.attachments.map(\.path))
        var failure: MailServiceError?
        do throws(MailServiceError) {
            let trash = try await resolver.specialMailbox(accountID: draft.accountID, role: .trash)
            let original = try await replyOriginal(of: prepared)
            // The attachments are read again right before Mail attaches them: the digest the user confirmed covers
            // their bytes (decision 0014), so a file that changed since is not sent.
            try verifyAttachmentsUnchanged(prepared)
            let back: ComposeReadBack
            if let original {
                // A reply draft is re-sent as a reply to its original so In-Reply-To and References survive. The
                // draft body already holds the quote, and the draft's recipients replace Mail's defaults.
                back = try await bridge.composeReply(
                    to: messageRef(original), replyAll: false, body: prepared.mail.body,
                    attachmentPaths: prepared.attachments.map(\.path), disposition: .send, replacing: messageRef(draft),
                    trash: trash.map(mailboxRef), includeQuote: false,
                    recipients: (prepared.mail.to, prepared.mail.cc, prepared.mail.bcc))
            } else {
                back = try await bridge.composeNew(
                    input, disposition: .send, replacing: messageRef(draft), trash: trash.map(mailboxRef))
            }
            if back.sent != true {
                failure = .verificationFailed(id: draft.id, reason: "Mail did not report the send as successful")
            }
        } catch {
            failure = error
        }
        await refresh([draft.id])
        return failure
    }

    /// Hashes every attachment again and compares with what the confirmation digest covers. Throws `policyDenied`
    /// (via `PolicyError.attachmentChanged`) if any file's size or content differs or it can no longer be read.
    private func verifyAttachmentsUnchanged(_ prepared: PreparedSend) throws(MailServiceError) {
        for (file, snapshot) in zip(prepared.attachments, prepared.policy.attachments) {
            do throws(PolicyError) {
                let now = try AttachmentHasher.hash(path: file.path)
                guard now.size == snapshot.size, now.sha256 == snapshot.sha256 else { throw .attachmentChanged }
            } catch {
                throw error.serviceError
            }
        }
    }

    /// The indexed message a draft replies to (its `In-Reply-To`), preferring a copy in the draft's own account. Nil
    /// when the draft is not a reply or the original is not in the index; the send then goes out as a new message.
    private func replyOriginal(of prepared: PreparedSend) async throws(MailServiceError) -> ResolvedMessage? {
        guard let parent = Self.inReplyTo(prepared.mail.headers) else { return nil }
        let keys = try await resolver.messages(header: parent)
        guard let key = keys.first(where: { $0.accountID == prepared.draft.accountID }) ?? keys.first else {
            return nil
        }
        do throws(MailServiceError) {
            return try await resolver.message(id: key.id, mailboxID: nil)
        } catch {
            guard case .ambiguous(_, let candidates) = error, let first = candidates.first else { throw error }
            return try await resolver.message(id: key.id, mailboxID: first)
        }
    }

    /// The `In-Reply-To` message ID from a raw header block (unfolded, case-insensitive), without angle brackets.
    static func inReplyTo(_ headers: String) -> String? {
        let unfolded = headers.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n ", with: " ").replacingOccurrences(of: "\n\t", with: " ")
        for line in unfolded.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":"),
                line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "in-reply-to"
            else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard let open = value.firstIndex(of: "<"), let close = value[open...].firstIndex(of: ">") else {
                return value.isEmpty ? nil : value
            }
            let id = String(value[value.index(after: open)..<close])
            return id.isEmpty ? nil : id
        }
        return nil
    }

    // MARK: Organize internals

    private func organize(_ operation: WriteOperation, ids: [String], action: BatchAction)
        async throws(MailServiceError)
        -> WriteResult
    {
        guard (1...WriteResult.maxIDs).contains(ids.count) else {
            throw .invalidArgument(field: "ids", reason: "must hold 1 to \(WriteResult.maxIDs) IDs")
        }
        guard Set(ids).count == ids.count else {
            throw .invalidArgument(field: "ids", reason: "duplicate IDs")
        }
        try await callGate(operation, ids: [], [:])
        let outcomes = try await perform(action, ids: ids, hints: [:])
        if outcomes.contains(where: { $0.status == .verified || $0.status == .unverified }) { await refresh(ids) }
        return WriteResult(outcomes: outcomes)
    }

    /// One action over many IDs, each resolved and gated on its own.
    func perform(_ action: BatchAction, ids: [String], hints: [String: String]) async throws(MailServiceError)
        -> [WriteOutcome]
    {
        if !allowsUnjournaledOrganize {
            switch action {
            case .move, .archive, .trash:
                throw .policyDenied(reason: "organize journal key required; legacy batch writers must be upgraded")
            default: break
            }
        }
        let deadline = organizeNow().advanced(by: organizeWindow)
        var outcomes: [WriteOutcome] = []
        switch action {
        case .move(let to):
            let destination = try await resolver.mailbox(id: to)
            for id in ids {
                outcomes.append(
                    await organizeOne(
                        .moveMessages, id: id, mailboxID: hints[id], destination: destination, deadline: deadline,
                        action: action
                    ) {
                        (m) async throws(MailServiceError) -> WriteOutcome in
                        if m.mailbox.id == destination.id { return WriteOutcome(id: m.id, status: .unchanged) }
                        let back = try await self.bridge.moveMessage(
                            self.messageRef(m), to: self.mailboxRef(destination))
                        return WriteVerifier.moveOutcome(id: m.id, readBack: back)
                    })
            }
        case .copy(let to):
            let destination = try await resolver.mailbox(id: to)
            for id in ids {
                outcomes.append(
                    await organizeOne(
                        .copyMessages, id: id, mailboxID: hints[id], destination: destination, deadline: deadline,
                        action: action
                    ) {
                        (m) async throws(MailServiceError) -> WriteOutcome in
                        if m.mailbox.id == destination.id {
                            throw .invalidArgument(
                                field: "mailbox_id", reason: "the message is already in that mailbox")
                        }
                        let back = try await self.bridge.copyMessage(
                            self.messageRef(m), to: self.mailboxRef(destination))
                        return WriteVerifier.copyOutcome(id: m.id, readBack: back)
                    })
            }
        case .setState(let change):
            // Read, flag and junk describe the message, not one copy of it: without a mailbox, every live copy is
            // changed, so the one state search reports stays true (owner choice, 2026-11-17).
            for id in ids {
                var combinedOutcome: WriteOutcome?
                for mailboxID in await stateTargets(id: id, hint: hints[id]) {
                    let outcome = await organizeOne(
                        .setMessageState, id: id, mailboxID: mailboxID, destination: nil, deadline: deadline,
                        action: action
                    ) {
                        (m) async throws(MailServiceError) -> WriteOutcome in
                        let back = try await self.bridge.setState(self.messageRef(m), change: change)
                        return WriteVerifier.stateOutcome(id: m.id, change: change, readBack: back)
                    }
                    combinedOutcome = Self.combined(combinedOutcome, outcome)
                }
                outcomes.append(combinedOutcome ?? WriteOutcome(id: id, status: .unchanged))
            }
        case .archive:
            for id in ids {
                outcomes.append(
                    await organizeOne(
                        .archiveMessages, id: id, mailboxID: hints[id], destination: nil, deadline: deadline,
                        action: action
                    ) {
                        (m) async throws(MailServiceError) -> WriteOutcome in
                        guard
                            let archive = try await self.resolver.specialMailbox(accountID: m.accountID, role: .archive)
                        else { throw .notFound(id: "archive mailbox of account \(m.accountID)") }
                        if m.mailbox.id == archive.id { return WriteOutcome(id: m.id, status: .unchanged) }
                        let back = try await self.bridge.archiveMessage(
                            self.messageRef(m), archive: self.mailboxRef(archive))
                        return WriteVerifier.moveOutcome(id: m.id, readBack: back)
                    })
            }
        case .trash:
            for id in ids {
                outcomes.append(
                    await organizeOne(
                        .trashMessages, id: id, mailboxID: hints[id], destination: nil, deadline: deadline,
                        action: action
                    ) {
                        (m) async throws(MailServiceError) -> WriteOutcome in
                        let trash = try await self.resolver.specialMailbox(accountID: m.accountID, role: .trash)
                        if m.mailbox.role == .trash { return WriteOutcome(id: m.id, status: .unchanged) }
                        let back = try await self.bridge.trashMessage(
                            self.messageRef(m), trash: trash.map(self.mailboxRef))
                        return WriteVerifier.moveOutcome(id: m.id, readBack: back)
                    })
            }
        }
        return outcomes
    }

    /// Resolve, gate, audit, run, audit. Never throws: every failure is this ID's outcome.
    private func organizeOne(
        _ operation: WriteOperation, id: String, mailboxID: String?, destination: ResolvedMailbox?,
        deadline: ContinuousClock.Instant, action: BatchAction,
        _ work: (ResolvedMessage) async throws(MailServiceError) -> WriteOutcome
    ) async -> WriteOutcome {
        let message: ResolvedMessage
        do throws(MailServiceError) {
            message = try await resolver.message(id: id, mailboxID: mailboxID)
        } catch {
            return WriteVerifier.failedOutcome(id: id, error: error)
        }
        let accounts = Set([message.accountID] + (destination.map { [$0.accountID] } ?? [])).sorted()
        let ids = [message.id, message.mailbox.id] + (destination.map { [$0.id] } ?? [])
        do throws(MailServiceError) {
            try await authorize(operation, accounts: accounts, ids: ids)
        } catch {
            return WriteVerifier.failedOutcome(id: id, error: error)
        }
        // Re-check after each suspension, including authorization: actors are reentrant.
        // Receipts are consulted only after resolving identity and applying the policy gate.
        if let receipt = uncertainOrganize[id], receipt.action == action {
            try? await record(operation, .unverified, ids: ids, reason: Self.auditReason(for: receipt.outcome))
            return receipt.outcome
        }
        guard organizing.isEmpty, uncertainOrganize.isEmpty else {
            try? await record(operation, .failed, ids: ids)
            return WriteVerifier.failedOutcome(id: id, error: .sourceBusy)
        }
        guard !Task.isCancelled, organizeNow() < deadline else {
            try? await record(operation, .failed, ids: ids)
            return WriteVerifier.failedOutcome(id: id, error: .cancelled)
        }
        organizing.insert(id)
        defer { organizing.remove(id) }
        var outcome: WriteOutcome
        do throws(MailServiceError) {
            outcome = try await work(message)
        } catch {
            // A running Apple event cannot be recalled. Timeout/cancellation does not prove failure.
            outcome = WriteOutcome(
                id: id, status: error == .timeout || error == .cancelled ? .unverified : .failed, error: error)
        }
        if outcome.status == .unverified { uncertainOrganize[id] = (action, outcome) }
        do throws(MailServiceError) {
            try await record(
                operation, Self.auditOutcome(outcome), ids: ids, digests: [:],
                reason: Self.auditReason(for: outcome))
        } catch {
            // The write was applied; say so rather than report a clean result with no audit record.
            if outcome.status == .verified || outcome.status == .unverified {
                outcome = WriteOutcome(
                    id: id, status: .unverified,
                    error: .internalError(reason: "write applied; audit log unavailable"))
                uncertainOrganize[id] = (action, outcome)
            }
        }
        return outcome
    }

    // MARK: Plan internals

    private func matches(query: String) async throws(MailServiceError) -> [MessageSummary] {
        var found: [MessageSummary] = []
        var cursor: String?
        repeat {
            let page = try await reader.search(
                SearchRequest(query: query, limit: SearchRequest.maxLimit, cursor: cursor, sort: .oldest))
            found += page.items
            guard found.count <= BatchPlan.maxMessages else {
                throw .invalidArgument(
                    field: "query", reason: "matches more than \(BatchPlan.maxMessages) messages; narrow the query")
            }
            cursor = page.nextCursor
        } while cursor != nil
        return found
    }

    /// SHA-256 over the canonical encoding of the match count and, in message ID order, each message's ID, mailbox
    /// IDs (sorted) and flags. Explicit fields, fixed order, `CanonicalSerializer` only.
    static func snapshotDigest(_ messages: [MessageSummary]) throws(MailServiceError) -> String {
        var fields = ["p1", String(messages.count)]
        for message in messages.sorted(by: { $0.id < $1.id }) {
            fields.append(message.id)
            fields.append(message.mailboxIDs.sorted().joined(separator: ","))
            fields.append(message.flags.read ? "1" : "0")
            fields.append(message.flags.flagged ? "1" : "0")
            fields.append(message.flags.flagColor.map(String.init) ?? "-")
            fields.append(message.flags.junk ? "1" : "0")
        }
        let bytes: [UInt8]
        do {
            bytes = try CanonicalSerializer.serialize(fields)
        } catch {
            throw .internalError(reason: "plan digest unavailable")
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Worst of two outcomes for one message across passes.
    /// The copies a state change goes to: the named mailbox; else the only copy; else every copy outside Trash (every
    /// copy when all are in Trash). `[nil]` lets `organizeOne` resolve and report a message it can't find.
    private func stateTargets(id: String, hint: String?) async -> [String?] {
        if let hint { return [hint] }
        let resolved: ResolvedMessage
        do throws(MailServiceError) {
            resolved = try await resolver.message(id: id, mailboxID: nil)
            return [resolved.mailbox.id]
        } catch {
            guard case .ambiguous(_, let candidates) = error else { return [nil] }
            var live: [String] = []
            for candidate in candidates {
                let role = try? await resolver.mailbox(id: candidate).role
                if role != .trash { live.append(candidate) }
            }
            return live.isEmpty ? candidates : live
        }
    }

    static func combined(_ earlier: WriteOutcome?, _ next: WriteOutcome) -> WriteOutcome {
        guard let earlier else { return next }
        func rank(_ status: WriteOutcome.Status) -> Int {
            switch status {
            case .unchanged: 0
            case .verified: 1
            case .unverified: 2
            case .failed: 3
            }
        }
        return rank(next.status) >= rank(earlier.status) ? next : earlier
    }

    // MARK: Draft internals

    /// Checks a saved draft against what was asked, refreshes the index and builds the result.
    private func finishDraft(
        _ back: ComposeReadBack, _ expectation: DraftExpectation, accountID: String?, replaced: Bool
    ) async throws(MailServiceError) -> (DraftResult, AuditOutcome, [String]) {
        guard let snapshot = back.draft else { throw .internalError(reason: "saved draft missing from result") }
        await refresh([])
        guard let header = snapshot.messageIDHeader, !header.isEmpty else {
            throw .verificationFailed(id: "draft", reason: "Mail reported no Message-ID for the saved draft")
        }
        let verification = DraftVerifier.verify(expectation, against: snapshot)
        guard verification.allMatch else {
            throw .verificationFailed(id: header, reason: "read-back differs: \(Self.mismatches(verification))")
        }
        if replaced, back.replacedDraftDiscarded != true {
            throw .verificationFailed(id: header, reason: "the previous draft was not moved to Trash")
        }
        let summary = try await summary(of: snapshot, header: header, accountID: accountID)
        return (DraftResult(draft: summary, verification: verification), .verified, [summary.id])
    }

    /// The saved draft as the index reports it. A draft the index has not seen yet (the sync lags) is described from
    /// what Mail reported, with the ID derived the way the index derives it (0004).
    private func summary(of snapshot: MailDraft, header: String, accountID: String?) async throws(MailServiceError)
        -> MessageSummary
    {
        let keys = try await resolver.messages(header: header)
        let indexed = accountID.map { id in keys.first { $0.accountID == id } } ?? (keys.count == 1 ? keys.first : nil)
        if let indexed {
            return try await reader.getMessage(id: indexed.id, mailboxID: nil, format: .text).summary
        }
        let account: String
        if let accountID {
            account = accountID
        } else {
            let accounts = try await reader.listAccounts()
            guard accounts.count == 1, let only = accounts.first else {
                throw .verificationFailed(
                    id: header, reason: "the saved draft is not in the index yet and its account is unknown")
            }
            account = only.id
        }
        let id: MessageID
        do {
            id = try MessageID(accountID: account, messageIDHeader: header, fallbackHeaders: nil)
        } catch {
            throw .internalError(reason: "message ID unavailable")
        }
        return MessageSummary(
            id: id.rawValue, threadID: nil, accountID: account, mailboxIDs: [], from: Self.address(snapshot.sender),
            to: snapshot.to, subject: UntrustedText(snapshot.subject), snippet: nil, dateReceived: clock.now(),
            flags: MessageFlags(read: true, flagged: false, flagColor: nil, junk: false),
            hasAttachments: !snapshot.attachmentNames.isEmpty)
    }

    private func attachmentNames(of message: ResolvedMessage) async throws(MailServiceError) -> [String] {
        try await reader.getMessage(id: message.id, mailboxID: nil, format: .text).attachments.compactMap {
            $0.filename?.text
        }
    }

    private func validated(_ paths: [String]) throws(MailServiceError) -> [ValidatedAttachment] {
        let validator = AttachmentPathValidator(settings: settings)
        var files: [ValidatedAttachment] = []
        for path in paths {
            do throws(PolicyError) {
                files.append(try validator.validate(path))
            } catch {
                throw error.serviceError
            }
        }
        return files
    }

    /// Attachments Mail reports by name only, found directly in the attachment folder and checked like any path.
    private func attachmentFiles(named names: [String]) throws(MailServiceError) -> [ValidatedAttachment] {
        var paths: [String] = []
        for name in names {
            guard !name.isEmpty, !name.contains("/") else {
                throw .policyDenied(reason: "attachment name cannot be matched to the attachment folder")
            }
            paths.append((settings.attachmentFolder as NSString).appendingPathComponent(name))
        }
        let files = try validated(paths)
        for (name, file) in zip(names, files) where file.name != name {
            throw .policyDenied(reason: "attachment name cannot be matched to the attachment folder")
        }
        return files
    }

    // MARK: Policy, audit and mapping

    /// Gate, audit the attempt, run, audit the result. A thrown error is audited as failed (denied for
    /// `policyDenied`, which includes rejected attachment paths) and rethrown.
    private func guarded<T: Sendable>(
        _ operation: WriteOperation, accounts: [String], ids: [String], _ digests: [AuditDigestField: String],
        _ body: () async throws(MailServiceError) -> (T, AuditOutcome, [String])
    ) async throws(MailServiceError) -> T {
        try await authorize(operation, accounts: accounts, ids: ids, digests)
        let result: (T, AuditOutcome, [String])
        do throws(MailServiceError) {
            result = try await body()
        } catch {
            await settleFailure(operation, error, ids: ids, digests)
            throw error
        }
        try await record(operation, result.1, ids: result.2, digests: digests, reason: nil)
        return result.0
    }

    func decide(_ operation: WriteOperation, _ accounts: [String]) -> DenyReason? {
        if case .deny(let reason) = gate.decide(WriteRequest(operation: operation, accountIDs: accounts)) {
            return reason
        }
        return nil
    }

    /// Gate for one attempt. Denied attempts are audited, then refused; allowed attempts are audited before they run.
    func authorize(
        _ operation: WriteOperation, accounts: [String], ids: [String], _ digests: [AuditDigestField: String] = [:]
    ) async throws(MailServiceError) {
        if operation.kind != .query, !allowsUnjournaledOrganize {
            try validateJournalOwnership()
            guard let timedActions else { throw .policyDenied(reason: "durable write journal unavailable") }
            if try await timedActions.organizeHasHolds(excluding: MailMutationContext.operationID) { throw .sourceBusy }
        }
        if let reason = decide(operation, accounts) {
            try await record(operation, .denied, ids: ids, digests: digests, reason: Self.auditReason(reason))
            throw .policyDenied(reason: reason.rawValue)
        }
        try await record(operation, .allowed, ids: ids, digests: digests)
    }

    /// Whole-call gate for batch calls: read-only mode and a disabled send policy refuse the call; account rules are
    /// applied per ID.
    private func callGate(_ operation: WriteOperation, ids: [String], _ digests: [AuditDigestField: String])
        async throws(MailServiceError)
    {
        if let reason = decide(operation, []), reason == .readOnly || reason == .sendDisabled {
            try await record(operation, .denied, ids: ids, digests: digests, reason: Self.auditReason(reason))
            throw .policyDenied(reason: reason.rawValue)
        }
    }

    func record(
        _ operation: WriteOperation, _ outcome: AuditOutcome, ids: [String], digests: [AuditDigestField: String] = [:],
        reason: AuditReason? = nil
    ) async throws(MailServiceError) {
        do throws(PolicyError) {
            try await audit.append(
                AuditEntry(operation: operation, outcome: outcome, ids: ids, digests: digests, reason: reason))
        } catch {
            throw error.serviceError
        }
    }

    /// Audits a failure while another error is already on its way out; a failing audit write cannot replace it.
    private func settleFailure(
        _ operation: WriteOperation, _ error: MailServiceError, ids: [String],
        _ digests: [AuditDigestField: String] = [:]
    ) async {
        var outcome = AuditOutcome.failed
        var reason: AuditReason?
        switch error {
        case .policyDenied: outcome = .denied
        case .verificationFailed: reason = .verificationFailed
        default: break
        }
        try? await record(operation, outcome, ids: ids, digests: digests, reason: reason)
    }

    static func auditOutcome(_ outcome: WriteOutcome) -> AuditOutcome {
        switch outcome.status {
        case .verified: .verified
        case .unverified: .unverified
        case .failed: .failed
        case .unchanged: .unchanged
        }
    }

    static func auditReason(for outcome: WriteOutcome) -> AuditReason? {
        switch outcome.status {
        case .unverified: .verificationFailed
        default: nil
        }
    }

    static func auditReason(_ reason: DenyReason) -> AuditReason {
        switch reason {
        case .readOnly: .readOnly
        case .sendDisabled: .sendDisabled
        case .accountUnspecified: .accountUnspecified
        case .accountNotAllowed: .accountNotAllowed
        }
    }

    /// Every recipient is checked here, so a caller that skipped the MCP layer (XPC) is covered too. Lists are
    /// reported in a fixed order.
    static func checkRecipients(_ lists: [String: [Address]]) throws(MailServiceError) {
        for key in lists.keys.sorted() {
            for (index, address) in (lists[key] ?? []).enumerated() {
                if let problem = TextSafety.recipientProblem(address) {
                    throw .invalidArgument(field: "\(key)[\(index)]", reason: problem)
                }
            }
        }
    }

    /// A `from` needs an account and must look like one plain address; whether it belongs to that account is checked
    /// against Mail's account addresses in the script preflight.
    static func checkSender(from: String?, accountID: String?) throws(MailServiceError) {
        guard let from, !from.isEmpty else { return }
        guard accountID?.isEmpty == false else {
            throw .invalidArgument(field: "from", reason: "a sender address needs an account_id")
        }
        if let problem = TextSafety.recipientProblem(Address(name: nil, email: from)) {
            throw .invalidArgument(field: "from", reason: problem)
        }
    }

    static func draftDigests(_ subject: String, _ body: String, _ recipients: [Address]) throws(MailServiceError)
        -> [AuditDigestField: String]
    {
        do throws(PolicyError) {
            return [
                .subject: AuditDigest.sha256Hex(subject), .body: AuditDigest.sha256Hex(body),
                .recipients: try AuditDigest.sha256Hex(fields: recipients.map(\.email)),
            ]
        } catch {
            throw error.serviceError
        }
    }

    static func mismatches(_ verification: DraftVerification) -> String {
        var names: [String] = []
        if !verification.recipientsMatch { names.append("recipients") }
        if !verification.subjectMatches { names.append("subject") }
        if !verification.bodyDigestMatches { names.append("body") }
        if verification.threadingHeadersMatch == false { names.append("threading headers") }
        if !verification.attachmentsMatch { names.append("attachments") }
        if verification.bodyOutsideQuote == false { names.append("text placement") }
        return names.joined(separator: ", ")
    }

    /// Splits a mailbox path on `/`, Mail's hierarchy separator in mailbox URLs. A component may not be empty.
    static func components(_ path: String, field: String) throws(MailServiceError) -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, !parts.contains(where: \.isEmpty) else {
            throw .invalidArgument(field: field, reason: "must be non-empty names separated by '/'")
        }
        return parts
    }

    /// `Name <a@b.c>` or `a@b.c` as an address.
    static func address(_ text: String) -> Address? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if let open = trimmed.lastIndex(of: "<"), let close = trimmed.lastIndex(of: ">"), open < close {
            let email = String(trimmed[trimmed.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
            var name = String(trimmed[..<open]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 {
                name = String(name.dropFirst().dropLast())
            }
            return Address(name: name.isEmpty ? nil : name, email: email)
        }
        return Address(name: nil, email: trimmed)
    }

    func mailboxRef(_ mailbox: ResolvedMailbox) -> MailboxRef {
        MailboxRef(
            accountID: mailbox.isLocal ? MailboxRef.onMyMacAccountID : mailbox.accountID, path: mailbox.path,
            id: mailbox.id)
    }

    func messageRef(_ message: ResolvedMessage) -> MessageRef {
        MessageRef(
            messageIDHeader: message.messageIDHeader, mailbox: mailboxRef(message.mailbox), id: message.id)
    }

    private func mailbox(_ resolved: ResolvedMailbox, _ counts: MailboxReadBack) -> Mailbox {
        Mailbox(
            id: resolved.id, accountID: resolved.accountID, path: resolved.pathString, role: resolved.role,
            totalCount: counts.totalCount, unreadCount: counts.unreadCount)
    }
}
