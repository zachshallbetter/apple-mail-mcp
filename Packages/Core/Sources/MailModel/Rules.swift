import Foundation

// Mail rules (decision 0020). Rules are addressed by name; a digest of a rule as read guards every change.

/// What a rule condition tests. Raw values are the API's; `scriptName` is Mail's.
public enum RuleConditionType: String, Codable, Sendable, Hashable, CaseIterable {
    case account
    case anyRecipient = "any_recipient"
    case cc
    case everyMessage = "every_message"
    case from
    case headerKey = "header_key"
    case messageContent = "message_content"
    case junk
    case senderInContacts = "sender_in_contacts"
    case senderInPreviousRecipients = "sender_in_previous_recipients"
    case senderInGroup = "sender_in_group"
    case senderNotInContacts = "sender_not_in_contacts"
    case senderNotInPreviousRecipients = "sender_not_in_previous_recipients"
    case senderNotInGroup = "sender_not_in_group"
    case senderIsVIP = "sender_is_vip"
    case subject
    case to
    case toOrCc = "to_or_cc"
    case attachmentType = "attachment_type"

    public var scriptName: String {
        switch self {
        case .account: "account"
        case .anyRecipient: "any recipient"
        case .cc: "cc header"
        case .everyMessage: "matches every message"
        case .from: "from header"
        case .headerKey: "header key"
        case .messageContent: "message content"
        case .junk: "message is junk mail"
        case .senderInContacts: "sender is in my contacts"
        case .senderInPreviousRecipients: "sender is in my previous recipients"
        case .senderInGroup: "sender is member of group"
        case .senderNotInContacts: "sender is not in my contacts"
        case .senderNotInPreviousRecipients: "sender is not in my previous recipients"
        case .senderNotInGroup: "sender is not member of group"
        case .senderIsVIP: "sender is VIP"
        case .subject: "subject header"
        case .to: "to header"
        case .toOrCc: "to or cc header"
        case .attachmentType: "attachment type"
        }
    }

    public init?(scriptName: String) {
        guard let match = Self.allCases.first(where: { $0.scriptName == scriptName }) else { return nil }
        self = match
    }
}

public enum RuleQualifier: String, Codable, Sendable, Hashable, CaseIterable {
    case contains
    case doesNotContain = "does_not_contain"
    case beginsWith = "begins_with"
    case endsWith = "ends_with"
    case equalTo = "equal_to"
    case lessThan = "less_than"
    case greaterThan = "greater_than"
    case none

    public var scriptName: String {
        switch self {
        case .contains: "does contain value"
        case .doesNotContain: "does not contain value"
        case .beginsWith: "begins with value"
        case .endsWith: "ends with value"
        case .equalTo: "equal to value"
        case .lessThan: "less than value"
        case .greaterThan: "greater than value"
        case .none: "none"
        }
    }

    public init?(scriptName: String) {
        guard let match = Self.allCases.first(where: { $0.scriptName == scriptName }) else { return nil }
        self = match
    }
}

/// Mail's message highlight colours. `other` appears on rules made in Mail and can't be set.
public enum RuleColor: String, Codable, Sendable, Hashable, CaseIterable {
    case none, red, orange, yellow, green, blue, purple, gray, other
}

public struct RuleCondition: Codable, Sendable, Hashable {
    public var type: RuleConditionType
    public var qualifier: RuleQualifier
    public var expression: String
    /// The header name, for `header_key` conditions.
    public var header: String?

    public init(type: RuleConditionType, qualifier: RuleQualifier, expression: String, header: String? = nil) {
        self.type = type
        self.qualifier = qualifier
        self.expression = expression
        self.header = header
    }
}

/// A rule's target mailbox as Mail names it: account ("" outside any account) and path. `mailboxID` is the
/// project ID when the index knows that mailbox.
public struct RuleTarget: Codable, Sendable, Hashable {
    public var mailboxID: String?
    public var accountID: String
    public var path: [String]

    public init(mailboxID: String?, accountID: String, path: [String]) {
        self.mailboxID = mailboxID
        self.accountID = accountID
        self.path = path
    }
}

