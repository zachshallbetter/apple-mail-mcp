import Foundation
import MailIndex
import MailModel
import MailPolicy
import MailScripting

extension AppleMailWriteService {
    private func journalStore() async throws(MailServiceError) -> TimedActionStore {
        try validateJournalOwnership()
        guard let timedActions else { throw .policyDenied(reason: "durable organize journal unavailable") }
        if journalStartup == nil {
            let now = clock.now()
            journalStartup = Task {
                do throws(MailServiceError) {
                    try await timedActions.organizeRecover(now: now)
                    return nil
                } catch { return error }
            }
        }
        if let error = await journalStartup?.value { throw error }
        return timedActions
    }

    static func journalOperation(_ action: OrganizeRequest.Action) -> WriteOperation {
        switch action {
        case .archive: .archiveMessages
        case .move: .moveMessages
        case .trash: .trashMessages
        }
    }

    /// All identity preflight completes before reserving the batch. A failed preflight makes no Mail call.
    public func organizeMessages(_ request: OrganizeRequest) async throws(MailServiceError) -> OrganizeReceipt {
        try await prepareAndExecuteOrganize(request, hints: [:])
    }

    func prepareAndExecuteOrganize(
        _ request: OrganizeRequest, hints: [String: String], cleanupRunID: String? = nil, restoringCleanup: Bool = false
    ) async throws(MailServiceError) -> OrganizeReceipt {
        _ = try TimedActionStore.organizeRequestDigest(request)
        _ = try TimedActionStore.organizeKeyDigest(request.key)
        let store = try await journalStore()
        if let existing = try await store.organizeLookup(scope: journalScope, key: request.key, request: request) {
            try checkReceiptAccess(existing)
            return existing  // A retry is a lookup, never an implicit resume.
        }
        let operation = Self.journalOperation(request.action)
        var items: [OrganizeItemReceipt] = []
        for (ordinal, id) in request.ids.enumerated() {
            let message = try await resolver.message(id: id, mailboxID: hints[id])
            let destination: ResolvedMailbox
            if request.action == .move, let target = request.destinationID {
                destination = try await resolver.mailbox(id: target)
            } else {
                let role: MailboxRole = request.action == .archive ? .archive : .trash
                guard let found = try await resolver.specialMailbox(accountID: message.accountID, role: role) else {
                    throw .notFound(id: "destination")
                }
                destination = found
            }
            // Cross-account relocation changes canonical identity and needs its own reconciliation contract.
            guard destination.accountID == message.accountID else {
                throw .invalidArgument(field: "to_mailbox_id", reason: "journal v1 requires the same account")
            }
            try await authorize(
                operation, accounts: [message.accountID, destination.accountID],
                ids: [message.id, message.mailbox.id, destination.id])
            items.append(
                OrganizeItemReceipt(
                    ordinal: ordinal, messageID: id, accountID: message.accountID,
                    sourceID: message.mailbox.id, destinationID: destination.id,
                    destinationAccountID: destination.accountID))
        }
        if Task.isCancelled { throw .cancelled }
        let prepared = try await store.organizePrepare(
            scope: journalScope, request: request, items: items, now: clock.now(), cleanupRunID: cleanupRunID,
            restoringCleanup: restoringCleanup)
        return try await executeJournal(prepared, key: request.key, store: store)
    }

    public func organizeStatus(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        let store = try await journalStore()
        guard let receipt = try await store.organizeLookup(scope: journalScope, key: key, allowOperationID: true) else {
            throw .notFound(id: "operation")
        }
        try checkReceiptAccess(receipt)
        return receipt
    }

    public func pendingOrganize() async throws(MailServiceError) -> [OrganizeReceipt] {
        let store = try await journalStore()
        return try await store.organizePending(scope: journalScope).filter { receipt in
            (try? checkReceiptAccess(receipt)) != nil
        }
    }

