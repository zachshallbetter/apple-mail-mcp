import Foundation
import MailModel

/// Typed front end to `MailScriptLibrary`: one method per handler. It validates input, passes every value as a handler
/// parameter, maps statuses to `MailServiceError`, and returns what Mail reported for the read-back helpers in
/// `DraftVerifier` and `WriteVerifier`. It never decides success on its own.
public struct MailScriptBridge: Sendable {
    public let runner: MailScriptRunner

    public init(runner: MailScriptRunner) {
        self.runner = runner
    }

    // MARK: Compose

    /// New message (also the draft-update path: pass `replacing` and the old draft moves to Trash once the new one is
    /// saved, because Mail cannot edit a saved draft in place; the draft's ID changes).
    public func composeNew(
        _ input: DraftInput, disposition: ComposeDisposition, replacing: MessageRef? = nil, trash: MailboxRef? = nil
    ) async throws(MailServiceError) -> ComposeReadBack {
        let value = try await runner.call(
            .composeNew,
            [
                .string(input.accountID ?? ""), .string(input.from ?? ""), Self.pairs(input.to), Self.pairs(input.cc),
                Self.pairs(input.bcc), .string(input.subject), .string(input.body),
                .list(input.attachmentPaths.map { .string($0) }), .string(disposition.rawValue),
                Self.optional(replacing?.scriptValue), Self.optional(trash?.scriptValue),
                .string(input.signature ?? ""),
            ])
        return try Self.composeResult(value, accountID: input.accountID, replacing: replacing, original: nil)
    }

    /// Reply to `original`. With `includeQuote` false the body is inserted as given (a saved reply draft that already
    /// holds its quote); `recipients` replaces Mail's reply recipients when set.
    public func composeReply(
        to original: MessageRef, replyAll: Bool, body: String, attachmentPaths: [String],
        disposition: ComposeDisposition, replacing: MessageRef? = nil, trash: MailboxRef? = nil,
        includeQuote: Bool = true, recipients: (to: [Address], cc: [Address], bcc: [Address])? = nil,
        signature: String? = nil
    ) async throws(MailServiceError) -> ComposeReadBack {
        let override: ScriptValue =
            recipients.map { .list([Self.pairs($0.to), Self.pairs($0.cc), Self.pairs($0.bcc)]) }
            ?? .list([])
        let value = try await runner.call(
            .composeReply,
            [
                original.scriptValue, .bool(replyAll), .string(body), .list(attachmentPaths.map { .string($0) }),
                .string(disposition.rawValue), Self.optional(replacing?.scriptValue), Self.optional(trash?.scriptValue),
                .bool(includeQuote), override, .string(signature ?? ""),
            ])
        return try Self.composeResult(value, accountID: nil, replacing: replacing, original: original)
    }

    public func composeForward(
        _ original: MessageRef, to: [Address], body: String, includeAttachments: Bool,
        disposition: ComposeDisposition, replacing: MessageRef? = nil, trash: MailboxRef? = nil,
        signature: String? = nil
    ) async throws(MailServiceError) -> ComposeReadBack {
        let value = try await runner.call(
            .composeForward,
            [
                original.scriptValue, Self.pairs(to), .string(body), .bool(includeAttachments),
                .string(disposition.rawValue), Self.optional(replacing?.scriptValue), Self.optional(trash?.scriptValue),
                .string(signature ?? ""),
            ])
        return try Self.composeResult(value, accountID: nil, replacing: replacing, original: original)
    }

    public func composeRedirect(
        _ original: MessageRef, to: [Address], disposition: ComposeDisposition, replacing: MessageRef? = nil,
        trash: MailboxRef? = nil
    ) async throws(MailServiceError) -> ComposeReadBack {
        let value = try await runner.call(
            .composeRedirect,
            [
                original.scriptValue, Self.pairs(to), .string(disposition.rawValue),
                Self.optional(replacing?.scriptValue), Self.optional(trash?.scriptValue),
            ])
        return try Self.composeResult(value, accountID: nil, replacing: replacing, original: original)
    }

