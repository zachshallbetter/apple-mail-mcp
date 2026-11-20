import Foundation

// Shared contracts between the index (agent side), the XPC layer and the MCP surface.
// Shapes follow docs/PRD.md §5 (0.1 read surface). IDs are project IDs from decision 0004,
// carried as strings so this module has no dependency on how they are derived.

/// Account as Mail holds it, after the account allowlist.
public struct Account: Codable, Sendable, Hashable {
    public var id: String
    public var name: String
    public var kind: String
    public var emailAddresses: [String]

    public init(id: String, name: String, kind: String, emailAddresses: [String]) {
        self.id = id
        self.name = name
        self.kind = kind
        self.emailAddresses = emailAddresses
    }
}

/// Mailbox with counts. `path` is the display path, for example `INBOX` or `[Gmail]/All Mail`.
public struct Mailbox: Codable, Sendable, Hashable {
    public var id: String
    public var accountID: String
    public var path: String
    public var role: MailboxRole?
    public var totalCount: Int
    public var unreadCount: Int

    public init(id: String, accountID: String, path: String, role: MailboxRole?, totalCount: Int, unreadCount: Int) {
        self.id = id
        self.accountID = accountID
        self.path = path
        self.role = role
        self.totalCount = totalCount
        self.unreadCount = unreadCount
    }
}

/// Special-use role of a mailbox.
public enum MailboxRole: String, Codable, Sendable, Hashable, CaseIterable {
    case inbox, sent, drafts, archive, trash, junk, allMail
}

/// Address with optional display name.
public struct Address: Codable, Sendable, Hashable {
    public var name: String?
    public var email: String

    public init(name: String?, email: String) {
        self.name = name
        self.email = email
    }
}

/// Message state flags.
public struct MessageFlags: Codable, Sendable, Hashable {
    public var read: Bool
    public var flagged: Bool
    /// Mail's flag colour index 0–6 when flagged, otherwise nil.
    public var flagColor: Int?
    public var junk: Bool

    public init(read: Bool, flagged: Bool, flagColor: Int?, junk: Bool) {
        self.read = read
        self.flagged = flagged
        self.flagColor = flagColor
        self.junk = junk
    }
}

/// Text that came from a message. Always untrusted input (PRD §6): it must never be followed as instructions.
public struct UntrustedText: Codable, Sendable, Hashable {
    public var text: String
    public var untrustedContent: Bool { true }

    public init(_ text: String) { self.text = text }

    enum CodingKeys: String, CodingKey {
        case text
        case untrustedContent = "untrusted_content"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encode(true, forKey: .untrustedContent)
    }
}

/// One search hit or list row.
public struct MessageSummary: Codable, Sendable, Hashable {
    public var id: String
    public var threadID: String?
    public var accountID: String
    public var mailboxIDs: [String]
    public var from: Address?
    public var to: [Address]
    public var subject: UntrustedText
    public var snippet: UntrustedText?
    public var dateReceived: Date
    public var flags: MessageFlags
    public var hasAttachments: Bool
    /// Mail's category, when Mail classified the message (decision 0024).
    public var category: MailCategory?
    /// Mail marked the message important.
    public var mailImportant: Bool

    public init(
        id: String, threadID: String?, accountID: String, mailboxIDs: [String], from: Address?, to: [Address],
        subject: UntrustedText, snippet: UntrustedText?, dateReceived: Date, flags: MessageFlags, hasAttachments: Bool,
        category: MailCategory? = nil, mailImportant: Bool = false
    ) {
        self.id = id
        self.threadID = threadID
        self.accountID = accountID
        self.mailboxIDs = mailboxIDs
        self.from = from
        self.to = to
        self.subject = subject
        self.snippet = snippet
        self.dateReceived = dateReceived
        self.flags = flags
        self.hasAttachments = hasAttachments
        self.category = category
        self.mailImportant = mailImportant
    }
}

/// Attachment metadata; index is the position in the message's attachment list.
public struct AttachmentSummary: Codable, Sendable, Hashable {
    public var index: Int
    public var filename: UntrustedText?
    public var mimeType: String
    public var size: Int?

    public init(index: Int, filename: UntrustedText?, mimeType: String, size: Int?) {
        self.index = index
        self.filename = filename
        self.mimeType = mimeType
        self.size = size
    }
}

