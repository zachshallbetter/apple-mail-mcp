import CryptoKit
import Foundation
import MailIdentity
import MailIndex
import MailModel
import MailPolicy
import MailScripting

// Mail rules (decision 0020). Listing reads Mail. A create, update or delete only opens a confirmation; the change
// is applied after the user confirms it in the host app, exactly as confirmed: the rule is read again and must still
// match what was shown, and the result is read back and checked.

/// One rule change, from request to outcome.
struct RuleChangeRecord: Sendable {
    var kind: RuleChangeKind
    /// The rule's current name, for an update or delete.
    var existingName: String?
    /// Digest of the rule as shown in the confirmation (update, delete).
    var beforeDigest: String?
    /// What to save (create, update).
    var spec: RuleScriptSpec?
    var prompt: RuleChangePrompt
    var state: RuleChangeState
    var deadline: Date
    var rule: MailRule?
    var error: MailServiceError?

    var displayName: String { spec?.name ?? existingName ?? "" }
}

extension AppleMailWriteService {
    static let maxRetainedRuleChanges = 256

    public func listRules() async throws(MailServiceError) -> [MailRule] {
        if let reason = decide(.listRules, []) { throw .policyDenied(reason: reason.rawValue) }
        var rules: [MailRule] = []
        for snapshot in try await bridge.listRules() { rules.append(try await mailRule(snapshot)) }
        return rules
    }

    public func requestRuleChange(_ request: RuleChangeRequest) async throws(MailServiceError) -> RuleChangeStatus {
        let operation: WriteOperation =
            switch request.kind {
            case .create: .createRule
            case .update: .updateRule
            case .delete: .deleteRule
            }
        let id = Self.randomRuleChangeID()
        // A rule acts on mail in every account, so it can't be kept inside an account allowlist.
        if settings.accountAllowlist != nil {
            try await record(operation, .denied, ids: [id], reason: .accountNotAllowed)
            throw .policyDenied(reason: DenyReason.accountNotAllowed.rawValue)
        }
        if let reason = decide(operation, []) {
            try await record(operation, .denied, ids: [id], reason: Self.auditReason(reason))
            throw .policyDenied(reason: reason.rawValue)
        }

        var before: RuleSnapshot?
        if request.kind != .create {
            guard let name = request.name, !name.isEmpty else {
                throw .invalidArgument(field: "name", reason: "name the rule to change")
            }
            guard let wanted = request.ruleDigest, !wanted.isEmpty else {
                throw .invalidArgument(field: "rule_digest", reason: "pass the rule_digest from list_rules")
            }
            let current = try await bridge.readRule(named: name)
            guard try Self.digest(of: current) == wanted else { throw .ruleChanged(name: name) }
            before = current
        }
        var spec: RuleScriptSpec?
        if request.kind != .delete {
            guard let given = request.spec else { throw .invalidArgument(field: "rule", reason: "describe the rule") }
            try Self.validate(given)
            spec = try await scriptSpec(given)
        }

        let expires = clock.now().addingTimeInterval(settings.confirmationTimeout)
        var notes: [String] = []
        if let before, !before.sendingActions.isEmpty {
            let kinds = before.sendingActions.joined(separator: ", ")
            notes.append(
                request.kind == .delete
                    ? "This rule also has \(kinds) set in Mail; deleting it removes those too."
                    : "This rule also has \(kinds) set in Mail. They stay as they are.")
        }
        if spec?.delete == true { notes.append("Matching messages will be moved to Trash.") }
        let changeDigest = try Self.changeDigest(
            kind: request.kind, existingName: request.name, beforeDigest: before.map(Self.digest(of:)), spec: spec)
        let prompt = RuleChangePrompt(
            confirmationID: id, digest: changeDigest, kind: request.kind,
            name: TextSafety.displayLine(spec?.name ?? request.name ?? "", limit: 120),
            before: before.map(Self.describe) ?? [], after: spec.map(Self.describe) ?? [], notes: notes,
            expiresAt: expires)
        let change = RuleChangeRecord(
            kind: request.kind, existingName: request.name, beforeDigest: try before.map(Self.digest(of:)), spec: spec,
            prompt: prompt, state: .pendingConfirmation, deadline: expires)
        try await record(operation, .pending, ids: [id], digests: [.rule: changeDigest])
        ruleChanges[id] = change
        pruneRuleChanges()
        return status(id, change)
    }

