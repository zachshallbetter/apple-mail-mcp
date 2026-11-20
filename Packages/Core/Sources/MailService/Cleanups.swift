import CryptoKit
import Foundation
import MailIdentity
import MailIndex
import MailModel
import MailPolicy
import MailScripting

// Standing cleanups (decision 0027). A cleanup's definition is confirmed once in the host app (0018). The agent runs
// it on a schedule through the same archive and trash paths as the organize tools, so each message is gated, moved,
// read back and audited. Every run records what it moved, for review by day, week or month and for restore.

/// One cleanup change waiting for, or finished with, the user's confirmation.
struct CleanupChangeRecord: Sendable {
    var request: CleanupChangeRequest
    var accountID: String
    var firstRunCount: Int
    var prompt: CleanupPrompt
    var state: CleanupChangeState
    var deadline: Date
    var cleanup: Cleanup?
    var error: MailServiceError?
}

extension AppleMailWriteService {
    /// Most messages one run moves; more are left for the next run.
    static let cleanupRunLimit = 500
    /// Most matches a preview or run scans.
    static let cleanupScanLimit = 5_000
    /// How often the agent runs each active cleanup.
    static let cleanupInterval: TimeInterval = 3_600
    static let maxRetainedCleanupChanges = 64

    // MARK: Reading

    public func listCleanups() async throws(MailServiceError) -> [Cleanup] {
        let store = try requireTimedActions()
        if let reason = decide(.listCleanups, []) { throw .policyDenied(reason: reason.rawValue) }
        return try await store.cleanups().filter { settings.accountAllowlist?.contains($0.accountID) ?? true }
    }

    public func previewCleanup(_ definition: CleanupDefinition) async throws(MailServiceError) -> CleanupPreview {
        _ = try requireTimedActions()
        let mailbox = try await checkedMailbox(definition)
        if let reason = decide(.previewCleanup, [mailbox.accountID]) { throw .policyDenied(reason: reason.rawValue) }
        let found = try await cleanupTargets(definition, now: clock.now())
        return CleanupPreview(
            cutoff: found.cutoff, count: found.messages.count, truncated: found.messages.count > Self.cleanupRunLimit,
            samples: Array(found.messages.prefix(CleanupPreview.maxSamples)))
    }

    // MARK: Confirmed changes

    /// Opens a confirmation for a cleanup change; nothing is saved until the user confirms it in the host app.
    public func requestCleanupChange(_ request: CleanupChangeRequest) async throws(MailServiceError)
        -> CleanupChangeStatus
    {
        let store = try requireTimedActions()
        let now = clock.now()
        var existing: Cleanup?
        if request.kind != .create {
            guard let id = request.cleanupID, let found = try await store.cleanups().first(where: { $0.id == id })
            else { throw .notFound(id: request.cleanupID ?? "cleanup") }
            existing = found
        }
        let definition: CleanupDefinition
        let accountID: String
        var count = 0
        var samples: [CleanupMessage] = []
        switch request.kind {
        case .create, .update:
            guard let given = request.definition else {
                throw .invalidArgument(field: "definition", reason: "required to create or update a cleanup")
            }
            let mailbox = try await checkedMailbox(given)
            definition = given
            accountID = mailbox.accountID
            let others = try await store.cleanups().filter { $0.id != existing?.id }
            if others.contains(where: { $0.definition.name == given.name }) {
                throw .invalidArgument(field: "name", reason: "another cleanup has this name")
            }
            let found = try await cleanupTargets(given, now: now)
            count = found.messages.count
            samples = Array(found.messages.prefix(CleanupPreview.maxSamples))
        case .delete:
            guard let existing else { throw .notFound(id: request.cleanupID ?? "cleanup") }
            definition = existing.definition
            accountID = existing.accountID
        }
        let operation = Self.cleanupOperation(request.kind)
        let confirmationID = Self.randomID(prefix: "clc_")
        if let reason = decide(operation, [accountID]) {
            try await record(operation, .denied, ids: [confirmationID], reason: Self.auditReason(reason))
            throw .policyDenied(reason: reason.rawValue)
        }
        let digest = try Self.cleanupDigest(request.kind, cleanupID: existing?.id, definition: definition, count: count)
        let expires = now.addingTimeInterval(settings.confirmationTimeout)
        let mailboxName = (try? await resolver.mailbox(id: definition.mailboxID).pathString) ?? definition.mailboxID
        let prompt = CleanupPrompt(
            confirmationID: confirmationID, digest: digest, kind: request.kind,
            name: TextSafety.displayLine(definition.name, limit: CleanupDefinition.maxNameCharacters),
            lines: Self.cleanupLines(definition, mailboxName: mailboxName), firstRunCount: count,
            samples: samples.map(Self.sampleLine), expiresAt: expires)
        try await record(operation, .pending, ids: [confirmationID], digests: [.cleanup: digest])
        cleanupChanges[confirmationID] = CleanupChangeRecord(
            request: CleanupChangeRequest(kind: request.kind, cleanupID: existing?.id, definition: definition),
            accountID: accountID, firstRunCount: count, prompt: prompt, state: .pendingConfirmation,
            deadline: expires)
        pruneCleanupChanges()
        return CleanupChangeStatus(confirmationID: confirmationID, kind: request.kind, state: .pendingConfirmation)
    }