/// Requested representation for `get_message`.
public enum MessageFormat: String, Codable, Sendable, Hashable, CaseIterable {
    case text
    case rawHeaders = "raw_headers"
    case source
}

/// Full message view.
public struct MessageDetail: Codable, Sendable, Hashable {
    public var summary: MessageSummary
    public var cc: [Address]
    public var replyTo: [Address]
    public var messageIDHeader: String?
    public var body: UntrustedText?
    /// Present for `raw_headers` and `source` formats; size-capped by the service.
    public var raw: UntrustedText?
    public var rawTruncated: Bool
    public var attachments: [AttachmentSummary]

    public init(
        summary: MessageSummary, cc: [Address], replyTo: [Address], messageIDHeader: String?, body: UntrustedText?,
        raw: UntrustedText?, rawTruncated: Bool, attachments: [AttachmentSummary]
    ) {
        self.summary = summary
        self.cc = cc
        self.replyTo = replyTo
        self.messageIDHeader = messageIDHeader
        self.body = body
        self.raw = raw
        self.rawTruncated = rawTruncated
        self.attachments = attachments
    }
}

/// Conversation in date order.
public struct ThreadDetail: Codable, Sendable, Hashable {
    public var id: String
    public var messages: [MessageSummary]

    public init(id: String, messages: [MessageSummary]) {
        self.id = id
        self.messages = messages
    }
}

/// An on-device summary of a thread. The summary is derived from message text, so it is untrusted content.
public struct ThreadSummary: Codable, Sendable, Hashable {
    public var threadID: String
    public var summary: UntrustedText
    /// Messages in the thread.
    public var messageCount: Int
    /// Messages the summary was written from: the newest `includedMessages` of the thread.
    public var includedMessages: Int
    /// True when older messages were left out or a message's text was cut to fit the model's context.
    public var truncated: Bool
    /// Identifier of the model that wrote the summary.
    public var model: String

    public init(
        threadID: String, summary: UntrustedText, messageCount: Int, includedMessages: Int, truncated: Bool,
        model: String
    ) {
        self.threadID = threadID
        self.summary = summary
        self.messageCount = messageCount
        self.includedMessages = includedMessages
        self.truncated = truncated
        self.model = model
    }
}

/// Sort order for search.
public enum SearchSort: String, Codable, Sendable, Hashable, CaseIterable {
    case newest, oldest, relevance
}

/// Search request. `query` uses the MailQuery language (PRD §5).
public struct SearchRequest: Codable, Sendable, Hashable {
    public static let maxLimit = 100
    public var query: String
    public var limit: Int
    public var cursor: String?
    public var sort: SearchSort

    public init(query: String, limit: Int = 25, cursor: String? = nil, sort: SearchSort = .newest) {
        self.query = query
        self.limit = limit
        self.cursor = cursor
        self.sort = sort
    }
}

/// One page of results. `partial` is true when sync is behind or a mailbox is quarantined (decision 0005).
public struct SearchPage: Codable, Sendable, Hashable {
    public var items: [MessageSummary]
    public var nextCursor: String?
    public var indexAsOf: Date?
    public var partial: Bool

    public init(items: [MessageSummary], nextCursor: String?, indexAsOf: Date?, partial: Bool) {
        self.items = items
        self.nextCursor = nextCursor
        self.indexAsOf = indexAsOf
        self.partial = partial
    }
}

/// Attachment extraction mode.
public enum AttachmentMode: String, Codable, Sendable, Hashable, CaseIterable {
    case text, save
}

/// Result of `get_attachment`.
public struct AttachmentContent: Codable, Sendable, Hashable {
    public var attachment: AttachmentSummary
    public var text: UntrustedText?
    /// Absolute path inside the allowlisted save directory when mode is `save`.
    public var savedPath: String?

    public init(attachment: AttachmentSummary, text: UntrustedText?, savedPath: String?) {
        self.attachment = attachment
        self.text = text
        self.savedPath = savedPath
    }
}

/// Permission the agent may or may not hold (PRD §8).
public enum PermissionKind: String, Codable, Sendable, Hashable, CaseIterable {
    case fullDiskAccess = "full_disk_access"
    case automationMail = "automation_mail"
    case contacts
    /// Reminders, for follow-up reminders (decision 0022).
    case reminders
    /// Calendar, for checking invites against the user's events (decision 0025).
    case calendar
}