    public func ruleChangeStatus(confirmationID: String) async throws(MailServiceError) -> RuleChangeStatus {
        guard var change = ruleChanges[confirmationID] else { throw .notFound(id: confirmationID) }
        if change.state == .pendingConfirmation, clock.now() > change.deadline {
            change.state = .expired
            ruleChanges[confirmationID] = change
            try? await record(Self.operation(change.kind), .expired, ids: [confirmationID], reason: .deadlinePassed)
        }
        return status(confirmationID, change)
    }

    /// The prompt for a pending change, for the host app. Nil when it isn't pending. Like `confirmSend`, this and
    /// the two calls below are not in `MailWriteService`: only the confirmation path holds the concrete service.
    public func ruleChangePrompt(confirmationID: String) -> RuleChangePrompt? {
        guard let change = ruleChanges[confirmationID], change.state == .pendingConfirmation,
            clock.now() <= change.deadline
        else { return nil }
        return change.prompt
    }

    public func declineRuleChange(confirmationID: String) async {
        guard var change = ruleChanges[confirmationID], change.state == .pendingConfirmation else { return }
        change.state = .declined
        ruleChanges[confirmationID] = change
        try? await record(Self.operation(change.kind), .declined, ids: [confirmationID], reason: .userDeclined)
    }

    /// Applies a confirmed change exactly as shown: the rule must still match, and the result is read back.
    @discardableResult
    public func applyRuleChange(confirmationID: String) async -> RuleChangeStatus? {
        guard var change = ruleChanges[confirmationID], change.state == .pendingConfirmation else { return nil }
        let operation = Self.operation(change.kind)
        guard clock.now() <= change.deadline else {
            change.state = .expired
            ruleChanges[confirmationID] = change
            try? await record(operation, .expired, ids: [confirmationID], reason: .deadlinePassed)
            return status(confirmationID, change)
        }
        do throws(MailServiceError) {
            if let name = change.existingName {
                let current = try await bridge.readRule(named: name)
                guard try Self.digest(of: current) == change.beforeDigest else { throw .ruleChanged(name: name) }
            }
            switch change.kind {
            case .create, .update:
                guard let spec = change.spec else { throw .internalError(reason: "rule change without a rule") }
                let saved = try await bridge.saveRule(existingName: change.existingName, spec: spec)
                // A created rule must carry no sending action; an updated one keeps those it had in Mail.
                guard Self.matches(saved, spec), change.kind == .update || saved.sendingActions.isEmpty else {
                    throw .verificationFailed(id: spec.name, reason: "Mail's rule differs from the one confirmed")
                }
                change.rule = try await mailRule(saved)
            case .delete:
                try await bridge.deleteRule(named: change.existingName ?? "")
            }
            change.state = .applied
            ruleChanges[confirmationID] = change
            try? await record(operation, .verified, ids: [confirmationID], digests: [.rule: change.prompt.digest])
        } catch {
            change.state = .failed
            change.error = error
            ruleChanges[confirmationID] = change
            try? await record(operation, .failed, ids: [confirmationID], reason: .verificationFailed)
        }
        return status(confirmationID, change)
    }

    // MARK: Helpers

    static func operation(_ kind: RuleChangeKind) -> WriteOperation {
        switch kind {
        case .create: .createRule
        case .update: .updateRule
        case .delete: .deleteRule
        }
    }

    /// `rul_` plus 32 lower-case hex characters.
    static func randomRuleChangeID() -> String {
        var generator = SystemRandomNumberGenerator()
        return "rul_" + [generator.next(), generator.next()].map { String(format: "%016llx", $0) }.joined()
    }

