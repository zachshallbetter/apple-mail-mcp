import Foundation

// Triage (decision 0024). Mail's own categories are read from the Envelope Index; `triage_inbox` sorts the Inbox into
// buckets by fixed rules over local data, and every item says which rules put it there. Nothing here changes mail.

/// Mail's category for a message, as its on-device classifier set it. The codes are undocumented; the mapping was
/// checked against sender domains for category model versions 2 and 3 (decision 0024), and anything else is no
/// category.
public enum MailCategory: String, Codable, Sendable, Hashable, CaseIterable {
    case primary, transactions, updates, promotions
}

public enum TriageBucket: String, Codable, Sendable, Hashable, CaseIterable {
    case needsReply = "needs_reply"
    case important
    case readLater = "read_later"
    case lowPriority = "low_priority"
}

/// Why a message is in its bucket. Every rule that matched is listed, including ones that point to a lower bucket.
public enum TriageReason: String, Codable, Sendable, Hashable, CaseIterable {
    /// The thread has a follow-up past its due date.
    case followUpDue = "follow_up_due"
    /// A calendar invite waiting on the user's answer (decision 0025).
    case invite
    /// The user has written to the sender, the message is the newest in its thread, and the user hasn't replied.
    case youWroteToSender = "you_wrote_to_sender"
    case flagged
    /// Mail's urgency mark.
    case urgent
    /// Mail marked the message important (`model_high_impact`).
    case mailImportant = "mail_important"
    /// Primary, from a sender the user has written to or that isn't bulk mail.
    case primaryFromPerson = "primary_from_person"
    case mailCategoryTransactions = "mail_category_transactions"
    case mailCategoryUpdates = "mail_category_updates"
    case mailCategoryPromotions = "mail_category_promotions"
    /// The message offers to unsubscribe and the user has never replied to its sender.
    case hasUnsubscribe = "has_unsubscribe"
    /// No other rule matched (no category, or Primary bulk mail from a sender the user never wrote to); read later.
    case uncategorized
}

public struct TriageRequest: Codable, Sendable, Hashable {
    public static let maxDays = 30
    public static let maxLimit = 200
    public var accountID: String?
    /// How many days back, by date received.
    public var days: Int
    /// Also sort read messages; by default only unread ones.
    public var includeRead: Bool
    public var limit: Int

    public init(accountID: String? = nil, days: Int = 2, includeRead: Bool = false, limit: Int = 100) {
        self.accountID = accountID
        self.days = days
        self.includeRead = includeRead
        self.limit = limit
    }
}

public struct TriageItem: Codable, Sendable, Hashable {
    public var message: MessageSummary
    public var bucket: TriageBucket
    public var reasons: [TriageReason]

    public init(message: MessageSummary, bucket: TriageBucket, reasons: [TriageReason]) {
        self.message = message
        self.bucket = bucket
        self.reasons = reasons
    }
}

/// Messages per bucket.
public struct TriageCounts: Codable, Sendable, Hashable {
    public var needsReply = 0
    public var important = 0
    public var readLater = 0
    public var lowPriority = 0

    public init() {}

    public mutating func add(_ bucket: TriageBucket) {
        switch bucket {
        case .needsReply: needsReply += 1
        case .important: important += 1
        case .readLater: readLater += 1
        case .lowPriority: lowPriority += 1
        }
    }
}

/// `triage_inbox`: Inbox messages newest first, each with its bucket and reasons.
public struct TriageResult: Codable, Sendable, Hashable {
    public var items: [TriageItem]
    /// Messages per bucket among `items`.
    public var counts: TriageCounts
    /// More messages matched than `limit`.
    public var truncated: Bool

    public init(items: [TriageItem], counts: TriageCounts, truncated: Bool) {
        self.items = items
        self.counts = counts
        self.truncated = truncated
    }
}

// MARK: Subscriptions

public enum UnsubscribeKind: String, Codable, Sendable, Hashable, CaseIterable {
    case none, mailto, http
    case oneClick = "one_click"
}

public struct SubscriptionsRequest: Codable, Sendable, Hashable {
    public static let maxDays = 365
    public static let maxLimit = 200
    public var accountID: String?
    /// How many days back, by date received.
    public var days: Int
    public var limit: Int

    public init(accountID: String? = nil, days: Int = 90, limit: Int = 50) {
        self.accountID = accountID
        self.days = days
        self.limit = limit
    }
}

/// Bulk mail from one list (`List-Id`), or from one sender when the messages carry an unsubscribe header but no list.
public struct Subscription: Codable, Sendable, Hashable {
    /// The list identifier, or nil when grouped by sender.
    public var listID: String?
    /// The most recent sender address.
    public var sender: String
    public var senderName: UntrustedText?
    public var messages: Int
    public var unread: Int
    public var lastReceived: Date
    /// The user has replied to at least one of them.
    public var everReplied: Bool
    /// How the most recent message offers to unsubscribe.
    public var unsubscribe: UnsubscribeKind
    /// Mail's category of the most recent message, if any.
    public var category: MailCategory?

    public init(
        listID: String?, sender: String, senderName: UntrustedText?, messages: Int, unread: Int, lastReceived: Date,
        everReplied: Bool, unsubscribe: UnsubscribeKind, category: MailCategory?
    ) {
        self.listID = listID
        self.sender = sender
        self.senderName = senderName
        self.messages = messages
        self.unread = unread
        self.lastReceived = lastReceived
        self.everReplied = everReplied
        self.unsubscribe = unsubscribe
        self.category = category
    }
}