    /// Mail's signatures, name and plain text (decision 0023).
    public func listSignatures() async throws(MailServiceError) -> [(name: String, text: String)] {
        let result = try ScriptResult(try await runner.call(.listSignatures, []))
        guard result.status == "ok", case .list(let items)? = result.payload.first else {
            throw .internalError(reason: "signatures returned an unexpected shape")
        }
        var out: [(name: String, text: String)] = []
        for item in items {
            guard case .list(let pair) = item, pair.count == 2, let name = pair[0].stringValue,
                let text = pair[1].stringValue
            else { throw .internalError(reason: "signature has an unexpected shape") }
            out.append((name, text))
        }
        return out
    }

    /// Reads a draft or message as Mail reports it (used before sends and for read-back).
    public func readMessage(_ ref: MessageRef) async throws(MailServiceError) -> DraftSnapshot {
        let result = try ScriptResult(try await runner.call(.readMessage, [ref.scriptValue]))
        guard result.status == "ok", let snapshot = result.payload.first else {
            throw Self.messageError(result.status, ref: ref)
        }
        return try Self.decodeSnapshot(snapshot)
    }

    /// Each account's email addresses as Mail reports them, keyed by account ID (decision 0016).
    public func accountAddresses() async throws(MailServiceError) -> [String: [String]] {
        let result = try ScriptResult(try await runner.call(.accountAddresses, []))
        guard result.status == "ok", case .list(let accounts)? = result.payload.first else {
            throw .internalError(reason: "account addresses returned an unexpected shape")
        }
        var byAccount: [String: [String]] = [:]
        for entry in accounts {
            guard case .list(let pair) = entry, pair.count == 2, case .string(let id) = pair[0],
                case .list(let values) = pair[1]
            else { throw .internalError(reason: "account addresses returned an unexpected shape") }
            byAccount[id] = values.compactMap(\.stringValue)
        }
        return byAccount
    }

    // MARK: Rules (decision 0020)

    public func listRules() async throws(MailServiceError) -> [RuleSnapshot] {
        let result = try ScriptResult(try await runner.call(.listRules, []))
        guard result.status == "ok", case .list(let items)? = result.payload.first else {
            throw .internalError(reason: "list_rules returned an unexpected shape")
        }
        var rules: [RuleSnapshot] = []
        for item in items { rules.append(try Self.decodeRule(item)) }
        return rules
    }

    public func readRule(named name: String) async throws(MailServiceError) -> RuleSnapshot {
        let result = try ScriptResult(try await runner.call(.readRule, [.string(name)]))
        guard result.status == "ok", let item = result.payload.first else {
            throw Self.ruleError(result.status, name: name)
        }
        return try Self.decodeRule(item)
    }

    /// Creates a rule (`existingName` nil) or replaces the named one, then reads it back.
    public func saveRule(existingName: String?, spec: RuleScriptSpec) async throws(MailServiceError) -> RuleSnapshot {
        let conditions: [ScriptValue] = spec.conditions.map {
            .list([
                .string($0.type.scriptName), .string($0.qualifier.scriptName), .string($0.expression),
                .string($0.header ?? ""),
            ])
        }
        let encoded: ScriptValue = .list([
            .string(spec.name), .bool(spec.enabled), .bool(spec.allConditionsMustBeMet),
            .bool(spec.stopEvaluatingRules),
            .list(conditions), spec.moveTarget?.scriptValue ?? .list([]), spec.copyTarget?.scriptValue ?? .list([]),
            .bool(spec.markRead), .bool(spec.markFlagged), .int(spec.flagIndex ?? -1), .string(spec.color.rawValue),
            .bool(spec.highlightText), .bool(spec.delete),
        ])
        let result = try ScriptResult(try await runner.call(.saveRule, [.string(existingName ?? ""), encoded]))
        guard result.status == "ok", let item = result.payload.first else {
            throw Self.ruleError(result.status, name: existingName ?? spec.name)
        }
        return try Self.decodeRule(item)
    }

    public func deleteRule(named name: String) async throws(MailServiceError) {
        let result = try ScriptResult(try await runner.call(.deleteRule, [.string(name)]))
        guard result.status == "ok" else { throw Self.ruleError(result.status, name: name) }
    }

    /// Adds a reminder to Reminders' default list, due `secondsFromNow` from now; returns its ID (decision 0022).
    public func createReminder(name: String, body: String, secondsFromNow: Int) async throws(MailServiceError) -> String
    {
        let result = try ScriptResult(
            try await Self.reminders { () async throws(MailServiceError) -> ScriptValue in
                try await runner.call(
                    .createReminder, [.string(name), .string(body), .int(secondsFromNow)], timeout: Self.remindersLimit)
            })
        guard result.status == "ok", let id = result.payload.first?.stringValue, !id.isEmpty else {
            throw .internalError(reason: "Reminders returned \(result.status)")
        }
        return id
    }

