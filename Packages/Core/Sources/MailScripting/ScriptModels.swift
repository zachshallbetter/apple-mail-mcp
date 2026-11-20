import MailModel

/// A mailbox as Mail names it: account ID plus path components (not a joined path, so names containing the
/// separator stay unambiguous). `id` is the project mailbox ID (0004), used only to fill typed errors.
public struct MailboxRef: Sendable, Hashable {
    /// Account ID for On My Mac: Mail's local mailboxes belong to no AppleScript account, so they are addressed with an
    /// empty account ID (the index's `local://` account maps to this).
    public static let onMyMacAccountID = ""

    public var accountID: String
    public var path: [String]
    public var id: String?

    public init(accountID: String, path: [String], id: String? = nil) {
        self.accountID = accountID
        self.path = path
        self.id = id
    }

    var label: String { id ?? "\(accountID):\(path.joined(separator: "/"))" }

    var scriptValue: ScriptValue {
        .list([.string(accountID), .list(path.map { .string($0) })])
    }
}

/// A message resolved by RFC Message-ID header plus mailbox (decision 0004 resolver input).
/// `id` is the project message ID, used only to fill typed errors.
public struct MessageRef: Sendable, Hashable {
    public var messageIDHeader: String
    public var mailbox: MailboxRef
    public var id: String?

    public init(messageIDHeader: String, mailbox: MailboxRef, id: String? = nil) {
        self.messageIDHeader = messageIDHeader
        self.mailbox = mailbox
        self.id = id
    }

    var label: String { id ?? messageIDHeader }

    /// Header without angle brackets; the script tries both spellings.
    var bareHeader: String {
        var s = messageIDHeader.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("<") { s.removeFirst() }
        if s.hasSuffix(">") { s.removeLast() }
        return s
    }

    var scriptValue: ScriptValue {
        .list([.string(mailbox.accountID), .list(mailbox.path.map { .string($0) }), .string(bareHeader)])
    }
}

/// Whether a compose handler saves a draft or sends the message.
public enum ComposeDisposition: String, Sendable, Hashable {
    case save, send
}

/// What Mail reports for a message after a compose or read.
public struct DraftSnapshot: Sendable, Hashable {
    /// Mail's per-library integer ID of the message.
    public var libraryID: Int
    /// RFC Message-ID header without angle brackets, when Mail reports one.
    public var messageIDHeader: String?
    public var subject: String
    public var sender: String
    public var to: [Address]
    public var cc: [Address]
    public var bcc: [Address]
    public var body: String
    public var attachmentNames: [String]
    public var headers: String
    /// The raw message Mail would send, capped at 256 KiB; nil when Mail did not report it.
    public var source: String?

    public init(
        libraryID: Int, messageIDHeader: String?, subject: String, sender: String, to: [Address], cc: [Address],
        bcc: [Address], body: String, attachmentNames: [String], headers: String, source: String? = nil
    ) {
        self.libraryID = libraryID
        self.messageIDHeader = messageIDHeader
        self.subject = subject
        self.sender = sender
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.body = body
        self.attachmentNames = attachmentNames
        self.headers = headers
        self.source = source
    }
}

/// Result of a compose handler.
public struct ComposeReadBack: Sendable, Hashable {
    /// For `send`: whether Mail reported the send as successful. Nil for `save`.
    public var sent: Bool?
    /// For `save`: the draft as found in Drafts after saving. Nil for `send`.
    public var draft: DraftSnapshot?
    /// When a draft was being replaced: whether the old one was moved to Trash. Nil when nothing was replaced.
    public var replacedDraftDiscarded: Bool?
}

/// Counts read back after a move, copy, archive or trash.
public struct RelocationReadBack: Sendable, Hashable {
    /// Messages with this Message-ID in the destination before and after.
    public var destinationBefore: Int
    public var destinationAfter: Int
    /// Messages with this Message-ID still in the source mailbox.
    public var remainingInSource: Int
    /// Mail's library ID of the message in the destination, when found.
    public var libraryID: Int?
}

/// Flags before and after a state change.
public struct StateReadBack: Sendable, Hashable {
    public var before: MessageFlags
    public var after: MessageFlags
}

