import Foundation
import MailModel
import Synchronization

/// One in-flight request on the server. Finishes at most once, whichever of completion, deadline,
/// cancellation or connection loss comes first; finishing cancels the other tasks.
final class ServerCall: Sendable {
    private struct State {
        var finished = false
        var tasks: [Task<Void, Never>] = []
    }

    let requestID: String
    private let state = Mutex(State())
    private let reply: @Sendable (Data) -> Void
    private let onFinish: @Sendable (String) -> Void

    init(requestID: String, reply: @escaping @Sendable (Data) -> Void, onFinish: @escaping @Sendable (String) -> Void) {
        self.requestID = requestID
        self.reply = reply
        self.onFinish = onFinish
    }

    func attach(_ task: Task<Void, Never>) {
        let cancelNow = state.withLock { state -> Bool in
            if state.finished { return true }
            state.tasks.append(task)
            return false
        }
        if cancelNow { task.cancel() }
    }

    func finish(_ outcome: XPCResponseOutcome) {
        let tasks = state.withLock { state -> [Task<Void, Never>]? in
            guard !state.finished else { return nil }
            state.finished = true
            defer { state.tasks = [] }
            return state.tasks
        }
        guard let tasks else { return }
        for task in tasks { task.cancel() }
        onFinish(requestID)
        reply(XPCCodec.encodeResponse(requestID: requestID, outcome: outcome))
    }
}

/// A request that passed every check, with typed arguments.
enum DecodedCall: Sendable {
    case listAccounts
    case listMailboxes(accountID: String?)
    case search(SearchRequest)
    case getMessage(id: String, mailboxID: String?, format: MessageFormat)
    case getMessages(ids: [String])
    case getThread(id: String)
    case getAttachment(messageID: String, index: Int, mode: AttachmentMode)
    case listDrafts(accountID: String?)
    case findAwaitingReply(AwaitingReplyRequest)
    case listChanges(ChangesRequest)
    case semanticSearch(SemanticSearchRequest)
    case getThreadSummary(id: String)
    case searchPeople(PeopleRequest)
    case getPerson(email: String)
    case resolveRecipients(names: [String])
    case listSubscriptions(SubscriptionsRequest)
    case listInvites(InvitesRequest)
    case getInvite(messageID: String)
    case checkInvite(messageID: String)
    case status
    case write(WriteCall)

