import CryptoKit
import Foundation
import MailIdentity
import MailIndex
import MailModel
import MailPolicy
import MailScripting

// Signatures, templates and scheduled send (decision 0023). Signatures are read from Mail and placed by Mail.
// Templates live in the timed-action store and never leave an unfilled placeholder in a draft. A scheduled send is
// confirmed when scheduled; at its time the agent sends it only if the draft still has the digest the user confirmed,
// sending is still allowed, and it is at most an hour late (decision 0018).

/// One scheduled send waiting for the user's confirmation.
struct ScheduleRecord: Sendable {
    var draftID: String
    var accountID: String
    var draftDigest: String
    var at: Date
    var prompt: ScheduledSendPrompt
    var state: ScheduledSendState
    var deadline: Date
    var error: MailServiceError?
}

extension AppleMailWriteService {
    static let maxRetainedScheduleRequests = 256

    // MARK: Signatures

    public func listSignatures() async throws(MailServiceError) -> [MailSignature] {
        if let reason = decide(.listSignatures, []) { throw .policyDenied(reason: reason.rawValue) }
        return try await bridge.listSignatures().map { MailSignature(name: $0.name, text: UntrustedText($0.text)) }
    }

    /// The plain text of the named signature, for the read-back check; nil when none was asked for.
    func signatureText(_ name: String?) async throws(MailServiceError) -> String? {
        guard let name else { return nil }
        guard let found = try await bridge.listSignatures().first(where: { $0.name == name }) else {
            throw .invalidArgument(
                field: "signature", reason: "Mail has no signature with this name; see list_signatures")
        }
        return found.text
    }

    // MARK: Templates

    public func listTemplates() async throws(MailServiceError) -> [MailTemplate] {
        let store = try timedActionStore()
        if let reason = decide(.listTemplates, []) { throw .policyDenied(reason: reason.rawValue) }
        var templates: [MailTemplate] = []
        for row in try await store.templates() {
            // Saved rows were validated on save; one that no longer parses is an error, not a guess.
            let placeholders = try Self.placeholders(row.subject + "\n" + row.body)
            templates.append(
                MailTemplate(
                    name: row.name, subject: row.subject, body: row.body, placeholders: placeholders,
                    updatedAt: row.updatedAt))
        }
        return templates
    }

    public func saveTemplate(_ input: TemplateInput) async throws(MailServiceError) -> MailTemplate {
        let store = try timedActionStore()
        try Self.validateTemplateName(input.name)
        guard input.subject.count <= MailTemplate.maxSubjectCharacters,
            !TextSafety.containsInvisibleOrControl(input.subject)
        else {
            throw .invalidArgument(
                field: "subject", reason: "up to \(MailTemplate.maxSubjectCharacters) characters on one line")
        }
        guard input.body.count <= MailTemplate.maxBodyCharacters else {
            throw .invalidArgument(field: "body", reason: "up to \(MailTemplate.maxBodyCharacters) characters")
        }
        let placeholders = try Self.placeholders(input.subject + "\n" + input.body)
        guard placeholders.count <= MailTemplate.maxPlaceholders else {
            throw .invalidArgument(field: "body", reason: "up to \(MailTemplate.maxPlaceholders) placeholders")
        }
        if let reason = decide(.saveTemplate, []) {
            try await record(.saveTemplate, .denied, ids: [], reason: Self.auditReason(reason))
            throw .policyDenied(reason: reason.rawValue)
        }
        let row = TimedActionStore.TemplateRow(
            name: input.name, subject: input.subject, body: input.body, updatedAt: clock.now())
        try await store.saveTemplate(row)
        try await record(.saveTemplate, .verified, ids: [], digests: [.name: AuditDigest.sha256Hex(input.name)])
        return MailTemplate(
            name: row.name, subject: row.subject, body: row.body, placeholders: placeholders, updatedAt: row.updatedAt)
    }

    public func deleteTemplate(name: String) async throws(MailServiceError) -> WriteOutcome {
        let store = try timedActionStore()
        if let reason = decide(.deleteTemplate, []) {
            try await record(.deleteTemplate, .denied, ids: [], reason: Self.auditReason(reason))
            throw .policyDenied(reason: reason.rawValue)
        }
        guard try await store.deleteTemplate(name: name) else { throw .notFound(id: name) }
        try await record(.deleteTemplate, .verified, ids: [], digests: [.name: AuditDigest.sha256Hex(name)])
        return WriteOutcome(id: name, status: .verified)
    }