/// Counts of a mailbox as Mail reports them after create or rename.
public struct MailboxReadBack: Sendable, Hashable {
    public var totalCount: Int
    public var unreadCount: Int
}

/// Status plus payload of a handler result. Every handler returns `{status, ...}`.
struct ScriptResult {
    var status: String
    var payload: [ScriptValue]

    init(_ value: ScriptValue) throws(MailServiceError) {
        guard case .list(let items) = value, let first = items.first, case .string(let status) = first else {
            throw .internalError(reason: "script returned an unexpected shape")
        }
        self.status = status
        self.payload = Array(items.dropFirst())
    }
}

/// A rule as `list_rules` and `read_rule` report it (decision 0020). Sending fields hold Mail's own values: an
/// empty string means the action isn't set.
public struct RuleSnapshot: Sendable, Hashable {
    public var name: String
    public var enabled: Bool
    public var allConditionsMustBeMet: Bool
    public var stopEvaluatingRules: Bool
    public var conditions: [RuleCondition]
    public var moveTarget: MailboxRef?
    public var copyTarget: MailboxRef?
    public var markRead: Bool
    public var markFlagged: Bool
    public var flagIndex: Int?
    public var color: RuleColor
    public var highlightText: Bool
    public var delete: Bool
    public var forwardTo: String
    public var redirectTo: String
    public var replyText: String
    public var playSound: String

    public init(
        name: String, enabled: Bool, allConditionsMustBeMet: Bool, stopEvaluatingRules: Bool,
        conditions: [RuleCondition], moveTarget: MailboxRef?, copyTarget: MailboxRef?, markRead: Bool,
        markFlagged: Bool, flagIndex: Int?, color: RuleColor, highlightText: Bool, delete: Bool, forwardTo: String = "",
        redirectTo: String = "", replyText: String = "", playSound: String = ""
    ) {
        self.name = name
        self.enabled = enabled
        self.allConditionsMustBeMet = allConditionsMustBeMet
        self.stopEvaluatingRules = stopEvaluatingRules
        self.conditions = conditions
        self.moveTarget = moveTarget
        self.copyTarget = copyTarget
        self.markRead = markRead
        self.markFlagged = markFlagged
        self.flagIndex = flagIndex
        self.color = color
        self.highlightText = highlightText
        self.delete = delete
        self.forwardTo = forwardTo
        self.redirectTo = redirectTo
        self.replyText = replyText
        self.playSound = playSound
    }

    /// Names of the sending actions this rule carries: forward, redirect, reply, sound.
    public var sendingActions: [String] {
        var names: [String] = []
        if !forwardTo.isEmpty { names.append("forward") }
        if !redirectTo.isEmpty { names.append("redirect") }
        if !replyText.isEmpty { names.append("reply") }
        if !playSound.isEmpty { names.append("sound") }
        return names
    }
}

/// What `save_rule` sets: every field a client may change (decision 0020).
public struct RuleScriptSpec: Sendable, Hashable {
    public var name: String
    public var enabled: Bool
    public var allConditionsMustBeMet: Bool
    public var stopEvaluatingRules: Bool
    public var conditions: [RuleCondition]
    public var moveTarget: MailboxRef?
    public var copyTarget: MailboxRef?
    public var markRead: Bool
    public var markFlagged: Bool
    public var flagIndex: Int?
    public var color: RuleColor
    public var highlightText: Bool
    public var delete: Bool

    public init(
        name: String, enabled: Bool, allConditionsMustBeMet: Bool, stopEvaluatingRules: Bool,
        conditions: [RuleCondition], moveTarget: MailboxRef?, copyTarget: MailboxRef?, markRead: Bool,
        markFlagged: Bool, flagIndex: Int?, color: RuleColor, highlightText: Bool, delete: Bool
    ) {
        self.name = name
        self.enabled = enabled
        self.allConditionsMustBeMet = allConditionsMustBeMet
        self.stopEvaluatingRules = stopEvaluatingRules
        self.conditions = conditions
        self.moveTarget = moveTarget
        self.copyTarget = copyTarget
        self.markRead = markRead
        self.markFlagged = markFlagged
        self.flagIndex = flagIndex
        self.color = color
        self.highlightText = highlightText
        self.delete = delete
    }
}