    init(method: XPCMethod, payload: Data) throws(XPCRefusal) {
        if let write = try WriteCall(method: method, payload: payload) {
            self = .write(write)
            return
        }
        switch method {
        case .listAccounts:
            _ = try XPCCodec.decodePayload(EmptyArguments.self, from: payload)
            self = .listAccounts
        case .listMailboxes:
            self = .listMailboxes(
                accountID: try XPCCodec.decodePayload(ListMailboxesArguments.self, from: payload).accountID)
        case .search:
            self = .search(try XPCCodec.decodePayload(SearchRequest.self, from: payload))
        case .getMessage:
            let a = try XPCCodec.decodePayload(GetMessageArguments.self, from: payload)
            self = .getMessage(id: a.id, mailboxID: a.mailboxID, format: a.format)
        case .getMessages:
            self = .getMessages(ids: try XPCCodec.decodePayload(GetMessagesArguments.self, from: payload).ids)
        case .getThread:
            self = .getThread(id: try XPCCodec.decodePayload(GetThreadArguments.self, from: payload).id)
        case .getAttachment:
            let a = try XPCCodec.decodePayload(GetAttachmentArguments.self, from: payload)
            self = .getAttachment(messageID: a.messageID, index: a.index, mode: a.mode)
        case .listDrafts:
            self = .listDrafts(accountID: try XPCCodec.decodePayload(ListDraftsArguments.self, from: payload).accountID)
        case .findAwaitingReply:
            self = .findAwaitingReply(try XPCCodec.decodePayload(AwaitingReplyRequest.self, from: payload))
        case .listChanges:
            self = .listChanges(try XPCCodec.decodePayload(ChangesRequest.self, from: payload))
        case .semanticSearch:
            self = .semanticSearch(try XPCCodec.decodePayload(SemanticSearchRequest.self, from: payload))
        case .getThreadSummary:
            self = .getThreadSummary(id: try XPCCodec.decodePayload(GetThreadArguments.self, from: payload).id)
        case .searchPeople:
            self = .searchPeople(try XPCCodec.decodePayload(PeopleRequest.self, from: payload))
        case .getPerson:
            self = .getPerson(email: try XPCCodec.decodePayload(GetPersonArguments.self, from: payload).email)
        case .resolveRecipients:
            self = .resolveRecipients(
                names: try XPCCodec.decodePayload(ResolveRecipientsArguments.self, from: payload).names)
        case .listSubscriptions:
            self = .listSubscriptions(try XPCCodec.decodePayload(SubscriptionsRequest.self, from: payload))
        case .listInvites:
            self = .listInvites(try XPCCodec.decodePayload(InvitesRequest.self, from: payload))
        case .getInvite:
            self = .getInvite(messageID: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .checkInvite:
            self = .checkInvite(messageID: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .status:
            _ = try XPCCodec.decodePayload(EmptyArguments.self, from: payload)
            self = .status
        case .createDraft, .updateDraft, .createReplyDraft, .createForwardDraft, .createRedirectDraft, .discardDraft,
            .organizeMessages, .pendingOrganize, .organizeStatus, .resumeOrganize, .reconcileOrganize, .cancelOrganize,
            .moveMessages, .copyMessages, .setMessageState, .archiveMessages, .trashMessages, .planBatch, .applyPlan,
            .createMailbox, .renameMailbox, .deleteMailbox, .requestSend, .getSendStatus, .listRules,
            .requestRuleChange, .getRuleChangeStatus, .setFollowUp, .listFollowUps, .cancelFollowUp, .requestSnooze,
            .getSnoozeStatus, .listSnoozed, .unsnoozeMessages, .listSignatures, .listTemplates, .saveTemplate,
            .deleteTemplate, .createDraftFromTemplate, .scheduleSend, .getScheduledSend, .listScheduledSends,
            .cancelScheduledSend, .triageInbox, .listCleanups, .previewCleanup, .requestCleanupChange,
            .getCleanupChangeStatus, .runCleanup, .reviewCleanups, .restoreCleanupMessages:
            // `WriteCall(method:payload:)` returns non-nil for every write method, so this is not reachable.
            throw .malformedMessage
        }
    }

    /// A write without a `MailWriteService` is refused as policy, never run.
    func run(on service: any MailReadService, writes: (any MailWriteService)?) async throws(MailServiceError) -> Data {
        if case .write(let call) = self {
            guard let writes else { throw .policyDenied(reason: "write operations are not enabled") }
            return try await call.run(on: writes)
        }
        return try await run(on: service)
    }

    private func run(on service: any MailReadService) async throws(MailServiceError) -> Data {
        switch self {
        case .write: throw .internalError(reason: "write call routed to read service")
        case .listAccounts: return try Self.encode(try await service.listAccounts())
        case .listMailboxes(let accountID):
            return try Self.encode(try await service.listMailboxes(accountID: accountID))
        case .search(let request): return try Self.encode(try await service.search(request))
        case .getMessage(let id, let mailboxID, let format):
            return try Self.encode(try await service.getMessage(id: id, mailboxID: mailboxID, format: format))
        case .getMessages(let ids): return try Self.encode(try await service.getMessages(ids: ids))
        case .getThread(let id): return try Self.encode(try await service.getThread(id: id))
        case .getAttachment(let messageID, let index, let mode):
            return try Self.encode(try await service.getAttachment(messageID: messageID, index: index, mode: mode))
        case .listDrafts(let accountID): return try Self.encode(try await service.listDrafts(accountID: accountID))
        case .findAwaitingReply(let request): return try Self.encode(try await service.findAwaitingReply(request))
        case .listChanges(let request): return try Self.encode(try await service.listChanges(request))
        case .semanticSearch(let request): return try Self.encode(try await service.semanticSearch(request))
        case .getThreadSummary(let id): return try Self.encode(try await service.getThreadSummary(id: id))
        case .searchPeople(let request): return try Self.encode(try await service.searchPeople(request))
        case .getPerson(let email): return try Self.encode(try await service.getPerson(email: email))
        case .resolveRecipients(let names): return try Self.encode(try await service.resolveRecipients(names: names))
        case .listSubscriptions(let request): return try Self.encode(try await service.listSubscriptions(request))
        case .listInvites(let request): return try Self.encode(try await service.listInvites(request))
        case .getInvite(let id): return try Self.encode(try await service.getInvite(messageID: id))
        case .checkInvite(let id): return try Self.encode(try await service.checkInvite(messageID: id))
        case .status: return try Self.encode(try await service.status())
        }
    }

    fileprivate static func encode<T: Encodable>(_ value: T) throws(MailServiceError) -> Data {
        do { return try XPCCodec.makeEncoder().encode(value) } catch {
            throw .internalError(reason: "response encoding failed")
        }
    }
}

/// A write request that passed every check, with typed arguments.
enum WriteCall: Sendable {
    case createDraft(DraftInput)
    case updateDraft(id: String, patch: DraftPatch)
    case createReplyDraft(
        messageID: String, mailboxID: String?, replyAll: Bool, body: String, attachmentPaths: [String],
        signature: String?)
    case createForwardDraft(
        messageID: String, mailboxID: String?, to: [Address], body: String, includeAttachments: Bool,
        signature: String?)
    case createRedirectDraft(messageID: String, mailboxID: String?, to: [Address])
    case discardDraft(id: String)
    case organizeMessages(OrganizeRequest)
    case pendingOrganize
    case organizeStatus(key: String)
    case resumeOrganize(key: String)
    case cancelOrganize(key: String)
    case reconcileOrganize(key: String)
    case moveMessages(ids: [String], toMailboxID: String)
    case copyMessages(ids: [String], toMailboxID: String)
    case setMessageState(ids: [String], change: MessageStateChange)
    case archiveMessages(ids: [String])
    case trashMessages(ids: [String])
    case planBatch(query: String, actions: [BatchAction])
    case applyPlan(id: String)
    case createMailbox(accountID: String, path: String)
    case renameMailbox(id: String, newPath: String)
    case deleteMailbox(id: String)
    case requestSend(draftID: String)
    case sendStatus(confirmationID: String)
    case listRules
    case requestRuleChange(RuleChangeRequest)
    case ruleChangeStatus(confirmationID: String)
    case setFollowUp(FollowUpRequest)
    case listFollowUps
    case cancelFollowUp(id: String)
    case requestSnooze(SnoozeRequest)
    case snoozeStatus(confirmationID: String)
    case listSnoozed
    case unsnoozeMessages(ids: [String])
    case listSignatures
    case listTemplates
    case saveTemplate(TemplateInput)
    case deleteTemplate(name: String)
    case createDraftFromTemplate(TemplateDraftRequest)
    case scheduleSend(draftID: String, at: Date)
    case scheduledSend(id: String)
    case listScheduledSends
    case cancelScheduledSend(id: String)
    case triageInbox(TriageRequest)
    case listCleanups
    case previewCleanup(CleanupDefinition)
    case requestCleanupChange(CleanupChangeRequest)
    case cleanupChangeStatus(confirmationID: String)
    case runCleanup(id: String)
    case reviewCleanups(period: CleanupPeriod, cleanupID: String?)
    case restoreCleanupMessages(runID: String?, messageIDs: [String])

    /// Nil when `method` is a read method.
    init?(method: XPCMethod, payload: Data) throws(XPCRefusal) {
        switch method {
        case .listAccounts, .listMailboxes, .search, .getMessage, .getMessages, .getThread, .getAttachment,
            .listDrafts, .findAwaitingReply, .listChanges, .semanticSearch, .getThreadSummary, .searchPeople,
            .getPerson, .resolveRecipients, .listSubscriptions, .listInvites, .getInvite, .checkInvite, .status:
            return nil
        case .createDraft:
            self = .createDraft(try XPCCodec.decodePayload(DraftInput.self, from: payload))
        case .updateDraft:
            let a = try XPCCodec.decodePayload(UpdateDraftArguments.self, from: payload)
            self = .updateDraft(id: a.id, patch: a.patch)
        case .createReplyDraft:
            let a = try XPCCodec.decodePayload(CreateReplyDraftArguments.self, from: payload)
            self = .createReplyDraft(
                messageID: a.messageID, mailboxID: a.mailboxID, replyAll: a.replyAll, body: a.body,
                attachmentPaths: a.attachmentPaths, signature: a.signature)
        case .createForwardDraft:
            let a = try XPCCodec.decodePayload(CreateForwardDraftArguments.self, from: payload)
            self = .createForwardDraft(
                messageID: a.messageID, mailboxID: a.mailboxID, to: a.to, body: a.body,
                includeAttachments: a.includeAttachments, signature: a.signature)
        case .createRedirectDraft:
            let a = try XPCCodec.decodePayload(CreateRedirectDraftArguments.self, from: payload)
            self = .createRedirectDraft(messageID: a.messageID, mailboxID: a.mailboxID, to: a.to)
        case .discardDraft:
            self = .discardDraft(id: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .organizeMessages:
            self = .organizeMessages(try XPCCodec.decodePayload(OrganizeRequest.self, from: payload))
        case .pendingOrganize:
            _ = try XPCCodec.decodePayload(EmptyArguments.self, from: payload)
            self = .pendingOrganize
        case .organizeStatus:
            self = .organizeStatus(key: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .resumeOrganize:
            self = .resumeOrganize(key: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .cancelOrganize:
            self = .cancelOrganize(key: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .reconcileOrganize:
            self = .reconcileOrganize(key: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .moveMessages:
            let a = try XPCCodec.decodePayload(MoveCopyArguments.self, from: payload)
            self = .moveMessages(ids: a.ids, toMailboxID: a.toMailboxID)
        case .copyMessages:
            let a = try XPCCodec.decodePayload(MoveCopyArguments.self, from: payload)
            self = .copyMessages(ids: a.ids, toMailboxID: a.toMailboxID)
        case .setMessageState:
            let a = try XPCCodec.decodePayload(SetMessageStateArguments.self, from: payload)
            self = .setMessageState(ids: a.ids, change: a.change)
        case .archiveMessages:
            self = .archiveMessages(ids: try XPCCodec.decodePayload(IDsArguments.self, from: payload).ids)
        case .trashMessages:
            self = .trashMessages(ids: try XPCCodec.decodePayload(IDsArguments.self, from: payload).ids)
        case .planBatch:
            let a = try XPCCodec.decodePayload(PlanBatchArguments.self, from: payload)
            self = .planBatch(query: a.query, actions: a.actions)
        case .applyPlan:
            self = .applyPlan(id: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .createMailbox:
            let a = try XPCCodec.decodePayload(CreateMailboxArguments.self, from: payload)
            self = .createMailbox(accountID: a.accountID, path: a.path)
        case .renameMailbox:
            let a = try XPCCodec.decodePayload(RenameMailboxArguments.self, from: payload)
            self = .renameMailbox(id: a.id, newPath: a.newPath)
        case .deleteMailbox:
            self = .deleteMailbox(id: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .requestSend:
            self = .requestSend(draftID: try XPCCodec.decodePayload(RequestSendArguments.self, from: payload).draftID)
        case .getSendStatus:
            self = .sendStatus(
                confirmationID: try XPCCodec.decodePayload(SendStatusArguments.self, from: payload).confirmationID)
        case .listRules:
            _ = try XPCCodec.decodePayload(EmptyArguments.self, from: payload)
            self = .listRules
        case .requestRuleChange:
            self = .requestRuleChange(try XPCCodec.decodePayload(RuleChangeRequest.self, from: payload))
        case .getRuleChangeStatus:
            self = .ruleChangeStatus(
                confirmationID: try XPCCodec.decodePayload(SendStatusArguments.self, from: payload).confirmationID)
        case .setFollowUp:
            self = .setFollowUp(try XPCCodec.decodePayload(FollowUpRequest.self, from: payload))
        case .listFollowUps:
            _ = try XPCCodec.decodePayload(EmptyArguments.self, from: payload)
            self = .listFollowUps
        case .cancelFollowUp:
            self = .cancelFollowUp(id: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .requestSnooze:
            self = .requestSnooze(try XPCCodec.decodePayload(SnoozeRequest.self, from: payload))
        case .getSnoozeStatus:
            self = .snoozeStatus(
                confirmationID: try XPCCodec.decodePayload(SendStatusArguments.self, from: payload).confirmationID)
        case .listSnoozed:
            _ = try XPCCodec.decodePayload(EmptyArguments.self, from: payload)
            self = .listSnoozed
        case .unsnoozeMessages:
            self = .unsnoozeMessages(ids: try XPCCodec.decodePayload(IDsArguments.self, from: payload).ids)
        case .listSignatures:
            _ = try XPCCodec.decodePayload(EmptyArguments.self, from: payload)
            self = .listSignatures
        case .listTemplates:
            _ = try XPCCodec.decodePayload(EmptyArguments.self, from: payload)
            self = .listTemplates
        case .saveTemplate:
            self = .saveTemplate(try XPCCodec.decodePayload(TemplateInput.self, from: payload))
        case .deleteTemplate:
            self = .deleteTemplate(name: try XPCCodec.decodePayload(NameArguments.self, from: payload).name)
        case .createDraftFromTemplate:
            self = .createDraftFromTemplate(try XPCCodec.decodePayload(TemplateDraftRequest.self, from: payload))
        case .scheduleSend:
            let a = try XPCCodec.decodePayload(ScheduleSendArguments.self, from: payload)
            self = .scheduleSend(draftID: a.draftID, at: a.at)
        case .getScheduledSend:
            self = .scheduledSend(id: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .listScheduledSends:
            _ = try XPCCodec.decodePayload(EmptyArguments.self, from: payload)
            self = .listScheduledSends
        case .cancelScheduledSend:
            self = .cancelScheduledSend(id: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .triageInbox:
            self = .triageInbox(try XPCCodec.decodePayload(TriageRequest.self, from: payload))
        case .listCleanups:
            _ = try XPCCodec.decodePayload(EmptyArguments.self, from: payload)
            self = .listCleanups
        case .previewCleanup:
            self = .previewCleanup(try XPCCodec.decodePayload(CleanupDefinition.self, from: payload))
        case .requestCleanupChange:
            self = .requestCleanupChange(try XPCCodec.decodePayload(CleanupChangeRequest.self, from: payload))
        case .getCleanupChangeStatus:
            self = .cleanupChangeStatus(confirmationID: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .runCleanup:
            self = .runCleanup(id: try XPCCodec.decodePayload(IDArguments.self, from: payload).id)
        case .reviewCleanups:
            let a = try XPCCodec.decodePayload(ReviewCleanupsArguments.self, from: payload)
            self = .reviewCleanups(period: a.period, cleanupID: a.cleanupID)
        case .restoreCleanupMessages:
            let a = try XPCCodec.decodePayload(RestoreCleanupArguments.self, from: payload)
            self = .restoreCleanupMessages(runID: a.runID, messageIDs: a.messageIDs)
        }
    }

    func run(on service: any MailWriteService) async throws(MailServiceError) -> Data {
        switch self {
        case .createDraft(let input): return try DecodedCall.encode(try await service.createDraft(input))
        case .updateDraft(let id, let patch):
            return try DecodedCall.encode(try await service.updateDraft(id: id, patch: patch))
        case .createReplyDraft(let messageID, let mailboxID, let replyAll, let body, let attachmentPaths, let signature):
            return try DecodedCall.encode(
                try await service.createReplyDraft(
                    messageID: messageID, mailboxID: mailboxID, replyAll: replyAll, body: body,
                    attachmentPaths: attachmentPaths, signature: signature))
        case .createForwardDraft(let messageID, let mailboxID, let to, let body, let includeAttachments, let signature):
            return try DecodedCall.encode(
                try await service.createForwardDraft(
                    messageID: messageID, mailboxID: mailboxID, to: to, body: body,
                    includeAttachments: includeAttachments, signature: signature))
        case .createRedirectDraft(let messageID, let mailboxID, let to):
            return try DecodedCall.encode(
                try await service.createRedirectDraft(messageID: messageID, mailboxID: mailboxID, to: to))
        case .discardDraft(let id): return try DecodedCall.encode(try await service.discardDraft(id: id))
        case .moveMessages(let ids, let toMailboxID):
            return try DecodedCall.encode(try await service.moveMessages(ids: ids, toMailboxID: toMailboxID))
        case .copyMessages(let ids, let toMailboxID):
            return try DecodedCall.encode(try await service.copyMessages(ids: ids, toMailboxID: toMailboxID))
        case .setMessageState(let ids, let change):
            return try DecodedCall.encode(try await service.setMessageState(ids: ids, change: change))
        case .organizeMessages(let request): return try DecodedCall.encode(try await service.organizeMessages(request))
        case .pendingOrganize: return try DecodedCall.encode(try await service.pendingOrganize())
        case .organizeStatus(let key): return try DecodedCall.encode(try await service.organizeStatus(key: key))
        case .resumeOrganize(let key): return try DecodedCall.encode(try await service.resumeOrganize(key: key))
        case .cancelOrganize(let key): return try DecodedCall.encode(try await service.cancelOrganize(key: key))
        case .reconcileOrganize(let key): return try DecodedCall.encode(try await service.reconcileOrganize(key: key))
        case .archiveMessages(let ids): return try DecodedCall.encode(try await service.archiveMessages(ids: ids))
        case .trashMessages(let ids): return try DecodedCall.encode(try await service.trashMessages(ids: ids))
        case .planBatch(let query, let actions):
            return try DecodedCall.encode(try await service.planBatch(query: query, actions: actions))
        case .applyPlan(let id): return try DecodedCall.encode(try await service.applyPlan(id: id))
        case .createMailbox(let accountID, let path):
            return try DecodedCall.encode(try await service.createMailbox(accountID: accountID, path: path))
        case .renameMailbox(let id, let newPath):
            return try DecodedCall.encode(try await service.renameMailbox(id: id, newPath: newPath))
        case .deleteMailbox(let id): return try DecodedCall.encode(try await service.deleteMailbox(id: id))
        case .requestSend(let draftID): return try DecodedCall.encode(try await service.requestSend(draftID: draftID))
        case .sendStatus(let confirmationID):
            return try DecodedCall.encode(try await service.sendStatus(confirmationID: confirmationID))
        case .listRules: return try DecodedCall.encode(try await service.listRules())
        case .requestRuleChange(let request):
            return try DecodedCall.encode(try await service.requestRuleChange(request))
        case .ruleChangeStatus(let confirmationID):
            return try DecodedCall.encode(try await service.ruleChangeStatus(confirmationID: confirmationID))
        case .setFollowUp(let request): return try DecodedCall.encode(try await service.setFollowUp(request))
        case .listFollowUps: return try DecodedCall.encode(try await service.listFollowUps())
        case .cancelFollowUp(let id): return try DecodedCall.encode(try await service.cancelFollowUp(id: id))
        case .requestSnooze(let request): return try DecodedCall.encode(try await service.requestSnooze(request))
        case .snoozeStatus(let confirmationID):
            return try DecodedCall.encode(try await service.snoozeStatus(confirmationID: confirmationID))
        case .listSnoozed: return try DecodedCall.encode(try await service.listSnoozed())
        case .unsnoozeMessages(let ids): return try DecodedCall.encode(try await service.unsnoozeMessages(ids: ids))
        case .listSignatures: return try DecodedCall.encode(try await service.listSignatures())
        case .listTemplates: return try DecodedCall.encode(try await service.listTemplates())
        case .saveTemplate(let input): return try DecodedCall.encode(try await service.saveTemplate(input))
        case .deleteTemplate(let name): return try DecodedCall.encode(try await service.deleteTemplate(name: name))
        case .createDraftFromTemplate(let request):
            return try DecodedCall.encode(try await service.createDraftFromTemplate(request))
        case .scheduleSend(let draftID, let at):
            return try DecodedCall.encode(try await service.scheduleSend(draftID: draftID, at: at))
        case .scheduledSend(let id): return try DecodedCall.encode(try await service.scheduledSend(id: id))
        case .listScheduledSends: return try DecodedCall.encode(try await service.listScheduledSends())
        case .cancelScheduledSend(let id): return try DecodedCall.encode(try await service.cancelScheduledSend(id: id))
        case .triageInbox(let request): return try DecodedCall.encode(try await service.triageInbox(request))
        case .listCleanups: return try DecodedCall.encode(try await service.listCleanups())
        case .previewCleanup(let definition):
            return try DecodedCall.encode(try await service.previewCleanup(definition))
        case .requestCleanupChange(let request):
            return try DecodedCall.encode(try await service.requestCleanupChange(request))
        case .cleanupChangeStatus(let id):
            return try DecodedCall.encode(try await service.cleanupChangeStatus(confirmationID: id))
        case .runCleanup(let id): return try DecodedCall.encode(try await service.runCleanup(id: id))
        case .reviewCleanups(let period, let cleanupID):
            return try DecodedCall.encode(try await service.reviewCleanups(period: period, cleanupID: cleanupID))
        case .restoreCleanupMessages(let runID, let messageIDs):
            return try DecodedCall.encode(
                try await service.restoreCleanupMessages(runID: runID, messageIDs: messageIDs))
        }
    }
}

/// Server side of one connection: exposes a `MailReadService` through `MailXPCProtocol`.
///
/// Create one per accepted connection (`XPCMailListenerDelegate` does) so a peer can only cancel its own
/// requests and a lost connection cancels exactly its own work.
///
/// `@unchecked Sendable`: the type inherits `NSObject`, which is not `Sendable`. Safe because every stored
/// property is an immutable `let` holding a `Sendable` value, and the only mutable state (`calls`) is
/// guarded by a `Mutex`.
public final class XPCMailServer: NSObject, MailXPCProtocol, @unchecked Sendable {
    private let service: any MailReadService
    private let writeService: (any MailWriteService)?
    private let configuration: XPCConfiguration
    private let calls = Mutex<[String: ServerCall]>([:])

    /// Without a `writeService`, every write method is answered with `policyDenied`.
    public init(
        service: any MailReadService, writeService: (any MailWriteService)? = nil, configuration: XPCConfiguration
    ) {
        self.service = service
        self.writeService = writeService
        self.configuration = configuration
        super.init()
    }

    public func call(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        let envelope: XPCRequestEnvelope
        do { envelope = try XPCCodec.decodeRequest(request) } catch {
            reply(XPCCodec.encodeResponse(requestID: "", outcome: .refusal(error)))
            return
        }
        func refuse(_ refusal: XPCRefusal) {
            reply(XPCCodec.encodeResponse(requestID: envelope.requestID, outcome: .refusal(refusal)))
        }
        guard envelope.method.utf8.count <= XPCCodec.maxIdentifierLength,
            let method = XPCMethod(rawValue: envelope.method)
        else { return refuse(.unknownMethod(String(envelope.method.prefix(XPCCodec.maxIdentifierLength)))) }
        let decoded: DecodedCall
        do { decoded = try DecodedCall(method: method, payload: envelope.payload) } catch { return refuse(error) }

        let nowMillis = Self.nowMillis()
        let maxMillis = Self.millis(configuration.maxTimeout)
        let remainingMillis = Self.remainingMillis(
            deadline: envelope.deadlineUnixMillis, now: nowMillis, max: maxMillis)
        let call = ServerCall(requestID: envelope.requestID, reply: reply) { [weak self] id in
            self?.calls.withLock { _ = $0.removeValue(forKey: id) }
        }
        let admission = calls.withLock { calls -> XPCRefusal? in
            if calls[envelope.requestID] != nil { return .duplicateRequest }
            if calls.count >= configuration.maxInFlight { return .tooManyInFlight(limit: configuration.maxInFlight) }
            calls[envelope.requestID] = call
            return nil
        }
        if let admission { return refuse(admission) }
        guard remainingMillis > 0 else { return call.finish(.serviceError(.timeout)) }

        let service = self.service
        let writeService = self.writeService
        call.attach(
            Task {
                let outcome: XPCResponseOutcome
                do throws(MailServiceError) {
                    outcome = .success(payload: try await decoded.run(on: service, writes: writeService))
                } catch {
                    outcome = .serviceError(error)
                }
                call.finish(outcome)
            })
        call.attach(
            Task {
                do { try await Task.sleep(for: .milliseconds(remainingMillis)) } catch { return }
                call.finish(.serviceError(.timeout))
            })
    }

    public func cancel(requestID: String) {
        let call = calls.withLock { $0[requestID] }
        call?.finish(.serviceError(.cancelled))
    }

    /// Cancels everything in flight; called when the connection is lost.
    public func cancelAll() {
        let all = calls.withLock { Array($0.values) }
        for call in all { call.finish(.serviceError(.cancelled)) }
    }

    static func nowMillis() -> Int64 { Int64((Date.now.timeIntervalSince1970 * 1000).rounded()) }

    /// Milliseconds left until `deadline`, at most `max`, and never wrapped: a deadline so far in the past that the
    /// difference overflows is long gone (0), not a huge positive number.
    static func remainingMillis(deadline: Int64, now: Int64, max limit: Int64) -> Int64 {
        let (difference, overflow) = deadline.subtractingReportingOverflow(now)
        if overflow { return deadline < now ? 0 : limit }
        return min(difference, limit)
    }

    /// A duration in milliseconds, saturating at the ends of `Int64`.
    static func millis(_ duration: Duration) -> Int64 {
        let c = duration.components
        let (scaled, overflow) = c.seconds.multipliedReportingOverflow(by: 1000)
        if overflow { return c.seconds < 0 ? .min : .max }
        let (total, addOverflow) = scaled.addingReportingOverflow(c.attoseconds / 1_000_000_000_000_000)
        return addOverflow ? (scaled < 0 ? .min : .max) : total
    }

    /// `now` plus `duration` as a deadline, saturating.
    static func deadline(after duration: Duration, from now: Int64) -> Int64 {
        let span = millis(duration)
        let (sum, overflow) = now.addingReportingOverflow(span)
        return overflow ? (span < 0 ? .min : .max) : sum
    }
}

/// Accepts connections on an `NSXPCListener` and gives each its own `XPCMailServer`.
///
/// Keep a strong reference: `NSXPCListener.delegate` is weak.
///
/// `@unchecked Sendable`: inherits `NSObject`; all stored properties are immutable `Sendable` lets.
public final class XPCMailListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let service: any MailReadService
    private let writeService: (any MailWriteService)?
    private let configuration: XPCConfiguration

    public init(
        service: any MailReadService, writeService: (any MailWriteService)? = nil, configuration: XPCConfiguration
    ) {
        self.service = service
        self.writeService = writeService
        self.configuration = configuration
        super.init()
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let server = XPCMailServer(service: service, writeService: writeService, configuration: configuration)
        connection.exportedInterface = MailXPCInterface.make()
        connection.exportedObject = server
        configuration.applyPeerRequirement(to: connection)
        connection.invalidationHandler = { server.cancelAll() }
        connection.interruptionHandler = { server.cancelAll() }
        connection.resume()
        return true
    }
}