    public func cleanupChangeStatus(confirmationID: String) async throws(MailServiceError) -> CleanupChangeStatus {
        guard var change = cleanupChanges[confirmationID] else { throw .notFound(id: confirmationID) }
        if change.state == .pendingConfirmation, clock.now() > change.deadline {
            change.state = .expired
            cleanupChanges[confirmationID] = change
            try? await record(
                Self.cleanupOperation(change.request.kind), .expired, ids: [confirmationID], reason: .deadlinePassed)
        }
        return Self.status(confirmationID, change)
    }

    /// The prompt for a pending change, for the host app; nil when it isn't pending. Not in `MailWriteService`: only
    /// the confirmation path holds the concrete service.
    public func cleanupPrompt(confirmationID: String) -> CleanupPrompt? {
        guard let change = cleanupChanges[confirmationID], change.state == .pendingConfirmation,
            clock.now() <= change.deadline
        else { return nil }
        return change.prompt
    }

    public func declineCleanupChange(confirmationID: String) async {
        guard var change = cleanupChanges[confirmationID], change.state == .pendingConfirmation else { return }
        change.state = .declined
        cleanupChanges[confirmationID] = change
        try? await record(
            Self.cleanupOperation(change.request.kind), .declined, ids: [confirmationID], reason: .userDeclined)
    }