    private func checkReceiptAccess(_ receipt: OrganizeReceipt) throws(MailServiceError) {
        // PolicyGate query operations intentionally skip account checks; receipts must enforce them explicitly.
        if let allowed = settings.accountAllowlist,
            receipt.accountIDs.isEmpty || !receipt.accountIDs.allSatisfy(allowed.contains)
        {
            throw .policyDenied(reason: DenyReason.accountNotAllowed.rawValue)
        }
    }

    public func cancelOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        let store = try await journalStore()
        let receipt = try await organizeStatus(key: key)
        if !receipt.expired { try await store.organizeCancelPrepared(id: receipt.operationID, now: clock.now()) }
        return try await organizeStatus(key: key)
    }

    public func resumeOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        let store = try await journalStore()
        let receipt = try await organizeStatus(key: key)
        guard !receipt.expired else { return receipt }
        return try await executeJournal(receipt, key: key, store: store)
    }

    private func executeJournal(_ receipt: OrganizeReceipt, key: String, store: TimedActionStore)
        async throws(MailServiceError) -> OrganizeReceipt
    {
        guard !receipt.expired, !receipt.items.contains(where: { $0.state == .uncertain || $0.state == .dispatching }),
            !journalRunning.contains(receipt.operationID)
        else {
            return try await organizeStatus(key: key)
        }
        journalRunning.insert(receipt.operationID)
        defer { journalRunning.remove(receipt.operationID) }
        let deadline = organizeNow().advanced(by: organizeWindow)
        do {
            try await MailMutationContext.$operationID.withValue(receipt.operationID) {
                for item in receipt.items where item.state == .prepared {
                    if Task.isCancelled || self.organizeNow() >= deadline { break }
                    // Revalidate the pinned identity; never follow an ID to a different source or role destination.
                    let message: ResolvedMessage
                    let destination: ResolvedMailbox
                    do throws(MailServiceError) {
                        message = try await self.resolver.message(id: item.messageID, mailboxID: item.sourceID)
                        destination = try await self.resolver.mailbox(id: item.destinationID)
                        guard message.accountID == item.accountID, destination.accountID == item.destinationAccountID
                        else {
                            throw .invalidArgument(field: "identity", reason: "journal identity changed")
                        }
                        try await self.authorize(
                            Self.journalOperation(receipt.action),
                            accounts: [item.accountID, item.destinationAccountID],
                            ids: [item.messageID, item.sourceID, item.destinationID])
                    } catch {
                        // Do not convert policy/busy/storage failures into a terminal identity rejection.
                        switch error {
                        case .notFound, .ambiguous, .invalidArgument:
                            try await store.organizeSettle(
                                id: receipt.operationID, ordinal: item.ordinal,
                                state: .rejected, reason: .identityChanged, now: self.clock.now())
                            continue
                        default: throw error
                        }
                    }
                    if Task.isCancelled || self.organizeNow() >= deadline { break }
                    if item.sourceID == item.destinationID {
                        let observed = try await self.bridge.inspectRelocation(
                            self.messageRef(message), destination: self.mailboxRef(destination))
                        let unique = observed.source == 1 && observed.destination == 1
                        try await store.organizeSettle(
                            id: receipt.operationID, ordinal: item.ordinal,
                            state: unique ? .unchanged : .rejected, reason: unique ? nil : .identityChanged,
                            sourceCount: observed.source, destinationCount: observed.destination, now: self.clock.now())
                        continue
                    }
                    guard
                        try await store.organizeClaim(
                            id: receipt.operationID, ordinal: item.ordinal, now: self.clock.now(),
                            bootSession: try self.journalBootSession())
                    else { break }
                    var state: OrganizeItemState = .uncertain
                    var reason: OrganizeReason? = .cancelled
                    var source: Int?
                    var target: Int?
                    var before: Int?
                    if !Task.isCancelled {
                        do throws(MailServiceError) {
                            // One dispatch only. The receipt commits before any post-write index refresh.
                            let back = try await self.bridge.moveMessage(
                                self.messageRef(message), to: self.mailboxRef(destination))
                            source = back.remainingInSource
                            target = back.destinationAfter
                            before = back.destinationBefore
                            if WriteVerifier.moveOutcome(id: item.messageID, readBack: back).status == .verified {
                                state = .verified
                                reason = nil
                            } else {
                                reason = .verificationFailed
                            }
                        } catch {
                            // Even malformed replies or errors may follow a mutation; no post-dispatch error proves rollback.
                            reason = error == .timeout ? .timeout : error == .cancelled ? .cancelled : .rejected
                        }
                    }
                    let settledState = state
                    let settledReason = reason
                    let observedSource = source
                    let observedTarget = target
                    let observedBefore = before
                    let settledAt = self.clock.now()
                    // Cancellation abandons the caller, not the durable receipt for an event already dispatched.
                    try await Task {
                        try await store.organizeSettle(
                            id: receipt.operationID, ordinal: item.ordinal, state: settledState,
                            reason: settledReason, sourceCount: observedSource, destinationCount: observedTarget,
                            destinationBefore: observedBefore, now: settledAt)
                    }.value
                    try await self.record(
                        Self.journalOperation(receipt.action), state == .verified ? .verified : .unverified,
                        ids: [item.messageID, item.sourceID, item.destinationID])
                    if state == .uncertain { break }
                }
            }
        } catch let error as MailServiceError { throw error } catch {
            throw .internalError(reason: "organize journal unavailable; query original key")
        }
        // Refresh is deliberately outside the receipt path; delayed refresh cannot discard committed receipts.
        let touched = receipt.items.map(\.messageID)
        Task { await self.refresh(touched) }
        return try await organizeStatus(key: key)
    }

    /// Reads Mail only. Recovered events also require kernel evidence of a later system boot.
    public func reconcileOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        let store = try await journalStore()
        let receipt = try await organizeStatus(key: key)
        guard !receipt.expired, !journalRunning.contains(receipt.operationID), !(await bridge.hasUnsettledExecution)
        else { return receipt }
        for item in receipt.items where item.state == .uncertain {
            if Task.isCancelled { break }
            do throws(MailServiceError) {
                let message = try await resolver.message(id: item.messageID, mailboxID: nil)
                let source = try await resolver.mailbox(id: item.sourceID)
                let destination = try await resolver.mailbox(id: item.destinationID)
                guard message.accountID == item.accountID, source.accountID == item.accountID,
                    destination.accountID == item.destinationAccountID
                else { continue }
                let ref = MessageRef(
                    messageIDHeader: message.messageIDHeader, mailbox: mailboxRef(source), id: item.messageID)
                let counts = try await bridge.inspectRelocation(ref, destination: mailboxRef(destination))
                let boot = try journalBootSession()
                let lifetimeEnded: Bool
                if item.reason == .recovered {
                    lifetimeEnded = try await store.organizeRecoveredLifetimeEnded(
                        id: receipt.operationID, ordinal: item.ordinal, bootSession: boot)
                } else {
                    lifetimeEnded = true
                }
                let canResolve = lifetimeEnded && counts.source == 0 && counts.destination == 1
                let sourceObserved =
                    item.reason == .recovered && lifetimeEnded && counts.source == 1 && counts.destination == 0
                try await store.organizeSettle(
                    id: receipt.operationID, ordinal: item.ordinal,
                    state: canResolve ? .reconciled : sourceObserved ? .rejected : .uncertain,
                    reason: sourceObserved
                        ? .sourceObserved : item.reason == .recovered && !canResolve ? .recovered : .observed,
                    sourceCount: counts.source, destinationCount: counts.destination, now: clock.now(),
                    reconciliationBoot: boot)
            } catch {
                // Missing/ambiguous identity, stale index and unavailable Mail preserve the existing hold.
                continue
            }
        }
        return try await organizeStatus(key: key)
    }
}