    /// Deletes a reminder this server made. One already gone counts as deleted.
    public func deleteReminder(id: String) async throws(MailServiceError) {
        let result = try ScriptResult(
            try await Self.reminders { () async throws(MailServiceError) -> ScriptValue in
                try await runner.call(.deleteReminder, [.string(id)], timeout: Self.remindersLimit)
            })
        guard result.status == "ok" || result.status == "not_found" else {
            throw .internalError(reason: "Reminders returned \(result.status)")
        }
    }

    /// Long enough for the user to answer Reminders' first-use prompt: with a shorter limit the call times out, the
    /// reminder is still made once the user allows it, and nothing records it.
    public static let remindersLimit: Duration = .seconds(100)

    /// A refused Apple event in a Reminders handler is Reminders' permission, not Mail's.
    private static func reminders(_ call: () async throws(MailServiceError) -> ScriptValue)
        async throws(MailServiceError)
        -> ScriptValue
    {
        do throws(MailServiceError) {
            return try await call()
        } catch .permissionMissing(.automationMail) {
            throw .permissionMissing(.reminders)
        }
    }

    static func ruleError(_ status: String, name: String) -> MailServiceError {
        switch status {
        case "rule_not_found": .notFound(id: name)
        case "rule_ambiguous":
            .invalidArgument(field: "name", reason: "several rules have this name; rename one in Mail")
        case "exists": .invalidArgument(field: "name", reason: "a rule with this name already exists")
        case "mailbox_not_found": .notFound(id: "the rule's target mailbox")
        case "invalid_condition": .invalidArgument(field: "conditions", reason: "Mail doesn't accept this condition")
        case "invalid_color": .invalidArgument(field: "highlight_color", reason: "Mail doesn't accept this colour")
        case "not_deleted": .verificationFailed(id: name, reason: "the rule is still in Mail")
        default: .internalError(reason: "rule script returned \(status)")
        }
    }

    /// Decodes one snapshot. A condition type, qualifier or colour this build doesn't know is an error, not a guess.
    static func decodeRule(_ value: ScriptValue) throws(MailServiceError) -> RuleSnapshot {
        guard case .list(let f) = value, f.count == 17, let name = f[0].stringValue, let enabled = f[1].boolValue,
            let all = f[2].boolValue, let stop = f[3].boolValue, case .list(let rawConditions) = f[4],
            let markRead = f[7].boolValue, let markFlagged = f[8].boolValue, let flagIndex = f[9].intValue,
            let colorText = f[10].stringValue, let highlightText = f[11].boolValue, let delete = f[12].boolValue
        else { throw .internalError(reason: "rule snapshot has an unexpected shape") }
        var conditions: [RuleCondition] = []
        for raw in rawConditions {
            guard case .list(let c) = raw, c.count == 4, let typeText = c[0].stringValue,
                let qualifierText = c[1].stringValue
            else { throw .internalError(reason: "rule condition has an unexpected shape") }
            guard let type = RuleConditionType(scriptName: typeText),
                let qualifier = RuleQualifier(scriptName: qualifierText)
            else { throw .internalError(reason: "rule '\(name)' has a condition this version doesn't know") }
            let header = c[3].stringValue ?? ""
            conditions.append(
                RuleCondition(
                    type: type, qualifier: qualifier, expression: c[2].stringValue ?? "",
                    header: header.isEmpty ? nil : header))
        }
        func target(_ v: ScriptValue) -> MailboxRef? {
            guard case .list(let t) = v, t.count == 2, let account = t[0].stringValue, case .list(let path) = t[1]
            else { return nil }
            return MailboxRef(accountID: account, path: path.compactMap(\.stringValue))
        }
        guard let color = RuleColor(rawValue: colorText) else {
            throw .internalError(reason: "rule '\(name)' has a colour this version doesn't know")
        }
        return RuleSnapshot(
            name: name, enabled: enabled, allConditionsMustBeMet: all, stopEvaluatingRules: stop,
            conditions: conditions, moveTarget: target(f[5]), copyTarget: target(f[6]), markRead: markRead,
            markFlagged: markFlagged, flagIndex: flagIndex >= 0 ? flagIndex : nil, color: color,
            highlightText: highlightText, delete: delete, forwardTo: f[13].stringValue ?? "",
            redirectTo: f[14].stringValue ?? "", replyText: f[15].stringValue ?? "", playSound: f[16].stringValue ?? "")
    }