    /// Saves a confirmed change exactly as shown. A create or update is checked again first: if what it matches has
    /// changed since the prompt, the digest differs and nothing is saved.
    @discardableResult
    public func applyCleanupChange(confirmationID: String) async -> CleanupChangeStatus? {
        guard var change = cleanupChanges[confirmationID], change.state == .pendingConfirmation,
            let store = timedActions
        else { return nil }
        let operation = Self.cleanupOperation(change.request.kind)
        let now = clock.now()
        guard now <= change.deadline else {
            change.state = .expired
            cleanupChanges[confirmationID] = change
            try? await record(operation, .expired, ids: [confirmationID], reason: .deadlinePassed)
            return Self.status(confirmationID, change)
        }
        do throws(MailServiceError) {
            let existing = try await store.cleanups().first { $0.id == change.request.cleanupID }
            switch change.request.kind {
            case .delete:
                guard let existing, try await store.removeCleanup(id: existing.id) else {
                    throw .notFound(id: change.request.cleanupID ?? "cleanup")
                }
            case .create, .update:
                guard let definition = change.request.definition else {
                    throw .internalError(reason: "cleanup change without a definition")
                }
                if change.request.kind == .update, existing == nil {
                    throw .notFound(id: change.request.cleanupID ?? "cleanup")
                }
                _ = try await checkedMailbox(definition)
                let count = try await cleanupTargets(definition, now: now).messages.count
                let digest = try Self.cleanupDigest(
                    change.request.kind, cleanupID: existing?.id, definition: definition, count: count)
                guard digest == change.prompt.digest else {
                    throw .policyDenied(reason: "the cleanup now matches different mail than you were shown; ask again")
                }
                let saved = Cleanup(
                    id: existing?.id ?? Self.randomID(prefix: "cln_"), definition: definition,
                    accountID: change.accountID, state: .active, confirmedCount: count,
                    createdAt: existing?.createdAt ?? now, updatedAt: now, lastRunAt: existing?.lastRunAt,
                    lastRunMoved: existing?.lastRunMoved)
                try await store.saveCleanup(saved)
                change.cleanup = saved
            }
            change.state = .applied
            try? await record(
                operation, .verified, ids: [confirmationID] + (change.cleanup.map { [$0.id] } ?? []),
                digests: [.cleanup: change.prompt.digest])
        } catch {
            change.state = .failed
            change.error = error
            try? await record(operation, .failed, ids: [confirmationID], reason: .verificationFailed)
        }
        cleanupChanges[confirmationID] = change
        return Self.status(confirmationID, change)
    }

    // MARK: Running

    public func runCleanup(id: String) async throws(MailServiceError) -> CleanupRun {
        let store = try requireTimedActions()
        guard let cleanup = try await store.cleanups().first(where: { $0.id == id }) else { throw .notFound(id: id) }
        if let reason = decide(.runCleanup, [cleanup.accountID]) {
            try await record(.runCleanup, .denied, ids: [id], reason: Self.auditReason(reason))
            throw .policyDenied(reason: reason.rawValue)
        }
        return try await run(cleanup, operation: .runCleanup)
    }

    /// Runs every active cleanup that hasn't run in the last hour. Called by the agent's timer; a cleanup that can't
    /// run now (read-only, outside the allowlist, paused) is skipped without error.
    @discardableResult
    public func runDueCleanups() async -> [CleanupRun] {
        guard let store = timedActions, let all = try? await store.cleanups() else { return [] }
        let now = clock.now()
        var runs: [CleanupRun] = []
        for cleanup in all where cleanup.state == .active {
            if let last = cleanup.lastRunAt, now.timeIntervalSince(last) < Self.cleanupInterval { continue }
            if decide(.runScheduledCleanup, [cleanup.accountID]) != nil { continue }
            if let run = try? await run(cleanup, operation: .runScheduledCleanup) { runs.append(run) }
        }
        return runs
    }