    private func status(_ id: String, _ change: RuleChangeRecord) -> RuleChangeStatus {
        RuleChangeStatus(
            confirmationID: id, state: change.state, kind: change.kind, name: change.displayName, rule: change.rule,
            error: change.error)
    }

    /// Keeps the newest settled changes when there are too many; pending ones always stay.
    private func pruneRuleChanges() {
        guard ruleChanges.count > Self.maxRetainedRuleChanges else { return }
        let settled = ruleChanges.filter { $0.value.state != .pendingConfirmation }
            .sorted { $0.value.deadline < $1.value.deadline }
        for (id, _) in settled.prefix(ruleChanges.count - Self.maxRetainedRuleChanges) { ruleChanges[id] = nil }
    }

    /// A snapshot as clients see it: target mailboxes with project IDs where the index knows them, and its digest.
    private func mailRule(_ snapshot: RuleSnapshot) async throws(MailServiceError) -> MailRule {
        func target(_ ref: MailboxRef?) async throws(MailServiceError) -> RuleTarget? {
            guard let ref else { return nil }
            let known =
                ref.accountID.isEmpty ? nil : try await resolver.mailbox(accountID: ref.accountID, path: ref.path)
            return RuleTarget(mailboxID: known?.id, accountID: ref.accountID, path: ref.path)
        }
        let actions = RuleActions(
            moveTo: try await target(snapshot.moveTarget), copyTo: try await target(snapshot.copyTarget),
            markRead: snapshot.markRead, markFlagged: snapshot.markFlagged, flagColor: snapshot.flagIndex,
            highlightColor: snapshot.color, highlightText: snapshot.highlightText, delete: snapshot.delete)
        return MailRule(
            name: snapshot.name, enabled: snapshot.enabled, allConditionsMustBeMet: snapshot.allConditionsMustBeMet,
            stopEvaluatingRules: snapshot.stopEvaluatingRules, conditions: snapshot.conditions, actions: actions,
            sendingActions: snapshot.sendingActions, digest: try Self.digest(of: snapshot))
    }

    /// Resolves the spec's mailbox IDs to Mail addresses.
    private func scriptSpec(_ spec: RuleSpec) async throws(MailServiceError) -> RuleScriptSpec {
        func ref(_ id: String?) async throws(MailServiceError) -> MailboxRef? {
            guard let id else { return nil }
            return mailboxRef(try await resolver.mailbox(id: id))
        }
        return RuleScriptSpec(
            name: spec.name, enabled: spec.enabled, allConditionsMustBeMet: spec.allConditionsMustBeMet,
            stopEvaluatingRules: spec.stopEvaluatingRules, conditions: spec.conditions,
            moveTarget: try await ref(spec.actions.moveToMailboxID),
            copyTarget: try await ref(spec.actions.copyToMailboxID),
            markRead: spec.actions.markRead, markFlagged: spec.actions.markFlagged,
            flagIndex: spec.actions.markFlagged ? spec.actions.flagColor : nil, color: spec.actions.highlightColor,
            highlightText: spec.actions.highlightText, delete: spec.actions.delete)
    }

    static func validate(_ spec: RuleSpec) throws(MailServiceError) {
        let name = spec.name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name == spec.name, spec.name.count <= RuleSpec.maxNameCharacters,
            TextSafety.displayLine(spec.name, limit: RuleSpec.maxNameCharacters) == spec.name
        else {
            throw .invalidArgument(
                field: "name",
                reason: "1 to \(RuleSpec.maxNameCharacters) visible characters, no leading or trailing space")
        }
        guard (1...RuleSpec.maxConditions).contains(spec.conditions.count) else {
            throw .invalidArgument(field: "conditions", reason: "1 to \(RuleSpec.maxConditions) conditions")
        }
        for condition in spec.conditions {
            guard condition.expression.count <= RuleSpec.maxExpressionCharacters,
                TextSafety.displayLine(condition.expression, limit: Int.max) == condition.expression
            else {
                throw .invalidArgument(
                    field: "conditions", reason: "an expression is too long or has control characters")
            }
            if condition.type == .headerKey, (condition.header ?? "").isEmpty {
                throw .invalidArgument(field: "conditions", reason: "a header_key condition needs a header")
            }
        }
        if let color = spec.actions.flagColor, !(0...6).contains(color) || !spec.actions.markFlagged {
            throw .invalidArgument(field: "flag_color", reason: "0 to 6, with mark_flagged")
        }
        if spec.actions.highlightColor == .other {
            throw .invalidArgument(field: "highlight_color", reason: "choose a named colour")
        }
    }