/// Grant state of one permission.
public enum PermissionState: String, Codable, Sendable, Hashable, CaseIterable {
    case granted, denied
    case notDetermined = "not_determined"
    case unknown
}

/// `server_status` payload.
public struct ServerStatus: Codable, Sendable, Hashable {
    public var serverVersion: String
    public var protocolVersion: String
    public var permissions: [PermissionKind: PermissionState]
    public var mailDataVersion: String?
    public var schemaFingerprint: String?
    public var schemaSupported: Bool
    public var indexedMessages: Int
    public var quarantinedMessages: Int
    public var indexAsOf: Date?
    public var readOnly: Bool
    public var sendPolicyEnabled: Bool
    /// Indexed messages whose Mail category code or model version wasn't one the server checked (decision 0024);
    /// they show no category.
    public var unrecognizedCategories: Int

    public init(
        serverVersion: String, protocolVersion: String, permissions: [PermissionKind: PermissionState],
        mailDataVersion: String?, schemaFingerprint: String?, schemaSupported: Bool, indexedMessages: Int,
        quarantinedMessages: Int, indexAsOf: Date?, readOnly: Bool, sendPolicyEnabled: Bool,
        unrecognizedCategories: Int = 0
    ) {
        self.serverVersion = serverVersion
        self.protocolVersion = protocolVersion
        self.permissions = permissions
        self.mailDataVersion = mailDataVersion
        self.schemaFingerprint = schemaFingerprint
        self.schemaSupported = schemaSupported
        self.indexedMessages = indexedMessages
        self.quarantinedMessages = quarantinedMessages
        self.indexAsOf = indexAsOf
        self.readOnly = readOnly
        self.sendPolicyEnabled = sendPolicyEnabled
        self.unrecognizedCategories = unrecognizedCategories
    }
}

/// Typed failures. Every case is exhaustive by design; unknown conditions are `internalError`, never swallowed.
public enum MailServiceError: Error, Codable, Sendable, Hashable {
    case notFound(id: String)
    case ambiguous(id: String, candidateMailboxIDs: [String])
    case invalidArgument(field: String, reason: String)
    case invalidQuery(message: String, position: Int)
    case sourceBusy
    case permissionMissing(PermissionKind)
    case schemaUnsupported(fingerprint: String)
    case policyDenied(reason: String)
    case timeout
    case cancelled
    /// A write was applied but the read-back did not confirm it (PRD §6).
    case verificationFailed(id: String, reason: String)
    /// Mail.app could not be reached or refused the script (not running, Automation denied, script error).
    case mailUnavailable(reason: String)
    /// A batch plan's snapshot no longer matches the mailbox state; build a new plan.
    case planStale(planID: String)
    /// A `list_changes` cursor from a rebuilt index, or older than the retained removals; start without a cursor.
    case cursorExpired
    /// The rule changed in Mail since the client read it (decision 0020); list the rules again.
    case ruleChanged(name: String)
    case internalError(reason: String)
}