    private func run(_ cleanup: Cleanup, operation: WriteOperation) async throws(MailServiceError) -> CleanupRun {
        let store = try requireTimedActions()
        let now = clock.now()
        if cleanup.state == .pausedGrew {
            return CleanupRun(runID: "", cleanupID: cleanup.id, at: now, moved: 0, outcomes: [], skipped: "paused_grew")
        }
        // A message the user restored stays where it was put back.
        let restored = try await store.restoredMessageIDs(cleanupID: cleanup.id)
        let candidates = try await cleanupTargets(cleanup.definition, now: now).messages.filter {
            !restored.contains($0.messageID)
        }
        if candidates.count > cleanup.confirmedCount + Self.cleanupRunLimit {
            var paused = cleanup
            paused.state = .pausedGrew
            paused.updatedAt = now
            try await store.saveCleanup(paused)
            try await record(operation, .denied, ids: [cleanup.id], reason: .verificationFailed)
            return CleanupRun(runID: "", cleanupID: cleanup.id, at: now, moved: 0, outcomes: [], skipped: "paused_grew")
        }
        let targets = Array(candidates.prefix(Self.cleanupRunLimit))
        let runID = Self.randomID(prefix: "run_")
        guard !targets.isEmpty else {
            try await store.recordCleanupRun(runID: runID, cleanup: cleanup, at: now, moves: [])
            return CleanupRun(runID: runID, cleanupID: cleanup.id, at: now, moved: 0, outcomes: [], skipped: "")
        }
        try await record(operation, .allowed, ids: [cleanup.id, runID])
        let role: MailboxRole = cleanup.definition.action == .archive ? .archive : .trash
        guard let destination = try await resolver.specialMailbox(accountID: cleanup.accountID, role: role) else {
            throw .notFound(id: "\(role.rawValue) mailbox of account \(cleanup.accountID)")
        }
        let ids = targets.map(\.messageID)
        let hints = Dictionary(uniqueKeysWithValues: ids.map { ($0, cleanup.definition.mailboxID) })
        if !allowsUnjournaledOrganize {
            try await store.recordCleanupRun(runID: runID, cleanup: cleanup, at: now, moves: [])
        }
        let outcomes = try await performWorkflow(
            cleanup.definition.action == .archive ? .archive : .trash, ids: ids, hints: hints,
            context: "cleanup:\(runID)", cleanupRunID: runID)
        let moved = outcomes.filter {
            $0.status == .verified || (allowsUnjournaledOrganize && $0.status == .unverified)
        }.map(\.id)
        if allowsUnjournaledOrganize {
            try await store.recordCleanupRun(
                runID: runID, cleanup: cleanup, at: now,
                moves: moved.map { ($0, cleanup.definition.mailboxID, destination.id) })
        }
        if !moved.isEmpty { await refresh(moved) }
        try await record(operation, moved.count == ids.count ? .verified : .unverified, ids: [cleanup.id, runID])
        return CleanupRun(
            runID: runID, cleanupID: cleanup.id, at: now, moved: moved.count, outcomes: outcomes, skipped: "")
    }

    // MARK: Review and restore

    /// What cleanups moved in the last day, week or month (24 hours, 7 days, 30 days), newest first.
    public func reviewCleanups(period: CleanupPeriod, cleanupID: String?) async throws(MailServiceError)
        -> CleanupReview
    {
        let store = try requireTimedActions()
        if let reason = decide(.reviewCleanups, []) { throw .policyDenied(reason: reason.rawValue) }
        let days: Double =
            switch period {
            case .day: 1
            case .week: 7
            case .month: 30
            }
        let since = clock.now().addingTimeInterval(-days * 86_400)
        let allowed = Set(
            try await store.cleanups().filter { settings.accountAllowlist?.contains($0.accountID) ?? true }.map(\.id))
        let moves = try await store.cleanupMoves(since: since, cleanupID: cleanupID).filter {
            settings.accountAllowlist == nil || allowed.contains($0.cleanupID)
        }
        var details: [String: MessageSummary] = [:]
        let ids = Array(Set(moves.prefix(CleanupReview.maxItems).map(\.messageID))).sorted()
        for start in stride(from: 0, to: ids.count, by: MailLimits.maxBatchIDs) {
            let chunk = Array(ids[start..<min(start + MailLimits.maxBatchIDs, ids.count)])
            // A message the index no longer has is listed without subject or sender.
            if let found = try? await reader.getMessages(ids: chunk) {
                for detail in found { details[detail.summary.id] = detail.summary }
            }
        }
        var byCleanup: [String: Int] = [:]
        var bySender: [String: Int] = [:]
        for move in moves {
            byCleanup[move.cleanupName, default: 0] += 1
            if let sender = details[move.messageID]?.from?.email.lowercased() { bySender[sender, default: 0] += 1 }
        }
        let items = moves.prefix(CleanupReview.maxItems).map { move in
            let summary = details[move.messageID]
            return CleanupReviewItem(
                runID: move.runID, cleanupID: move.cleanupID, cleanupName: move.cleanupName, at: move.at,
                message: CleanupMessage(
                    messageID: move.messageID, from: summary?.from, subject: summary?.subject ?? UntrustedText(""),
                    dateReceived: summary?.dateReceived ?? move.at),
                fromMailboxID: move.fromMailboxID, toMailboxID: move.toMailboxID, restored: move.restored)
        }
        func counts(_ map: [String: Int]) -> [CleanupCount] {
            map.map { CleanupCount(key: $0.key, count: $0.value) }.sorted { ($0.count, $1.key) > ($1.count, $0.key) }
        }
        return CleanupReview(
            period: period, since: since, moved: moves.count, byCleanup: counts(byCleanup),
            bySender: Array(counts(bySender).prefix(50)), items: Array(items))
    }