    /// True when Mail's rule has every field the spec set.
    static func matches(_ rule: RuleSnapshot, _ spec: RuleScriptSpec) -> Bool {
        rule.name == spec.name && rule.enabled == spec.enabled
            && rule.allConditionsMustBeMet == spec.allConditionsMustBeMet
            && rule.stopEvaluatingRules == spec.stopEvaluatingRules && rule.conditions == spec.conditions
            && rule.moveTarget.map { [$0.accountID] + $0.path } == spec.moveTarget.map { [$0.accountID] + $0.path }
            && rule.copyTarget.map { [$0.accountID] + $0.path } == spec.copyTarget.map { [$0.accountID] + $0.path }
            && rule.markRead == spec.markRead && rule.markFlagged == spec.markFlagged
            && (spec.flagIndex == nil || rule.flagIndex == spec.flagIndex) && rule.color == spec.color
            && rule.highlightText == spec.highlightText && rule.delete == spec.delete
    }

    // MARK: Digests

    /// SHA-256 over every field of a rule as Mail has it, through the canonical serializer, in a fixed order.
    static func digest(of rule: RuleSnapshot) throws(MailServiceError) -> String {
        var fields = [
            "rule-r1", rule.name, flag(rule.enabled), flag(rule.allConditionsMustBeMet), flag(rule.stopEvaluatingRules),
            String(rule.conditions.count),
        ]
        for c in rule.conditions { fields += [c.type.rawValue, c.qualifier.rawValue, c.expression, c.header ?? ""] }
        fields += targetFields(rule.moveTarget) + targetFields(rule.copyTarget)
        fields += [
            flag(rule.markRead), flag(rule.markFlagged), rule.flagIndex.map(String.init) ?? "", rule.color.rawValue,
            flag(rule.highlightText), flag(rule.delete), rule.forwardTo, rule.redirectTo, rule.replyText,
            rule.playSound,
        ]
        return try hash(fields)
    }

    /// What a confirmation covers: the kind, the rule it changes as shown, and every field it will set.
    static func changeDigest(
        kind: RuleChangeKind, existingName: String?, beforeDigest: String?, spec: RuleScriptSpec?
    ) throws(MailServiceError) -> String {
        var fields = ["rule-change-r1", kind.rawValue, existingName ?? "", beforeDigest ?? "", spec == nil ? "0" : "1"]
        if let spec {
            fields += [
                spec.name, flag(spec.enabled), flag(spec.allConditionsMustBeMet), flag(spec.stopEvaluatingRules),
                String(spec.conditions.count),
            ]
            for c in spec.conditions {
                fields += [c.type.rawValue, c.qualifier.rawValue, c.expression, c.header ?? ""]
            }
            fields += targetFields(spec.moveTarget) + targetFields(spec.copyTarget)
            fields += [
                flag(spec.markRead), flag(spec.markFlagged), spec.flagIndex.map(String.init) ?? "",
                spec.color.rawValue, flag(spec.highlightText), flag(spec.delete),
            ]
        }
        return try hash(fields)
    }

    private static func flag(_ value: Bool) -> String { value ? "1" : "0" }

    private static func targetFields(_ ref: MailboxRef?) -> [String] {
        guard let ref else { return ["0"] }
        return ["1", ref.accountID, String(ref.path.count)] + ref.path
    }

    private static func hash(_ fields: [String]) throws(MailServiceError) -> String {
        do {
            let bytes = try CanonicalSerializer.serialize(fields)
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        } catch {
            throw .internalError(reason: "rule digest unavailable")
        }
    }