    public func createDraftFromTemplate(_ request: TemplateDraftRequest) async throws(MailServiceError) -> DraftResult {
        let store = try timedActionStore()
        guard request.draft.subject.isEmpty, request.draft.body.isEmpty else {
            throw .invalidArgument(field: "draft", reason: "subject and body come from the template")
        }
        guard let template = try await store.templates().first(where: { $0.name == request.name }) else {
            throw .notFound(id: request.name)
        }
        var input = request.draft
        input.subject = try Self.fill(template.subject, values: request.values, field: "subject", oneLine: true)
        input.body = try Self.fill(template.body, values: request.values, field: "body", oneLine: false)
        let used = Set(try Self.placeholders(template.subject + "\n" + template.body))
        let unused = Set(request.values.keys).subtracting(used)
        guard unused.isEmpty else {
            throw .invalidArgument(
                field: "values", reason: "not in the template: \(unused.sorted().joined(separator: ", "))")
        }
        return try await createDraft(input)
    }

    // MARK: Scheduled send

    public func scheduleSend(draftID: String, at: Date) async throws(MailServiceError) -> ScheduledSend {
        _ = try timedActionStore()
        let now = clock.now()
        guard at >= now.addingTimeInterval(ScheduledSend.minSecondsAhead),
            at <= now.addingTimeInterval(Double(ScheduledSend.maxDaysAhead) * 86_400)
        else {
            throw .invalidArgument(
                field: "at", reason: "at least a minute ahead, within \(ScheduledSend.maxDaysAhead) days")
        }
        let draft = try await resolver.draft(id: draftID)
        guard !draft.mailbox.isLocal else {
            throw .policyDenied(reason: "drafts stored On My Mac cannot be sent; move the draft to an account's Drafts")
        }
        let id = Self.randomID(prefix: "sch_")
        try await authorize(.scheduleSend, accounts: [draft.accountID], ids: [id, draft.id])
        let prepared = try await prepareSend(draft)
        let draftDigest: String
        do throws(PolicyError) {
            draftDigest = try prepared.policy.digest()
        } catch {
            throw error.serviceError
        }
        let expires = now.addingTimeInterval(settings.confirmationTimeout)
        guard
            let send = ConfirmationDialog.prompt(for: prepared.policy, confirmationID: id, expiresAt: expires)
        else { throw .internalError(reason: "send prompt unavailable") }
        let digest = try Self.scheduleDigest(draftDigest: draftDigest, at: at)
        let prompt = ScheduledSendPrompt(confirmationID: id, digest: digest, send: send, at: at, expiresAt: expires)
        try await record(.scheduleSend, .pending, ids: [id, draft.id], digests: [.schedule: digest])
        scheduleRequests[id] = ScheduleRecord(
            draftID: draft.id, accountID: draft.accountID, draftDigest: draftDigest, at: at, prompt: prompt,
            state: .pendingConfirmation, deadline: expires)
        pruneScheduleRequests()
        return ScheduledSend(
            id: id, draftID: draft.id, accountID: draft.accountID, at: at, state: .pendingConfirmation)
    }

    public func scheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend {
        if let pending = expiringScheduleRequest(id) { return Self.scheduled(id, pending) }
        let store = try timedActionStore()
        guard let row = try await store.scheduledSends().first(where: { $0.id == id }) else { throw .notFound(id: id) }
        return Self.scheduled(row)
    }

    public func listScheduledSends() async throws(MailServiceError) -> [ScheduledSend] {
        let store = try timedActionStore()
        if let reason = decide(.scheduledSendStatus, []) { throw .policyDenied(reason: reason.rawValue) }
        let pending = scheduleRequests.keys.compactMap { id in
            expiringScheduleRequest(id).map { Self.scheduled(id, $0) }
        }
        .filter { $0.state == .pendingConfirmation }
        let rows = try await store.scheduledSends().map(Self.scheduled)
        return (pending + rows).filter { settings.accountAllowlist?.contains($0.accountID) ?? true }
            .sorted { ($0.at, $0.id) < ($1.at, $1.id) }
    }

    public func cancelScheduledSend(id: String) async throws(MailServiceError) -> ScheduledSend {
        let store = try timedActionStore()
        if var pending = scheduleRequests[id], pending.state == .pendingConfirmation {
            pending.state = .cancelled
            scheduleRequests[id] = pending
            try? await record(.cancelScheduledSend, .verified, ids: [id])
            return Self.scheduled(id, pending)
        }
        guard !sendingNow.contains(id) else {
            throw .invalidArgument(field: "id", reason: "this send is being handed to Mail now")
        }
        guard let row = try await store.scheduledSends().first(where: { $0.id == id }) else { throw .notFound(id: id) }
        guard try await store.settleScheduledSend(id: id, state: .cancelled) else {
            throw .invalidArgument(field: "id", reason: "already \(row.state.rawValue)")
        }
        try await record(.cancelScheduledSend, .verified, ids: [id, row.draftID])
        var cancelled = row
        cancelled.state = .cancelled
        return Self.scheduled(cancelled)
    }