    /// Moves messages a cleanup moved back where they came from: a whole run, or the listed messages from their
    /// latest cleanup move. Each message is gated and read back like any move.
    public func restoreCleanupMessages(runID: String?, messageIDs: [String]) async throws(MailServiceError)
        -> WriteResult
    {
        let store = try requireTimedActions()
        guard (runID != nil) != !messageIDs.isEmpty else {
            throw .invalidArgument(field: "run_id", reason: "give a run_id or message_ids, not both")
        }
        guard messageIDs.count <= Self.cleanupRunLimit, Set(messageIDs).count == messageIDs.count else {
            throw .invalidArgument(field: "message_ids", reason: "up to \(Self.cleanupRunLimit) distinct IDs")
        }
        let moves = try await store.unrestoredMoves(runID: runID, messageIDs: messageIDs)
        guard !moves.isEmpty else { throw .notFound(id: runID ?? "cleanup moves") }
        var outcomes: [WriteOutcome] = []
        let admissionDeadline = organizeNow().advanced(by: organizeWindow)
        for (source, group) in Dictionary(grouping: moves, by: \.fromMailboxID).sorted(by: { $0.key < $1.key }) {
            let hints = Dictionary(uniqueKeysWithValues: group.map { ($0.messageID, $0.toMailboxID) })
            var result: [WriteOutcome] = []
            for move in group {
                result += try await performWorkflow(
                    .move(toMailboxID: source), ids: [move.messageID], hints: hints,
                    context: "restore:\(move.runID)", cleanupRunID: move.runID, restoringCleanup: true,
                    admissionDeadline: admissionDeadline)
            }
            outcomes += result
            let restored = Set(
                result.filter { $0.status == .verified || (allowsUnjournaledOrganize && $0.status == .unverified) }.map(
                    \.id))
            for (run, inRun) in Dictionary(grouping: group.filter { restored.contains($0.messageID) }, by: \.runID) {
                try await store.markRestored(runID: run, messageIDs: inRun.map(\.messageID))
            }
        }
        let touched = outcomes.filter { $0.status == .verified || $0.status == .unverified }.map(\.id)
        if !touched.isEmpty { await refresh(touched) }
        return WriteResult(outcomes: outcomes)
    }

    // MARK: Internals

