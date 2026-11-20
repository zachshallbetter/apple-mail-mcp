import Foundation
import MailModel

/// Proof that a confirmation was used: the caller may now send exactly this draft, once.
public struct SendAuthorization: Sendable, Hashable {
    public let confirmationID: String
    public let draftID: String
    public let draftDigest: String
}

/// Result of asking to send a draft.
public enum SendRequestOutcome: Sendable, Hashable {
    /// Waiting for the user's click in the host-app dialog.
    case pending(SendStatus)
    /// Every recipient is trusted (0012 choice A option 2): send exactly this draft now, then report the result.
    case authorized(SendStatus, SendAuthorization)
}

/// Tracks pending send confirmations (decision 0003). Each request is bound to a digest of the exact draft; a
/// confirmation succeeds only if the draft read back at send time still has that digest and the deadline has not
/// passed. Every transition is audited first; if the audit write fails the transition does not happen.
public actor SendConfirmationRegistry {
    public static let defaultMaxPending = 64
    static let maxRetainedRecords = 1024
    /// After a decline, the same draft (same digest) is refused for this long so a client cannot wear the user down
    /// by asking again.
    public static let declineCooldown: TimeInterval = 600

    private struct Record {
        var draftID: String
        var digest: String
        var recipients: [Address]
        var subject: String
        /// The exact draft the digest covers, kept while the request is open so the host can show it, then dropped.
        var draft: DraftSnapshot?
        var phase: SendPhase
        var deadline: Date
        var updatedAt: Date
        var error: MailServiceError?
    }

    private let timeout: TimeInterval
    private let settings: PolicySettings
    private let maxPending: Int
    private let clock: any PolicyClock
    private let ids: any ConfirmationIDGenerator
    private let audit: any AuditSink
    private var records: [String: Record] = [:]
    /// Draft digest -> end of its decline cooldown.
    private var declinedUntil: [String: Date] = [:]

    public init(
        settings: PolicySettings, audit: any AuditSink, clock: any PolicyClock = SystemPolicyClock(),
        ids: any ConfirmationIDGenerator = SystemConfirmationIDGenerator(), maxPending: Int = defaultMaxPending
    ) {
        self.timeout = settings.confirmationTimeout
        self.settings = settings
        self.audit = audit
        self.clock = clock
        self.ids = ids
        self.maxPending = max(1, maxPending)
    }

    /// Opens a confirmation for `draft`. Asking again with an unchanged draft returns the open confirmation; asking
    /// with a changed draft declines the old one (reason `superseded`) and opens a new one.
    public func request(_ draft: DraftSnapshot) async throws(PolicyError) -> SendStatus {
        let digest = try draft.digest()
        let now = clock.now()
        try await expireDue(now: now)

        declinedUntil = declinedUntil.filter { $0.value > now }
        if declinedUntil[digest] != nil { throw .recentlyDeclined(draftID: draft.draftID) }

        for (id, record) in records where record.draftID == draft.draftID {
            switch record.phase {
            case .confirmed:
                throw .sendInFlight(draftID: draft.draftID)
            case .pending:
                if record.digest == digest { return status(id: id, record: record) }
                try await apply(.decline, to: id, reason: .superseded, error: nil, now: now)
            case .sent, .declined, .expired, .failed:
                break
            }
        }
        guard records.values.filter({ $0.phase == .pending }).count < maxPending else {
            throw .tooManyPending(limit: maxPending)
        }

        let id = ids.next()
        guard records[id] == nil else { throw .confirmationIDCollision }
        let record = Record(
            draftID: draft.draftID, digest: digest, recipients: draft.recipients, subject: draft.subject,
            draft: draft, phase: .pending, deadline: now.addingTimeInterval(timeout), updatedAt: now, error: nil)
        let entry = AuditEntry(
            operation: .requestSend, outcome: .pending, ids: [id, draft.draftID],
            digests: [
                .draft: digest,
                .subject: AuditDigest.sha256Hex(draft.subject),
                .recipients: try AuditDigest.sha256Hex(fields: draft.recipients.map(\.email)),
            ])
        try await audit.append(entry)
        records[id] = record
        prune()
        return status(id: id, record: record)
    }

    /// The entry point for a send. Opens a confirmation like `request(_:)`; when every recipient is trusted, confirms
    /// it at once (audited with reason `trusted_recipients`) and returns the authorization. The caller must have
    /// passed the `PolicyGate` for `requestSend` first, so read-only mode and the send policy still apply.
    public func requestSend(_ draft: DraftSnapshot) async throws(PolicyError) -> SendRequestOutcome {
        let opened = try await request(draft)
        guard settings.allTrusted(draft.recipients), let record = records[opened.confirmationID],
            record.phase == .pending
        else { return .pending(opened) }
        let next = try await apply(
            .autoConfirmTrusted, to: opened.confirmationID, reason: .trustedRecipients, error: nil, now: clock.now())
        guard let updated = records[opened.confirmationID] else {
            throw .unknownConfirmation(id: opened.confirmationID)
        }
        let status = status(id: opened.confirmationID, record: updated)
        switch next {
        case .confirmed:
            return .authorized(
                status,
                SendAuthorization(
                    confirmationID: opened.confirmationID, draftID: record.draftID, draftDigest: record.digest))
        case .expired, .pending, .sent, .declined, .failed:
            return .pending(status)
        }
    }

    /// Current status; a lapsed pending confirmation becomes `expired` here.
    public func status(confirmationID: String) async throws(PolicyError) -> SendStatus {
        guard records[confirmationID] != nil else { throw .unknownConfirmation(id: confirmationID) }
        try await expireDue(now: clock.now())
        guard let record = records[confirmationID] else { throw .unknownConfirmation(id: confirmationID) }
        return status(id: confirmationID, record: record)
    }

    /// The user's click. `current` is the draft read back from Mail now. On success the request is in flight and the
    /// caller must report `recordSent` or `recordFailed`. A changed draft declines the request; a lapsed deadline
    /// expires it; both throw.
    public func confirm(confirmationID: String, current: DraftSnapshot) async throws(PolicyError) -> SendAuthorization {
        guard let record = records[confirmationID] else { throw .unknownConfirmation(id: confirmationID) }
        let now = clock.now()
        let currentDigest = try current.digest()
        let matches = current.draftID == record.draftID && currentDigest == record.digest
        let event: SendEvent = matches ? .confirmDigestMatch : .confirmDigestMismatch
        let result = try await apply(
            event, to: confirmationID, reason: matches ? nil : .digestMismatch,
            error: matches ? nil : .policyDenied(reason: "draft changed after the confirmation was requested"),
            now: now)
        switch result {
        case .confirmed:
            return SendAuthorization(
                confirmationID: confirmationID, draftID: record.draftID, draftDigest: record.digest)
        case .declined:
            throw .digestMismatch(confirmationID: confirmationID)
        case .expired:
            throw .confirmationExpired(confirmationID: confirmationID)
        case .pending, .sent, .failed:
            throw .illegalTransition(phase: record.phase, event: event)
        }
    }

    /// The draft an open confirmation covers, exactly as hashed; nil once the confirmation has settled or if unknown.
    public func pendingDraft(confirmationID: String) -> DraftSnapshot? {
        guard let record = records[confirmationID], record.phase == .pending else { return nil }
        return record.draft
    }

    /// The user declined in the dialog.
    public func decline(confirmationID: String) async throws(PolicyError) -> SendStatus {
        try await settle(confirmationID, .decline, reason: .userDeclined, error: nil)
    }

    /// Mail reported success for the authorized send.
    public func recordSent(confirmationID: String) async throws(PolicyError) -> SendStatus {
        try await settle(confirmationID, .sendSucceeded, reason: nil, error: nil)
    }

    /// The authorized send failed; `error` is what the caller reports.
    public func recordFailed(confirmationID: String, error: MailServiceError) async throws(PolicyError) -> SendStatus {
        try await settle(confirmationID, .sendFailed, reason: .sendFailed, error: error)
    }

    /// Expires every lapsed pending confirmation (for a host timer). Returns their IDs, sorted.
    @discardableResult
    public func sweep() async throws(PolicyError) -> [String] {
        try await expireDue(now: clock.now())
    }

    // MARK: Internals

    private func settle(
        _ id: String, _ event: SendEvent, reason: AuditReason?, error: MailServiceError?
    ) async throws(PolicyError) -> SendStatus {
        guard records[id] != nil else { throw .unknownConfirmation(id: id) }
        try await apply(event, to: id, reason: reason, error: error, now: clock.now())
        guard let record = records[id] else { throw .unknownConfirmation(id: id) }
        return status(id: id, record: record)
    }

    @discardableResult
    private func expireDue(now: Date) async throws(PolicyError) -> [String] {
        let due = records.filter { $0.value.phase == .pending && now >= $0.value.deadline }.keys.sorted()
        for id in due { try await apply(.expire, to: id, reason: .deadlinePassed, error: nil, now: now) }
        return due
    }

    /// Computes the new phase, audits it, then commits. Throws before committing if either step fails.
    @discardableResult
    private func apply(
        _ event: SendEvent, to id: String, reason: AuditReason?, error: MailServiceError?, now: Date
    ) async throws(PolicyError) -> SendPhase {
        guard var record = records[id] else { throw .unknownConfirmation(id: id) }
        let next = try SendStateMachine.next(from: record.phase, on: event, deadlinePassed: now >= record.deadline)
        let outcome: AuditOutcome
        switch next {
        case .pending: outcome = .pending
        case .confirmed: outcome = .confirmed
        case .sent: outcome = .sent
        case .declined: outcome = .declined
        case .expired: outcome = .expired
        case .failed: outcome = .failed
        }
        // A confirm that finds the deadline passed is audited as expiry, whatever the click carried.
        let auditReason = next == .expired ? AuditReason.deadlinePassed : reason
        try await audit.append(
            AuditEntry(
                operation: next == .sent || next == .failed || next == .confirmed ? .confirmSend : .requestSend,
                outcome: outcome, ids: [id, record.draftID], digests: [.draft: record.digest], reason: auditReason))
        record.phase = next
        record.updatedAt = now
        record.error = next == .expired ? nil : error
        if next != .pending { record.draft = nil }
        if next == .declined, auditReason == .userDeclined {
            declinedUntil[record.digest] = now.addingTimeInterval(Self.declineCooldown)
            if declinedUntil.count > Self.maxRetainedRecords,
                let soonest = declinedUntil.min(by: { $0.value < $1.value })
            {
                declinedUntil[soonest.key] = nil
            }
        }
        records[id] = record
        return next
    }

    private func status(id: String, record: Record) -> SendStatus {
        SendStatus(
            confirmationID: id, draftID: record.draftID, state: record.phase.publicState,
            draftDigest: record.digest, recipients: record.recipients, subject: UntrustedText(record.subject),
            updatedAt: record.updatedAt, error: record.error)
    }

    /// Drops the oldest settled records beyond the retention cap. Open requests are never dropped.
    private func prune() {
        guard records.count > Self.maxRetainedRecords else { return }
        let settled = records.filter { $0.value.phase.isTerminal }.sorted { $0.value.updatedAt < $1.value.updatedAt }
        for (id, _) in settled.prefix(records.count - Self.maxRetainedRecords) { records[id] = nil }
    }
}