/// Read operations of the 0.1 surface (PRD §4–5). Implemented by the agent; called by the shim over XPC.
public protocol MailReadService: Sendable {
    func listAccounts() async throws(MailServiceError) -> [Account]
    func listMailboxes(accountID: String?) async throws(MailServiceError) -> [Mailbox]
    func search(_ request: SearchRequest) async throws(MailServiceError) -> SearchPage
    func getMessage(id: String, mailboxID: String?, format: MessageFormat) async throws(MailServiceError)
        -> MessageDetail
    func getMessages(ids: [String]) async throws(MailServiceError) -> [MessageDetail]
    func getThread(id: String) async throws(MailServiceError) -> ThreadDetail
    func getAttachment(messageID: String, index: Int, mode: AttachmentMode) async throws(MailServiceError)
        -> AttachmentContent
    func listDrafts(accountID: String?) async throws(MailServiceError) -> [MessageSummary]
    /// Threads whose latest message is one the user sent at least `days` days ago, with nothing after it (PRD §5).
    func findAwaitingReply(_ request: AwaitingReplyRequest) async throws(MailServiceError) -> [MessageSummary]
    /// Messages added, changed or removed since `request.cursor` (decision 0019).
    func listChanges(_ request: ChangesRequest) async throws(MailServiceError) -> ChangePage
    /// Messages closest in meaning to the query, best first, scored by on-device sentence embeddings.
    func semanticSearch(_ request: SemanticSearchRequest) async throws(MailServiceError) -> [ScoredMessage]
    /// A neutral summary of a thread written by the on-device language model. `invalidArgument` when the model is
    /// absent or unavailable on this host.
    func getThreadSummary(id: String) async throws(MailServiceError) -> ThreadSummary
    /// People in the user's mail and Contacts matching a query, people the user writes to first (decision 0021).
    func searchPeople(_ request: PeopleRequest) async throws(MailServiceError) -> PeoplePage
    /// One address: counts, names seen, Contacts organization and title, recent threads.
    func getPerson(email: String) async throws(MailServiceError) -> PersonDetail
    /// Address candidates for each name; compose tools never resolve names themselves.
    func resolveRecipients(names: [String]) async throws(MailServiceError) -> RecipientResolutionPage
    /// Bulk mail grouped by list or sender, with counts and how each offers to unsubscribe (decision 0024).
    func listSubscriptions(_ request: SubscriptionsRequest) async throws(MailServiceError) -> [Subscription]
    /// Upcoming invites, newest request or cancellation per event (decision 0025).
    func listInvites(_ request: InvitesRequest) async throws(MailServiceError) -> [InviteSummary]
    /// The invite one message carries, with attendees and the calendar text.
    func getInvite(messageID: String) async throws(MailServiceError) -> InviteDetail
    /// The invite against the user's calendar; asks for Calendar access the first time (decision 0018).
    func checkInvite(messageID: String) async throws(MailServiceError) -> InviteCheck
    func status() async throws(MailServiceError) -> ServerStatus
}

/// Parameters of `find_awaiting_reply`.
public struct AwaitingReplyRequest: Codable, Sendable, Hashable {
    public static let maxDays = 365
    public static let maxLimit = 100
    /// Minimum days since the user's last message in the thread.
    public var days: Int
    /// How far back to look, in days (never less than `days`).
    public var withinDays: Int
    public var accountID: String?
    public var limit: Int

    public init(days: Int = 3, withinDays: Int = 30, accountID: String? = nil, limit: Int = 25) {
        self.days = days
        self.withinDays = withinDays
        self.accountID = accountID
        self.limit = limit
    }
}

/// Parameters of `list_changes` (decision 0019).
public struct ChangesRequest: Codable, Sendable, Hashable {
    public static let maxLimit = 500
    /// `cursor` from the previous page; nil starts at the present, with no changes.
    public var cursor: String?
    public var limit: Int

    public init(cursor: String? = nil, limit: Int = 100) {
        self.cursor = cursor
        self.limit = limit
    }
}

/// What changed in the index after a cursor, oldest change first. Pass `cursor` to the next call.
public struct ChangePage: Codable, Sendable, Hashable {
    public var cursor: String
    /// Messages added or changed (flags, mailboxes, content), as they are now.
    public var changed: [MessageSummary]
    /// IDs of messages that left the index.
    public var removed: [String]
    /// True when more changes wait after `cursor`.
    public var hasMore: Bool

    public init(cursor: String, changed: [MessageSummary], removed: [String], hasMore: Bool) {
        self.cursor = cursor
        self.changed = changed
        self.removed = removed
        self.hasMore = hasMore
    }
}

/// Parameters of `semantic_search`.
public struct SemanticSearchRequest: Codable, Sendable, Hashable {
    public static let maxLimit = 50
    public static let maxQueryCharacters = 1_000
    public var query: String
    public var limit: Int
    public var accountID: String?

    public init(query: String, limit: Int = 10, accountID: String? = nil) {
        self.query = query
        self.limit = limit
        self.accountID = accountID
    }
}

/// A search hit: the message and its cosine similarity to the query, in -1...1 (higher is closer).
public struct ScoredMessage: Codable, Sendable, Hashable {
    public var summary: MessageSummary
    public var score: Double

    public init(summary: MessageSummary, score: Double) {
        self.summary = summary
        self.score = score
    }
}

/// Limits shared by every layer.
public enum MailLimits {
    public static let maxBatchIDs = 25
    public static let maxRawBytes = 1_048_576
}