    // MARK: Organize

    public func moveMessage(_ ref: MessageRef, to destination: MailboxRef) async throws(MailServiceError)
        -> RelocationReadBack
    {
        try await relocate(.moveMessage, ref, destination)
    }

    public func copyMessage(_ ref: MessageRef, to destination: MailboxRef) async throws(MailServiceError)
        -> RelocationReadBack
    {
        try await relocate(.copyMessage, ref, destination)
    }

    /// Moves to the account's archive mailbox, which the caller resolves (Mail's dictionary has no archive role).
    public func archiveMessage(_ ref: MessageRef, archive: MailboxRef) async throws(MailServiceError)
        -> RelocationReadBack
    {
        try await relocate(.archiveMessage, ref, archive)
    }

    /// Moves to Trash. Never uses Mail's `delete`, which removes permanently when an account does not keep deleted
    /// messages (0002). With no `trash` mailbox, Mail's top-level Trash is used.
    public func trashMessage(_ ref: MessageRef, trash: MailboxRef?) async throws(MailServiceError)
        -> RelocationReadBack
    {
        try await relocate(.trashMessage, ref, trash)
    }

    public func discardDraft(_ ref: MessageRef, trash: MailboxRef?) async throws(MailServiceError)
        -> RelocationReadBack
    {
        try await relocate(.discardDraft, ref, trash)
    }

    public func setState(_ ref: MessageRef, change: MessageStateChange) async throws(MailServiceError) -> StateReadBack
    {
        if let color = change.flagColor, !(0...6).contains(color) {
            throw .invalidArgument(field: "flag_color", reason: "must be 0 through 6")
        }
        if change.flagged == false, change.flagColor != nil {
            throw .invalidArgument(field: "flag_color", reason: "cannot set a flag colour and clear the flag")
        }
        let value = try await runner.call(
            .setState,
            [
                ref.scriptValue, change.read.map { .bool($0) } ?? .null, change.flagged.map { .bool($0) } ?? .null,
                change.flagColor.map { .int($0) } ?? .null, change.junk.map { .bool($0) } ?? .null,
            ])
        let result = try ScriptResult(value)
        guard result.status == "ok", result.payload.count == 2 else { throw Self.messageError(result.status, ref: ref) }
        return StateReadBack(
            before: try Self.decodeFlags(result.payload[0]), after: try Self.decodeFlags(result.payload[1]))
    }

    // MARK: Mailboxes

    public func createMailbox(_ mailbox: MailboxRef) async throws(MailServiceError) -> MailboxReadBack {
        try Self.validateNewPath(mailbox)
        let result = try ScriptResult(try await runner.call(.makeMailbox, [mailbox.scriptValue]))
        return try Self.mailboxResult(result, mailbox: mailbox)
    }

    /// Renames the last path component in place. Moving a mailbox under another parent is not supported.
    public func renameMailbox(_ mailbox: MailboxRef, newName: String) async throws(MailServiceError) -> MailboxReadBack
    {
        try Self.validateLeaf(newName, field: "new_path")
        guard !mailbox.path.isEmpty else { throw .invalidArgument(field: "path", reason: "empty mailbox path") }
        let result = try ScriptResult(try await runner.call(.renameMailbox, [mailbox.scriptValue, .string(newName)]))
        return try Self.mailboxResult(result, mailbox: mailbox)
    }

    /// Deletes an empty mailbox with no children; anything else is refused with `policyDenied`.
    public func deleteMailbox(_ mailbox: MailboxRef) async throws(MailServiceError) {
        guard !mailbox.path.isEmpty else { throw .invalidArgument(field: "path", reason: "empty mailbox path") }
        let result = try ScriptResult(try await runner.call(.deleteMailbox, [mailbox.scriptValue]))
        switch result.status {
        case "ok": return
        case "mailbox_not_found": throw .notFound(id: mailbox.label)
        case "not_empty": throw .policyDenied(reason: "mailbox is not empty; only empty mailboxes can be deleted")
        case "not_deleted": throw .verificationFailed(id: mailbox.label, reason: "mailbox still exists after delete")
        case "delete_unsupported":
            throw .mailUnavailable(
                reason: "Mail's scripting interface cannot delete mailboxes on this macOS; delete it in Mail instead")
        default: throw .internalError(reason: "unexpected status \(result.status)")
        }
    }