    /// The prompt for a pending scheduled send, for the host app. Not in `MailWriteService`, like `snoozePrompt`.
    public func scheduledSendPrompt(confirmationID: String) -> ScheduledSendPrompt? {
        guard let request = scheduleRequests[confirmationID], request.state == .pendingConfirmation,
            clock.now() <= request.deadline
        else { return nil }
        return request.prompt
    }

    public func declineScheduledSend(confirmationID: String) async {
        guard var request = scheduleRequests[confirmationID], request.state == .pendingConfirmation else { return }
        request.state = .declined
        scheduleRequests[confirmationID] = request
        try? await record(.scheduleSend, .declined, ids: [confirmationID], reason: .userDeclined)
    }

    /// Records a confirmed scheduled send, exactly as shown: the draft must still have the confirmed digest.
    @discardableResult
    public func applyScheduledSend(confirmationID: String) async -> ScheduledSend? {
        guard var request = scheduleRequests[confirmationID], request.state == .pendingConfirmation,
            let store = timedActions
        else { return nil }
        let now = clock.now()
        guard now <= request.deadline else {
            request.state = .expired
            scheduleRequests[confirmationID] = request
            try? await record(.scheduleSend, .expired, ids: [confirmationID], reason: .deadlinePassed)
            return Self.scheduled(confirmationID, request)
        }
        do throws(MailServiceError) {
            let current = try await currentDigest(draftID: request.draftID)
            guard current == request.draftDigest else {
                throw .policyDenied(reason: "the draft changed after it was shown; schedule it again")
            }
            try await store.addScheduledSend(
                TimedActionStore.ScheduledSendRow(
                    id: confirmationID, draftID: request.draftID, accountID: request.accountID,
                    draftDigest: request.draftDigest, at: request.at, state: .scheduled, createdAt: now))
            request.state = .scheduled
            try? await record(
                .scheduleSend, .confirmed, ids: [confirmationID, request.draftID],
                digests: [.schedule: request.prompt.digest])
        } catch {
            request.state = .failed
            request.error = error
            try? await record(.scheduleSend, .failed, ids: [confirmationID], reason: .digestMismatch)
        }
        scheduleRequests[confirmationID] = request
        return Self.scheduled(confirmationID, request)
    }

    /// Sends every scheduled draft whose time has come, if it is unchanged, allowed and not more than an hour late.
    /// Run by the agent on its timer. Returns the sends it settled.
    @discardableResult
    public func sendDueScheduled() async -> [ScheduledSend] {
        guard let store = timedActions, let due = try? await store.dueScheduledSends(at: clock.now()) else { return [] }
        var settled: [ScheduledSend] = []
        for row in due {
            let (state, error) = await sendScheduled(row)
            guard (try? await store.settleScheduledSend(id: row.id, state: state, error: error)) == true else {
                continue
            }
            var done = row
            done.state = state
            done.error = error
            settled.append(Self.scheduled(done))
        }
        return settled
    }

    // MARK: Internals

    private func timedActionStore() throws(MailServiceError) -> TimedActionStore {
        guard let timedActions else {
            throw .invalidArgument(field: "tool", reason: "templates and scheduled sends need the background agent")
        }
        return timedActions
    }

    private func currentDigest(draftID: String) async throws(MailServiceError) -> String {
        let prepared = try await prepareSend(try await resolver.draft(id: draftID))
        do throws(PolicyError) {
            return try prepared.policy.digest()
        } catch {
            throw error.serviceError
        }
    }

    /// One due send: missed when too late, failed when refused or changed, otherwise handed to Mail.
    private func sendScheduled(_ row: TimedActionStore.ScheduledSendRow) async -> (
        ScheduledSendState, MailServiceError?
    ) {
        if clock.now().timeIntervalSince(row.at) > ScheduledSend.lateness {
            try? await record(.sendScheduled, .failed, ids: [row.id, row.draftID], reason: .missed)
            return (.missed, nil)
        }
        sendingNow.insert(row.id)
        defer { sendingNow.remove(row.id) }
        do throws(MailServiceError) {
            try await authorize(.sendScheduled, accounts: [row.accountID], ids: [row.id, row.draftID])
            let prepared = try await prepareSend(try await resolver.draft(id: row.draftID))
            let digest: String
            do throws(PolicyError) {
                digest = try prepared.policy.digest()
            } catch {
                throw error.serviceError
            }
            guard digest == row.draftDigest else {
                try? await record(.sendScheduled, .failed, ids: [row.id, row.draftID], reason: .digestMismatch)
                return (.failed, .policyDenied(reason: "the draft changed after it was scheduled; nothing was sent"))
            }
            if let failure = await transmit(prepared) {
                try? await record(.sendScheduled, .failed, ids: [row.id, row.draftID], reason: .sendFailed)
                return (.failed, failure)
            }
            try? await record(.sendScheduled, .sent, ids: [row.id, row.draftID])
            return (.sent, nil)
        } catch {
            // authorize records its own denial; anything else is recorded here.
            if case .policyDenied = error {
            } else {
                try? await record(.sendScheduled, .failed, ids: [row.id, row.draftID], reason: .sendFailed)
            }
            return (.failed, error)
        }
    }