/// The actions a client may set (decision 0020: no forward, redirect, reply or sound).
public struct RuleActions: Codable, Sendable, Hashable {
    public var moveTo: RuleTarget?
    public var copyTo: RuleTarget?
    public var markRead: Bool
    public var markFlagged: Bool
    /// Mail flag colour index 0-6, with `markFlagged`.
    public var flagColor: Int?
    public var highlightColor: RuleColor
    /// Colour the text instead of the background.
    public var highlightText: Bool
    /// Move to Trash.
    public var delete: Bool

    public init(
        moveTo: RuleTarget? = nil, copyTo: RuleTarget? = nil, markRead: Bool = false, markFlagged: Bool = false,
        flagColor: Int? = nil, highlightColor: RuleColor = .none, highlightText: Bool = false, delete: Bool = false
    ) {
        self.moveTo = moveTo
        self.copyTo = copyTo
        self.markRead = markRead
        self.markFlagged = markFlagged
        self.flagColor = flagColor
        self.highlightColor = highlightColor
        self.highlightText = highlightText
        self.delete = delete
    }
}

/// A rule as Mail has it. `sendingActions` names any forward, redirect, reply or sound action the rule carries
/// (made in Mail; a client can't set these). `digest` covers every field and guards changes.
public struct MailRule: Codable, Sendable, Hashable {
    public var name: String
    public var enabled: Bool
    public var allConditionsMustBeMet: Bool
    public var stopEvaluatingRules: Bool
    public var conditions: [RuleCondition]
    public var actions: RuleActions
    public var sendingActions: [String]
    public var digest: String

    public init(
        name: String, enabled: Bool, allConditionsMustBeMet: Bool, stopEvaluatingRules: Bool,
        conditions: [RuleCondition], actions: RuleActions, sendingActions: [String], digest: String
    ) {
        self.name = name
        self.enabled = enabled
        self.allConditionsMustBeMet = allConditionsMustBeMet
        self.stopEvaluatingRules = stopEvaluatingRules
        self.conditions = conditions
        self.actions = actions
        self.sendingActions = sendingActions
        self.digest = digest
    }
}

// MARK: Changes (decision 0020)

/// The actions a client asks for, with target mailboxes by project ID.
public struct RuleSpecActions: Codable, Sendable, Hashable {
    public var moveToMailboxID: String?
    public var copyToMailboxID: String?
    public var markRead: Bool
    public var markFlagged: Bool
    public var flagColor: Int?
    public var highlightColor: RuleColor
    public var highlightText: Bool
    public var delete: Bool

    public init(
        moveToMailboxID: String? = nil, copyToMailboxID: String? = nil, markRead: Bool = false,
        markFlagged: Bool = false, flagColor: Int? = nil, highlightColor: RuleColor = .none,
        highlightText: Bool = false, delete: Bool = false
    ) {
        self.moveToMailboxID = moveToMailboxID
        self.copyToMailboxID = copyToMailboxID
        self.markRead = markRead
        self.markFlagged = markFlagged
        self.flagColor = flagColor
        self.highlightColor = highlightColor
        self.highlightText = highlightText
        self.delete = delete
    }
}

/// A whole rule as a client asks for it: creating sets all of it, updating replaces all of it.
public struct RuleSpec: Codable, Sendable, Hashable {
    public static let maxConditions = 20
    public static let maxNameCharacters = 120
    public static let maxExpressionCharacters = 500

    public var name: String
    public var enabled: Bool
    public var allConditionsMustBeMet: Bool
    public var stopEvaluatingRules: Bool
    public var conditions: [RuleCondition]
    public var actions: RuleSpecActions

    public init(
        name: String, enabled: Bool = true, allConditionsMustBeMet: Bool = true, stopEvaluatingRules: Bool = false,
        conditions: [RuleCondition], actions: RuleSpecActions
    ) {
        self.name = name
        self.enabled = enabled
        self.allConditionsMustBeMet = allConditionsMustBeMet
        self.stopEvaluatingRules = stopEvaluatingRules
        self.conditions = conditions
        self.actions = actions
    }
}