    public var hasUnsettledExecution: Bool { get async { await runner.hasUnsettledExecution } }

    public func inspectRelocation(_ ref: MessageRef, destination: MailboxRef)
        async throws(MailServiceError) -> (source: Int, destination: Int)
    {
        let value = try await runner.call(.inspectRelocation, [ref.scriptValue, destination.scriptValue])
        let result = try ScriptResult(value)
        guard result.status == "ok" else { throw Self.messageError(result.status, ref: ref, destination: destination) }
        guard result.payload.count == 2, let source = result.payload[0].intValue,
            let target = result.payload[1].intValue, source >= 0, target >= 0
        else {
            throw .internalError(reason: "invalid relocation observation")
        }
        return (source, target)
    }

    // MARK: Decoding helpers

    private func relocate(_ handler: ScriptHandler, _ ref: MessageRef, _ destination: MailboxRef?)
        async throws(MailServiceError) -> RelocationReadBack
    {
        let value = try await runner.call(handler, [ref.scriptValue, Self.optional(destination?.scriptValue)])
        let result = try ScriptResult(value)
        guard result.status == "ok" else { throw Self.messageError(result.status, ref: ref, destination: destination) }
        let p = result.payload
        guard p.count == 4, let before = p[0].intValue, let after = p[1].intValue, let left = p[2].intValue,
            let library = p[3].intValue
        else { throw .internalError(reason: "unexpected relocation result") }
        return RelocationReadBack(
            destinationBefore: before, destinationAfter: after, remainingInSource: left,
            libraryID: library >= 0 ? library : nil)
    }

    static func pairs(_ addresses: [Address]) -> ScriptValue {
        .list(addresses.map { .list([.string($0.name ?? ""), .string($0.email)]) })
    }

    static func optional(_ value: ScriptValue?) -> ScriptValue { value ?? .list([]) }

    private static func validateLeaf(_ name: String, field: String) throws(MailServiceError) {
        if name.isEmpty { throw .invalidArgument(field: field, reason: "mailbox name is empty") }
        if name.contains("/") {
            throw .invalidArgument(field: field, reason: "mailbox name contains the path separator")
        }
    }

    private static func validateNewPath(_ mailbox: MailboxRef) throws(MailServiceError) {
        if mailbox.path.isEmpty { throw .invalidArgument(field: "path", reason: "empty mailbox path") }
        for component in mailbox.path { try validateLeaf(component, field: "path") }
    }

    private static func messageError(_ status: String, ref: MessageRef, destination: MailboxRef? = nil)
        -> MailServiceError
    {
        switch status {
        case "mailbox_not_found": return .notFound(id: ref.mailbox.label)
        case "not_found": return .notFound(id: ref.label)
        case "ambiguous": return .ambiguous(id: ref.label, candidateMailboxIDs: [ref.mailbox.id].compactMap { $0 })
        case "target_not_found": return .notFound(id: destination?.label ?? "trash")
        default: return .internalError(reason: "unexpected status \(status)")
        }
    }

    private static func mailboxResult(_ result: ScriptResult, mailbox: MailboxRef) throws(MailServiceError)
        -> MailboxReadBack
    {
        switch result.status {
        case "ok":
            guard let counts = result.payload.first?.listValue, counts.count == 2, let total = counts[0].intValue,
                let unread = counts[1].intValue
            else { throw .internalError(reason: "unexpected mailbox result") }
            return MailboxReadBack(totalCount: total, unreadCount: unread)
        case "account_not_found": throw .notFound(id: mailbox.accountID)
        case "mailbox_not_found": throw .notFound(id: mailbox.label)
        case "parent_not_found": throw .notFound(id: mailbox.path.dropLast().joined(separator: "/"))
        case "exists": throw .invalidArgument(field: "path", reason: "a mailbox with that name already exists")
        case "not_created", "not_renamed":
            throw .verificationFailed(id: mailbox.label, reason: "Mail did not report the mailbox after the change")
        default: throw .internalError(reason: "unexpected status \(result.status)")
        }
    }