    /// The pending request, marked expired once its confirmation deadline passes.
    private func expiringScheduleRequest(_ id: String) -> ScheduleRecord? {
        guard var request = scheduleRequests[id] else { return nil }
        if request.state == .pendingConfirmation, clock.now() > request.deadline {
            request.state = .expired
            scheduleRequests[id] = request
        }
        return request.state == .scheduled ? nil : request
    }

    private static func scheduled(_ id: String, _ request: ScheduleRecord) -> ScheduledSend {
        ScheduledSend(
            id: id, draftID: request.draftID, accountID: request.accountID, at: request.at, state: request.state,
            error: request.error)
    }

    private static func scheduled(_ row: TimedActionStore.ScheduledSendRow) -> ScheduledSend {
        ScheduledSend(
            id: row.id, draftID: row.draftID, accountID: row.accountID, at: row.at, state: row.state, error: row.error)
    }

    private func pruneScheduleRequests() {
        guard scheduleRequests.count > Self.maxRetainedScheduleRequests else { return }
        let settled = scheduleRequests.filter { $0.value.state != .pendingConfirmation }
            .sorted { $0.value.deadline < $1.value.deadline }
        for (id, _) in settled.prefix(scheduleRequests.count - Self.maxRetainedScheduleRequests) {
            scheduleRequests[id] = nil
        }
    }

    /// What a scheduled-send confirmation covers: the draft's d2 digest and the time to the second.
    static func scheduleDigest(draftDigest: String, at: Date) throws(MailServiceError) -> String {
        let fields = ["schedule-r1", draftDigest, String(Int64(at.timeIntervalSince1970.rounded(.down)))]
        do {
            let bytes = try CanonicalSerializer.serialize(fields)
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        } catch {
            throw .internalError(reason: "schedule digest unavailable")
        }
    }

    // MARK: Template text

    static func validateTemplateName(_ name: String) throws(MailServiceError) {
        guard !name.isEmpty, name.count <= MailTemplate.maxNameCharacters,
            name == name.trimmingCharacters(in: .whitespaces), !TextSafety.containsInvisibleOrControl(name)
        else {
            throw .invalidArgument(
                field: "name",
                reason: "1 to \(MailTemplate.maxNameCharacters) visible characters, no leading or trailing space")
        }
    }

    /// `{{name}}` placeholders in order of first use. Names are 1 to 40 letters, digits or underscores; any other
    /// `{{` or `}}` is refused, so nothing that looks like a placeholder survives filling.
    static func placeholders(_ text: String) throws(MailServiceError) -> [String] {
        var names: [String] = []
        var rest = Substring(text)
        while let open = rest.range(of: "{{") {
            if rest[rest.startIndex..<open.lowerBound].contains("}}") { throw unmatched() }
            guard let close = rest[open.upperBound...].range(of: "}}") else { throw unmatched() }
            let name = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            guard (1...40).contains(name.count),
                name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" })
            else {
                throw .invalidArgument(field: "body", reason: "placeholder names are 1 to 40 letters, digits or _")
            }
            if !names.contains(name) { names.append(name) }
            rest = rest[close.upperBound...]
        }
        if rest.contains("}}") { throw unmatched() }
        return names
    }

    private static func unmatched() -> MailServiceError {
        .invalidArgument(field: "body", reason: "unmatched {{ or }}")
    }

    /// Replaces every placeholder with its value in one pass; a placeholder with no value is refused.
    static func fill(_ text: String, values: [String: String], field: String, oneLine: Bool)
        throws(MailServiceError) -> String
    {
        for (key, value) in values {
            guard value.count <= TemplateDraftRequest.maxValueCharacters else {
                throw .invalidArgument(field: "values", reason: "\(key) is too long")
            }
            if oneLine, TextSafety.containsInvisibleOrControl(value) {
                throw .invalidArgument(field: "values", reason: "\(key) is used in the subject and must be one line")
            }
        }
        var out = ""
        var rest = Substring(text)
        while let open = rest.range(of: "{{"), let close = rest[open.upperBound...].range(of: "}}") {
            let name = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            guard let value = values[name] else {
                throw .invalidArgument(field: "values", reason: "no value for \(name)")
            }
            out += rest[rest.startIndex..<open.lowerBound] + value
            rest = rest[close.upperBound...]
        }
        return out + rest
    }
}
