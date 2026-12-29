import Foundation
import MailModel
import Synchronization

/// Completes exactly once with a value that any number of racing parties may offer.
final class OneShot<Value: Sendable>: Sendable {
    private enum State {
        case idle
        case waiting(CheckedContinuation<Value, Never>)
        case done(Value)
    }

    private let state = Mutex(State.idle)

    /// Offers a value; returns true only for the first offer.
    @discardableResult
    func complete(_ value: Value) -> Bool {
        let (won, continuation) = state.withLock { state -> (Bool, CheckedContinuation<Value, Never>?) in
            switch state {
            case .idle:
                state = .done(value)
                return (true, nil)
            case .waiting(let continuation):
                state = .done(value)
                return (true, continuation)
            case .done:
                return (false, nil)
            }
        }
        continuation?.resume(returning: value)
        return won
    }

    func wait() async -> Value {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Value? in
                switch state {
                case .done(let value): return value
                case .idle:
                    state = .waiting(continuation)
                    return nil
                case .waiting:
                    preconditionFailure("OneShot supports a single waiter")
                }
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// `MailReadService` and `MailWriteService` over an `NSXPCConnection` to an `XPCMailServer`.
///
/// Swift task cancellation sends a cancel for the request id and returns `.cancelled` at once.
/// Each call carries a deadline; the server enforces it and the client backstops it so a wedged peer
/// cannot hold a caller past the deadline plus a short grace period.
///
/// `@unchecked Sendable`: `NSXPCConnection` is not annotated `Sendable`. Safe because the connection is fully
/// configured before use and never reconfigured afterwards. Managed replacement is synchronized, and each
/// request retains its own connection. Requests only use the thread-safe proxy and invalidation entry points.
public final class XPCMailClient: MailReadService, MailWriteService, @unchecked Sendable {
    /// Time the client waits beyond the deadline for the server's own timeout reply.
    static let deadlineGrace: Duration = .milliseconds(500)

    private let connection: NSXPCConnection?
    private let connectionManager: XPCConnectionManager?
    private let configuration: XPCConfiguration

    /// Configures `connection` (interface, optional peer requirement) and resumes it.
    public init(connection: NSXPCConnection, configuration: XPCConfiguration) {
        connection.remoteObjectInterface = MailXPCInterface.make()
        configuration.applyPeerRequirement(to: connection)
        connection.resume()
        self.connection = connection
        self.connectionManager = nil
        self.configuration = configuration
    }

    public convenience init(endpoint: NSXPCListenerEndpoint, configuration: XPCConfiguration) {
        self.init(connection: NSXPCConnection(listenerEndpoint: endpoint), configuration: configuration)
    }

    /// Reconnects future requests after permanent connection invalidation. Never retries an in-flight request.
    public init(configuration: XPCConfiguration, connectionFactory: @escaping @Sendable () -> NSXPCConnection) {
        self.connection = nil
        self.configuration = configuration
        self.connectionManager = XPCConnectionManager(configuration: configuration, factory: connectionFactory)
    }

    public func invalidate() {
        connectionManager?.close()
        connection?.invalidate()
    }

    // MARK: MailReadService

    public func listAccounts() async throws(MailServiceError) -> [Account] {
        try await perform(.listAccounts, EmptyArguments())
    }

    public func listMailboxes(accountID: String?) async throws(MailServiceError) -> [Mailbox] {
        try await perform(.listMailboxes, ListMailboxesArguments(accountID: accountID))
    }

    public func search(_ request: SearchRequest) async throws(MailServiceError) -> SearchPage {
        try await perform(.search, request)
    }

    public func getMessage(id: String, mailboxID: String?, format: MessageFormat) async throws(MailServiceError)
        -> MessageDetail
    {
        try await perform(.getMessage, GetMessageArguments(id: id, mailboxID: mailboxID, format: format))
    }

    public func getMessages(ids: [String]) async throws(MailServiceError) -> [MessageDetail] {
        try await perform(.getMessages, GetMessagesArguments(ids: ids))
    }

    public func getThread(id: String) async throws(MailServiceError) -> ThreadDetail {
        try await perform(.getThread, GetThreadArguments(id: id))
    }

    public func getAttachment(messageID: String, index: Int, mode: AttachmentMode) async throws(MailServiceError)
        -> AttachmentContent
    {
        try await perform(.getAttachment, GetAttachmentArguments(messageID: messageID, index: index, mode: mode))
    }

    public func listDrafts(accountID: String?) async throws(MailServiceError) -> [MessageSummary] {
        try await perform(.listDrafts, ListDraftsArguments(accountID: accountID))
    }

    public func findAwaitingReply(_ request: AwaitingReplyRequest) async throws(MailServiceError) -> [MessageSummary] {
        try await perform(.findAwaitingReply, request)
    }

    public func listChanges(_ request: ChangesRequest) async throws(MailServiceError) -> ChangePage {
        try await perform(.listChanges, request)
    }

    public func semanticSearch(_ request: SemanticSearchRequest) async throws(MailServiceError) -> [ScoredMessage] {
        try await perform(.semanticSearch, request)
    }

    public func getThreadSummary(id: String) async throws(MailServiceError) -> ThreadSummary {
        try await perform(.getThreadSummary, GetThreadArguments(id: id))
    }

    public func searchPeople(_ request: PeopleRequest) async throws(MailServiceError) -> PeoplePage {
        try await perform(.searchPeople, request)
    }

    public func getPerson(email: String) async throws(MailServiceError) -> PersonDetail {
        try await perform(.getPerson, GetPersonArguments(email: email))
    }

    public func resolveRecipients(names: [String]) async throws(MailServiceError) -> RecipientResolutionPage {
        try await perform(.resolveRecipients, ResolveRecipientsArguments(names: names))
    }

    public func listSubscriptions(_ request: SubscriptionsRequest) async throws(MailServiceError) -> [Subscription] {
        try await perform(.listSubscriptions, request)
    }

    public func listInvites(_ request: InvitesRequest) async throws(MailServiceError) -> [InviteSummary] {
        try await perform(.listInvites, request)
    }

    public func getInvite(messageID: String) async throws(MailServiceError) -> InviteDetail {
        try await perform(.getInvite, IDArguments(id: messageID))
    }

    public func checkInvite(messageID: String) async throws(MailServiceError) -> InviteCheck {
        try await perform(.checkInvite, IDArguments(id: messageID))
    }

    public func status() async throws(MailServiceError) -> ServerStatus {
        try await perform(.status, EmptyArguments())
    }

    // MARK: MailWriteService

    public func createDraft(_ input: DraftInput) async throws(MailServiceError) -> DraftResult {
        try await perform(.createDraft, input)
    }

    public func updateDraft(id: String, patch: DraftPatch) async throws(MailServiceError) -> DraftResult {
        try await perform(.updateDraft, UpdateDraftArguments(id: id, patch: patch))
    }

    public func createReplyDraft(
        messageID: String, mailboxID: String?, replyAll: Bool, body: String, attachmentPaths: [String],
        signature: String?
    ) async throws(MailServiceError) -> DraftResult {
        try await perform(
            .createReplyDraft,
            CreateReplyDraftArguments(
                messageID: messageID, mailboxID: mailboxID, replyAll: replyAll, body: body,
                attachmentPaths: attachmentPaths, signature: signature))
    }

    public func createForwardDraft(
        messageID: String, mailboxID: String?, to: [Address], body: String, includeAttachments: Bool,
        signature: String?
    ) async throws(MailServiceError) -> DraftResult {
        try await perform(
            .createForwardDraft,
            CreateForwardDraftArguments(
                messageID: messageID, mailboxID: mailboxID, to: to, body: body, includeAttachments: includeAttachments,
                signature: signature))
    }

    public func createRedirectDraft(messageID: String, mailboxID: String?, to: [Address]) async throws(MailServiceError)
        -> DraftResult
    {
        try await perform(
            .createRedirectDraft, CreateRedirectDraftArguments(messageID: messageID, mailboxID: mailboxID, to: to))
    }

    public func discardDraft(id: String) async throws(MailServiceError) -> WriteOutcome {
        try await perform(.discardDraft, IDArguments(id: id))
    }

    public func moveMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult {
        try await perform(.moveMessages, MoveCopyArguments(ids: ids, toMailboxID: toMailboxID))
    }

    public func copyMessages(ids: [String], toMailboxID: String) async throws(MailServiceError) -> WriteResult {
        try await perform(.copyMessages, MoveCopyArguments(ids: ids, toMailboxID: toMailboxID))
    }

    public func setMessageState(ids: [String], change: MessageStateChange) async throws(MailServiceError)
        -> WriteResult
    {
        try await perform(.setMessageState, SetMessageStateArguments(ids: ids, change: change))
    }

    public func organizeMessages(_ request: OrganizeRequest) async throws(MailServiceError) -> OrganizeReceipt {
        try await perform(.organizeMessages, request)
    }
    public func pendingOrganize() async throws(MailServiceError) -> [OrganizeReceipt] {
        try await perform(.pendingOrganize, EmptyArguments())
    }
    public func organizeStatus(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        try await perform(.organizeStatus, IDArguments(id: key))
    }
    public func resumeOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        try await perform(.resumeOrganize, IDArguments(id: key))
    }
    public func cancelOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        try await perform(.cancelOrganize, IDArguments(id: key))
    }
    public func reconcileOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        try await perform(.reconcileOrganize, IDArguments(id: key))
    }

    public func archiveMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        try await perform(.archiveMessages, IDsArguments(ids: ids))
    }

    public func trashMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        try await perform(.trashMessages, IDsArguments(ids: ids))
    }

    public func planBatch(query: String, actions: [BatchAction]) async throws(MailServiceError) -> BatchPlan {
        try await perform(.planBatch, PlanBatchArguments(query: query, actions: actions))
    }

    public func applyPlan(id: String) async throws(MailServiceError) -> WriteResult {
        try await perform(.applyPlan, IDArguments(id: id))
    }

    public func createMailbox(accountID: String, path: String) async throws(MailServiceError) -> Mailbox {
        try await perform(.createMailbox, CreateMailboxArguments(accountID: accountID, path: path))
    }

    public func renameMailbox(id: String, newPath: String) async throws(MailServiceError) -> Mailbox {
        try await perform(.renameMailbox, RenameMailboxArguments(id: id, newPath: newPath))
    }

    public func deleteMailbox(id: String) async throws(MailServiceError) -> WriteOutcome {
        try await perform(.deleteMailbox, IDArguments(id: id))
    }

    public func requestSend(draftID: String) async throws(MailServiceError) -> SendStatus {
        try await perform(.requestSend, RequestSendArguments(draftID: draftID))
    }

    public func sendStatus(confirmationID: String) async throws(MailServiceError) -> SendStatus {
        try await perform(.getSendStatus, SendStatusArguments(confirmationID: confirmationID))
    }

    public func listRules() async throws(MailServiceError) -> [MailRule] {
        try await perform(.listRules, EmptyArguments())
    }

    public func requestRuleChange(_ request: RuleChangeRequest) async throws(MailServiceError) -> RuleChangeStatus {
        try await perform(.requestRuleChange, request)
    }

    public func ruleChangeStatus(confirmationID: String) async throws(MailServiceError) -> RuleChangeStatus {
        try await perform(.getRuleChangeStatus, SendStatusArguments(confirmationID: confirmationID))
    }

    public func setFollowUp(_ request: FollowUpRequest) async throws(MailServiceError) -> FollowUp {
        try await perform(.setFollowUp, request)
    }

    public func listFollowUps() async throws(MailServiceError) -> FollowUpList {
        try await perform(.listFollowUps, EmptyArguments())
    }

    public func cancelFollowUp(id: String) async throws(MailServiceError) -> WriteOutcome {
        try await perform(.cancelFollowUp, IDArguments(id: id))
    }

    public func requestSnooze(_ request: SnoozeRequest) async throws(MailServiceError) -> SnoozeStatus {
        try await perform(.requestSnooze, request)
    }

    public func snoozeStatus(confirmationID: String) async throws(MailServiceError) -> SnoozeStatus {
        try await perform(.getSnoozeStatus, SendStatusArguments(confirmationID: confirmationID))
    }

    public func listSnoozed() async throws(MailServiceError) -> [SnoozedMessage] {
        try await perform(.listSnoozed, EmptyArguments())
    }

    public func unsnoozeMessages(ids: [String]) async throws(MailServiceError) -> WriteResult {
        try await perform(.unsnoozeMessages, IDsArguments(ids: ids))
    }

    public func listSignatures() async throws(MailServiceError) -> [MailSignature] {
        try await perform(.listSignatures, EmptyArguments())
    }

    public func listTemplates() async throws(MailServiceError) -> [MailTemplate] {
        try await perform(.listTemplates, EmptyArguments())
    }

    public func saveTemplate(_ input: TemplateInput) async throws(MailServiceError) -> MailTemplate {
        try await perform(.saveTemplate, input)
    }

    public func deleteTemplate(name: String) async throws(MailServiceError) -> WriteOutcome {
        try await perform(.deleteTemplate, NameArguments(name: name))
    }

    public func createDraftFromTemplate(_ request: TemplateDraftRequest) async throws(MailServiceError) -> DraftResult {
        try await perform(.createDraftFromTemplate, request)
    }

    public func scheduleSend(draftID: String, at: Date) async throws(MailServiceError) -> ScheduledSend {
        try await perform(.scheduleSend, ScheduleSendArguments(draftID: draftID, at: at))
    }

    public func scheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend {
        try await perform(.getScheduledSend, IDArguments(id: id))
    }

    public func listScheduledSends() async throws(MailServiceError) -> [ScheduledSend] {
        try await perform(.listScheduledSends, EmptyArguments())
    }

    public func cancelScheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend {
        try await perform(.cancelScheduledSend, IDArguments(id: id))
    }

    public func triageInbox(_ request: TriageRequest) async throws(MailServiceError) -> TriageResult {
        try await perform(.triageInbox, request)
    }

    public func listCleanups() async throws(MailServiceError) -> [Cleanup] {
        try await perform(.listCleanups, EmptyArguments())
    }

    public func previewCleanup(_ definition: CleanupDefinition) async throws(MailServiceError) -> CleanupPreview {
        try await perform(.previewCleanup, definition)
    }

    public func requestCleanupChange(_ request: CleanupChangeRequest) async throws(MailServiceError)
        -> CleanupChangeStatus
    {
        try await perform(.requestCleanupChange, request)
    }

    public func cleanupChangeStatus(confirmationID: String) async throws(MailServiceError) -> CleanupChangeStatus {
        try await perform(.getCleanupChangeStatus, IDArguments(id: confirmationID))
    }

    public func runCleanup(id: String) async throws(MailServiceError) -> CleanupRun {
        try await perform(.runCleanup, IDArguments(id: id))
    }

    public func reviewCleanups(period: CleanupPeriod, cleanupID: String?) async throws(MailServiceError)
        -> CleanupReview
    {
        try await perform(.reviewCleanups, ReviewCleanupsArguments(period: period, cleanupID: cleanupID))
    }

    public func restoreCleanupMessages(runID: String?, messageIDs: [String]) async throws(MailServiceError)
        -> WriteResult
    {
        try await perform(.restoreCleanupMessages, RestoreCleanupArguments(runID: runID, messageIDs: messageIDs))
    }

    // MARK: Transport

    /// Follow-up calls may wait on Reminders' first-use prompt (decision 0022), and `check_invite` on Calendar's
    /// (0025), so they get longer than the default.
    static func timeout(for method: XPCMethod, default fallback: Duration) -> Duration {
        switch method {
        case .setFollowUp, .cancelFollowUp, .checkInvite, .organizeMessages, .resumeOrganize, .reconcileOrganize,
            .moveMessages, .copyMessages, .setMessageState, .archiveMessages, .trashMessages, .applyPlan, .runCleanup,
            .restoreCleanupMessages:
            max(fallback, .seconds(120))
        default: fallback
        }
    }

    private func perform<Arguments: Encodable & Sendable, Output: Decodable & Sendable>(
        _ method: XPCMethod, _ arguments: Arguments
    ) async throws(MailServiceError) -> Output {
        if Task.isCancelled { throw .cancelled }
        let requestID = UUID().uuidString
        let timeout = Self.timeout(for: method, default: configuration.defaultTimeout)
        let request: Data
        do throws(XPCRefusal) {
            let payload = try XPCCodec.encodePayload(arguments)
            request = try XPCCodec.encodeRequest(
                XPCRequestEnvelope(
                    requestID: requestID, method: method.rawValue,
                    deadlineUnixMillis: XPCMailServer.deadline(after: timeout, from: XPCMailServer.nowMillis()),
                    payload: payload))
        } catch {
            throw Self.serviceError(for: error)
        }

        let connection: NSXPCConnection
        if let manager = connectionManager {
            connection = try manager.connection()
        } else if let existing = self.connection {
            connection = existing
        } else {
            throw .internalError(reason: "xpc connection unavailable")
        }
        let shot = OneShot<Result<Data, MailServiceError>>()
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
            shot.complete(.failure(.internalError(reason: "xpc connection lost")))
        }
        guard let remote = proxy as? any MailXPCProtocol else {
            throw .internalError(reason: "xpc proxy unavailable")
        }

        let backstop = Task {
            do { try await Task.sleep(for: timeout + Self.deadlineGrace) } catch { return }
            shot.complete(.failure(.timeout))
        }
        remote.call(request) { reply in
            shot.complete(Self.interpret(reply, requestID: requestID))
        }
        let result = await withTaskCancellationHandler {
            await shot.wait()
        } onCancel: {
            if shot.complete(.failure(.cancelled)) { remote.cancel(requestID: requestID) }
        }
        backstop.cancel()

        let payload: Data
        switch result {
        case .success(let data): payload = data
        case .failure(let error): throw error
        }
        do throws(XPCRefusal) { return try XPCCodec.decodePayload(Output.self, from: payload) } catch {
            throw Self.serviceError(for: error)
        }
    }

    private static func interpret(_ reply: Data, requestID: String) -> Result<Data, MailServiceError> {
        let response: XPCResponseEnvelope
        do throws(XPCRefusal) { response = try XPCCodec.decodeResponse(reply) } catch {
            return .failure(serviceError(for: error))
        }
        switch response.outcome {
        case .refusal(let refusal):
            guard response.requestID == requestID || response.requestID.isEmpty else {
                return .failure(.internalError(reason: "xpc response for another request"))
            }
            return .failure(serviceError(for: refusal))
        case .success(let payload):
            guard response.requestID == requestID else {
                return .failure(.internalError(reason: "xpc response for another request"))
            }
            return .success(payload)
        case .serviceError(let error):
            guard response.requestID == requestID else {
                return .failure(.internalError(reason: "xpc response for another request"))
            }
            return .failure(error)
        }
    }

    /// Refusals are protocol faults, not mail conditions; an oversize request is the caller's argument.
    static func serviceError(for refusal: XPCRefusal) -> MailServiceError {
        switch refusal {
        case .messageTooLarge(let limit):
            return .invalidArgument(field: "request", reason: "exceeds \(limit) bytes")
        case .responseTooLarge(let limit):
            return .internalError(reason: "xpc response exceeds \(limit) bytes")
        case .unsupportedVersion(let received, let supported):
            return .internalError(reason: "xpc version \(received) refused, supported \(supported)")
        case .unknownMethod(let name):
            return .internalError(reason: "xpc method refused: \(name)")
        case .malformedMessage:
            return .internalError(reason: "xpc message malformed")
        case .duplicateRequest:
            return .internalError(reason: "xpc duplicate request id")
        case .tooManyInFlight(let limit):
            return .internalError(reason: "xpc more than \(limit) requests in flight")
        }
    }
}