    // MARK: Description for the confirmation

    static func describe(_ rule: RuleSnapshot) -> [String] {
        describe(
            name: rule.name, enabled: rule.enabled, all: rule.allConditionsMustBeMet, conditions: rule.conditions,
            move: rule.moveTarget, copy: rule.copyTarget, markRead: rule.markRead, markFlagged: rule.markFlagged,
            flagIndex: rule.flagIndex, color: rule.color, highlightText: rule.highlightText, delete: rule.delete,
            stop: rule.stopEvaluatingRules)
    }

    static func describe(_ spec: RuleScriptSpec) -> [String] {
        describe(
            name: spec.name, enabled: spec.enabled, all: spec.allConditionsMustBeMet, conditions: spec.conditions,
            move: spec.moveTarget, copy: spec.copyTarget, markRead: spec.markRead, markFlagged: spec.markFlagged,
            flagIndex: spec.flagIndex, color: spec.color, highlightText: spec.highlightText, delete: spec.delete,
            stop: spec.stopEvaluatingRules)
    }

    // swiftlint:disable:next function_parameter_count
    private static func describe(
        name: String, enabled: Bool, all: Bool, conditions: [RuleCondition], move: MailboxRef?, copy: MailboxRef?,
        markRead: Bool, markFlagged: Bool, flagIndex: Int?, color: RuleColor, highlightText: Bool, delete: Bool,
        stop: Bool
    ) -> [String] {
        func safe(_ text: String) -> String { TextSafety.displayLine(text, limit: 200) }
        var lines = ["“\(safe(name))”, " + (enabled ? "on" : "off")]
        lines.append(
            conditions.count == 1 ? "When:" : (all ? "When all of these are true:" : "When any of these is true:"))
        for c in conditions {
            let subject = c.type == .headerKey ? "Header “\(safe(c.header ?? ""))”" : label(c.type)
            let test = c.qualifier == .none ? "" : " \(label(c.qualifier)) “\(safe(c.expression))”"
            lines.append("  • " + subject + test)
        }
        var actions: [String] = []
        if let move { actions.append("Move to " + safe(move.path.joined(separator: "/"))) }
        if let copy { actions.append("Copy to " + safe(copy.path.joined(separator: "/"))) }
        if markRead { actions.append("Mark as read") }
        if markFlagged { actions.append("Flag" + (flagIndex.map { " (colour \($0))" } ?? "")) }
        if color != .none { actions.append("Colour " + (highlightText ? "text " : "") + color.rawValue) }
        if delete { actions.append("Move to Trash") }
        if stop { actions.append("Stop evaluating rules") }
        lines.append("Then:")
        lines += actions.isEmpty ? ["  • Nothing"] : actions.map { "  • " + $0 }
        return lines
    }

    private static func label(_ type: RuleConditionType) -> String {
        switch type {
        case .account: "Account"
        case .anyRecipient: "Any recipient"
        case .cc: "Cc"
        case .everyMessage: "Every message"
        case .from: "From"
        case .headerKey: "Header"
        case .messageContent: "Message content"
        case .junk: "Message is junk"
        case .senderInContacts: "Sender is in Contacts"
        case .senderInPreviousRecipients: "Sender is a previous recipient"
        case .senderInGroup: "Sender is in group"
        case .senderNotInContacts: "Sender is not in Contacts"
        case .senderNotInPreviousRecipients: "Sender is not a previous recipient"
        case .senderNotInGroup: "Sender is not in group"
        case .senderIsVIP: "Sender is a VIP"
        case .subject: "Subject"
        case .to: "To"
        case .toOrCc: "To or Cc"
        case .attachmentType: "Attachment type"
        }
    }

    private static func label(_ qualifier: RuleQualifier) -> String {
        switch qualifier {
        case .contains: "contains"
        case .doesNotContain: "does not contain"
        case .beginsWith: "begins with"
        case .endsWith: "ends with"
        case .equalTo: "is"
        case .lessThan: "is less than"
        case .greaterThan: "is greater than"
        case .none: ""
        }
    }
}