    private static func composeResult(
        _ value: ScriptValue, accountID: String?, replacing: MessageRef?, original: MessageRef?
    ) throws(MailServiceError) -> ComposeReadBack {
        let result = try ScriptResult(value)
        let p = result.payload
        switch result.status {
        case "sent", "saved":
            guard p.count == 3 else { throw .internalError(reason: "unexpected compose result") }
            let sent = result.status == "sent" ? p[0].boolValue : nil
            let draft = p[1].isNull ? nil : try decodeSnapshot(p[1])
            if result.status == "sent", sent == nil { throw .internalError(reason: "unexpected send result") }
            if result.status == "saved", draft == nil {
                throw .internalError(reason: "saved draft missing from result")
            }
            return ComposeReadBack(sent: sent, draft: draft, replacedDraftDiscarded: p[2].boolValue)
        case "draft_not_located":
            throw .verificationFailed(id: original?.label ?? "draft", reason: "saved draft not found in Drafts")
        case "draft_ambiguous":
            throw .verificationFailed(id: original?.label ?? "draft", reason: "several drafts match the saved draft")
        case "signature_not_found":
            throw .invalidArgument(
                field: "signature", reason: "Mail has no signature with this name; see list_signatures")
        case "attachment_missing":
            let index = p.first?.intValue ?? 0
            throw .invalidArgument(field: "attachment_paths", reason: "file \(index) does not exist or is unreadable")
        case "account_not_found": throw .notFound(id: accountID ?? "account")
        case "from_requires_account":
            throw .invalidArgument(field: "from", reason: "a sender address needs an account_id")
        case "from_not_allowed":
            throw .invalidArgument(field: "from", reason: "not an address of the chosen account")
        case "trash_not_found": throw .notFound(id: "trash")
        case "mailbox_not_found", "not_found", "ambiguous":
            guard let original else { throw .internalError(reason: "unexpected status \(result.status)") }
            throw messageError(result.status, ref: original)
        case "replace_mailbox_not_found", "replace_not_found", "replace_ambiguous":
            guard let replacing else { throw .internalError(reason: "unexpected status \(result.status)") }
            throw messageError(String(result.status.dropFirst("replace_".count)), ref: replacing)
        default: throw .internalError(reason: "unexpected status \(result.status)")
        }
    }

    static func decodeFlags(_ value: ScriptValue) throws(MailServiceError) -> MessageFlags {
        guard let l = value.listValue, l.count == 4, let read = l[0].boolValue, let flagged = l[1].boolValue,
            let index = l[2].intValue, let junk = l[3].boolValue
        else { throw .internalError(reason: "unexpected flags result") }
        return MessageFlags(read: read, flagged: flagged, flagColor: flagged && index >= 0 ? index : nil, junk: junk)
    }

    static func decodeSnapshot(_ value: ScriptValue) throws(MailServiceError) -> DraftSnapshot {
        guard let l = value.listValue, l.count == 10 || l.count == 11, let library = l[0].intValue,
            let subject = l[2].stringValue,
            let sender = l[3].stringValue, let to = decodePairs(l[4]), let cc = decodePairs(l[5]),
            let bcc = decodePairs(l[6]), let body = l[7].stringValue, let names = l[8].listValue
        else { throw .internalError(reason: "unexpected message snapshot") }
        var header: String?
        if let raw = l[1].stringValue {
            header = MessageRef(messageIDHeader: raw, mailbox: .init(accountID: "", path: [])).bareHeader
        }
        return DraftSnapshot(
            libraryID: library, messageIDHeader: header, subject: subject, sender: sender, to: to, cc: cc, bcc: bcc,
            body: body, attachmentNames: names.compactMap { $0.stringValue }, headers: l[9].stringValue ?? "",
            source: l.count == 11 ? l[10].stringValue.flatMap { $0.isEmpty ? nil : $0 } : nil)
    }

    private static func decodePairs(_ value: ScriptValue) -> [Address]? {
        guard let items = value.listValue else { return nil }
        var out: [Address] = []
        for item in items {
            guard let pair = item.listValue, pair.count == 2, let name = pair[0].stringValue,
                let email = pair[1].stringValue
            else { return nil }
            out.append(Address(name: name.isEmpty ? nil : name, email: email))
        }
        return out
    }
}