    /// The definition's mailbox, checked: it exists, it isn't Sent, Drafts or Trash, and the name and query are sane.
    private func checkedMailbox(_ definition: CleanupDefinition) async throws(MailServiceError) -> ResolvedMailbox {
        let name = definition.name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name == definition.name, name.count <= CleanupDefinition.maxNameCharacters,
            !TextSafety.containsInvisibleOrControl(name)
        else {
            throw .invalidArgument(
                field: "name", reason: "1 to \(CleanupDefinition.maxNameCharacters) characters, no control characters")
        }
        guard !definition.query.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw .invalidArgument(field: "query", reason: "a cleanup needs a query")
        }
        let mailbox = try await resolver.mailbox(id: definition.mailboxID)
        if let role = mailbox.role, [.sent, .drafts, .trash].contains(role) {
            throw .invalidArgument(field: "mailbox_id", reason: "cleanups never act on \(role.rawValue)")
        }
        if definition.action == .archive, mailbox.role == .archive {
            throw .invalidArgument(field: "action", reason: "the mailbox is already the archive")
        }
        return mailbox
    }

    /// Messages in the definition's mailbox that match its query, were received before what it keeps, and aren't
    /// flagged, oldest first; at most `cleanupScanLimit` are scanned.
    private func cleanupTargets(_ definition: CleanupDefinition, now: Date) async throws(MailServiceError)
        -> (cutoff: Date, messages: [CleanupMessage])
    {
        let cutoff = definition.keep.cutoff(now: now, calendar: Calendar.current)
        let query = "(\(definition.query)) in:\(definition.mailboxID)"
        var messages: [CleanupMessage] = []
        var cursor: String?
        var scanned = 0
        repeat {
            let page = try await reader.search(
                SearchRequest(query: query, limit: SearchRequest.maxLimit, cursor: cursor, sort: .oldest))
            for item in page.items {
                scanned += 1
                guard item.dateReceived < cutoff, !item.flags.flagged else { continue }
                messages.append(
                    CleanupMessage(
                        messageID: item.id, from: item.from, subject: item.subject, dateReceived: item.dateReceived))
            }
            cursor = page.nextCursor
            // Oldest first: once a page reaches the cutoff, nothing later can match.
            if let last = page.items.last, last.dateReceived >= cutoff { break }
        } while cursor != nil && scanned < Self.cleanupScanLimit
        return (cutoff, messages)
    }

    static func cleanupOperation(_ kind: CleanupChangeKind) -> WriteOperation {
        switch kind {
        case .create: .createCleanup
        case .update: .updateCleanup
        case .delete: .deleteCleanup
        }
    }

    /// What a cleanup confirmation covers: the kind, the cleanup, every field of the definition, and the first run's
    /// count, in a fixed order.
    static func cleanupDigest(
        _ kind: CleanupChangeKind, cleanupID: String?, definition: CleanupDefinition, count: Int
    ) throws(MailServiceError) -> String {
        let fields = [
            "cleanup-r1", kind.rawValue, cleanupID ?? "", definition.name, definition.query, definition.mailboxID,
            definition.keep.text, definition.action.rawValue, String(count),
        ]
        do {
            let bytes = try CanonicalSerializer.serialize(fields)
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        } catch {
            throw .internalError(reason: "cleanup digest unavailable")
        }
    }

    static func cleanupLines(_ definition: CleanupDefinition, mailboxName: String) -> [String] {
        let keep =
            switch definition.keep {
            case .period(.day): "today's mail"
            case .period(.week): "this week's mail (since Monday)"
            case .period(.month): "this month's mail"
            case .days(1): "the last day's mail"
            case .days(let n): "the last \(n) days' mail"
            }
        let action = definition.action == .archive ? "Archive" : "Move to Trash"
        return [
            "Matches: " + TextSafety.displayLine(definition.query, limit: 300),
            "In: " + TextSafety.displayLine(mailboxName, limit: 120),
            "Keeps: \(keep), and anything flagged",
            "Then: \(action) the rest, every hour",
        ]
    }

    static func sampleLine(_ message: CleanupMessage) -> String {
        let sender = message.from.map { $0.name?.isEmpty == false ? $0.name! : $0.email } ?? "(no sender)"
        return TextSafety.displayLine(sender, limit: 60) + " — "
            + TextSafety.displayLine(message.subject.text, limit: 120)
    }

    static func status(_ confirmationID: String, _ change: CleanupChangeRecord) -> CleanupChangeStatus {
        CleanupChangeStatus(
            confirmationID: confirmationID, kind: change.request.kind, state: change.state, cleanup: change.cleanup,
            error: change.error)
    }

    private func pruneCleanupChanges() {
        guard cleanupChanges.count > Self.maxRetainedCleanupChanges else { return }
        let settled = cleanupChanges.filter { $0.value.state != .pendingConfirmation }
            .sorted { $0.value.deadline < $1.value.deadline }
        for (id, _) in settled.prefix(cleanupChanges.count - Self.maxRetainedCleanupChanges) {
            cleanupChanges[id] = nil
        }
    }
}