public enum RuleChangeKind: String, Codable, Sendable, Hashable, CaseIterable { case create, update, delete }

/// `create` takes `spec`; `update` takes `name`, `ruleDigest` and `spec`; `delete` takes `name` and `ruleDigest`.
public struct RuleChangeRequest: Codable, Sendable, Hashable {
    public var kind: RuleChangeKind
    public var name: String?
    public var ruleDigest: String?
    public var spec: RuleSpec?

    public init(kind: RuleChangeKind, name: String? = nil, ruleDigest: String? = nil, spec: RuleSpec? = nil) {
        self.kind = kind
        self.name = name
        self.ruleDigest = ruleDigest
        self.spec = spec
    }
}

public enum RuleChangeState: String, Codable, Sendable, Hashable, CaseIterable {
    case pendingConfirmation = "pending_confirmation"
    case applied, declined, expired, failed
}

public struct RuleChangeStatus: Codable, Sendable, Hashable {
    public var confirmationID: String
    public var state: RuleChangeState
    public var kind: RuleChangeKind
    /// The rule's name after the change (before it, for a delete).
    public var name: String
    /// The rule as Mail has it after an applied create or update.
    public var rule: MailRule?
    public var error: MailServiceError?

    public init(
        confirmationID: String, state: RuleChangeState, kind: RuleChangeKind, name: String, rule: MailRule? = nil,
        error: MailServiceError? = nil
    ) {
        self.confirmationID = confirmationID
        self.state = state
        self.kind = kind
        self.name = name
        self.rule = rule
        self.error = error
    }
}

/// What the host app shows to confirm a rule change: display-safe lines for the rule before and after.
public struct RuleChangePrompt: Codable, Sendable, Hashable {
    public var confirmationID: String
    public var digest: String
    public var kind: RuleChangeKind
    public var name: String
    /// The rule as it is now (empty for a create).
    public var before: [String]
    /// The rule as it will be (empty for a delete).
    public var after: [String]
    /// Things the user should know, such as sending actions set in Mail that the change keeps.
    public var notes: [String]
    public var expiresAt: Date

    public init(
        confirmationID: String, digest: String, kind: RuleChangeKind, name: String, before: [String],
        after: [String], notes: [String], expiresAt: Date
    ) {
        self.confirmationID = confirmationID
        self.digest = digest
        self.kind = kind
        self.name = name
        self.before = before
        self.after = after
        self.notes = notes
        self.expiresAt = expiresAt
    }
}

/// Everything the host app may be asked to confirm (decisions 0017, 0020, 0022). Decoding an unknown kind fails.
public enum ConfirmationRequest: Codable, Sendable, Hashable {
    case send(ConfirmationPrompt)
    case ruleChange(RuleChangePrompt)
    case snooze(SnoozePrompt)
    case scheduledSend(ScheduledSendPrompt)
    case cleanupChange(CleanupPrompt)

    public var confirmationID: String {
        switch self {
        case .send(let prompt): prompt.confirmationID
        case .ruleChange(let prompt): prompt.confirmationID
        case .snooze(let prompt): prompt.confirmationID
        case .scheduledSend(let prompt): prompt.confirmationID
        case .cleanupChange(let prompt): prompt.confirmationID
        }
    }

    public var digest: String {
        switch self {
        case .send(let prompt): prompt.digest
        case .ruleChange(let prompt): prompt.digest
        case .snooze(let prompt): prompt.digest
        case .scheduledSend(let prompt): prompt.digest
        case .cleanupChange(let prompt): prompt.digest
        }
    }

    public var expiresAt: Date {
        switch self {
        case .send(let prompt): prompt.expiresAt
        case .ruleChange(let prompt): prompt.expiresAt
        case .snooze(let prompt): prompt.expiresAt
        case .scheduledSend(let prompt): prompt.expiresAt
        case .cleanupChange(let prompt): prompt.expiresAt
        }
    }
}
