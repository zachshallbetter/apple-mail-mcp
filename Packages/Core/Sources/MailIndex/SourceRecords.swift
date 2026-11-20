import Foundation
import MailModel

/// One message as the Envelope Index describes it (metadata only; body and attachments come from the message file).
public struct SourceMessage: Sendable, Hashable {
    /// Mail's local row ID. Not an identity: project IDs come from MailIdentity (0004).
    public var rowID: Int64
    /// The `mailboxes.url` of the mailbox this copy lives in.
    public var mailboxURL: String
    public var messageIDHeader: String?
    public var subject: String?
    public var from: Address?
    public var to: [Address]
    public var cc: [Address]
    public var dateReceived: Date
    public var dateSent: Date?
    public var size: Int
    public var read: Bool
    public var flagged: Bool
    public var flagColor: Int?
    public var junk: Bool
    /// Mail's replied-to and forwarded marks (bits 2 and 8 of its `flags`) and its urgency mark (`is_urgent`).
    public var replied: Bool
    public var forwarded: Bool
    public var urgent: Bool
    /// Mail's category and important mark (decision 0024).
    public var category: SourceCategory
    public var mailImportant: Bool
    /// Message-ID header of the conversation's root, when the source knows it (0004 thread IDs).
    public var conversationRootMessageID: String?

    public init(
        rowID: Int64, mailboxURL: String, messageIDHeader: String?, subject: String?, from: Address?,
        to: [Address] = [], cc: [Address] = [], dateReceived: Date, dateSent: Date? = nil, size: Int = 0,
        read: Bool = false, flagged: Bool = false, flagColor: Int? = nil, junk: Bool = false,
        replied: Bool = false, forwarded: Bool = false, urgent: Bool = false, category: SourceCategory = .none,
        mailImportant: Bool = false, conversationRootMessageID: String? = nil
    ) {
        self.rowID = rowID
        self.mailboxURL = mailboxURL
        self.messageIDHeader = messageIDHeader
        self.subject = subject
        self.from = from
        self.to = to
        self.cc = cc
        self.dateReceived = dateReceived
        self.dateSent = dateSent
        self.size = size
        self.read = read
        self.flagged = flagged
        self.flagColor = flagColor
        self.junk = junk
        self.replied = replied
        self.forwarded = forwarded
        self.urgent = urgent
        self.category = category
        self.mailImportant = mailImportant
        self.conversationRootMessageID = conversationRootMessageID
    }
}

/// A mailbox row of the Envelope Index.
public struct SourceMailbox: Sendable, Hashable {
    public var rowID: Int64
    public var url: String
    public var totalCount: Int
    public var unreadCount: Int

    public init(rowID: Int64, url: String, totalCount: Int, unreadCount: Int) {
        self.rowID = rowID
        self.url = url
        self.totalCount = totalCount
        self.unreadCount = unreadCount
    }
}

/// What to parse for one source record.
public enum MessagePayload: Sendable, Hashable {
    /// The bytes of an `.emlx` file.
    case emlx([UInt8])
    /// RFC 5322 message bytes.
    case rfc822([UInt8])
    /// No message file is available (for example not downloaded). Requires a Message-ID in the source record.
    case none
}

/// A source record paired with its message file contents.
public struct IngestItem: Sendable, Hashable {
    public var source: SourceMessage
    public var payload: MessagePayload
    /// Calendar parts (`.ics`) Mail keeps in its Attachments folder rather than in the message file (decision 0025),
    /// already transfer-decoded.
    public var calendarParts: [[UInt8]]

    public init(source: SourceMessage, payload: MessagePayload, calendarParts: [[UInt8]] = []) {
        self.source = source
        self.payload = payload
        self.calendarParts = calendarParts
    }
}

/// Result of one ``MailIndexStore/ingest(_:)`` call.
public struct IngestReport: Sendable, Hashable {
    public var indexed: Int
    public var quarantined: Int
    /// Quarantine keys written by this call, in input order.
    public var quarantinedKeys: [String]
}

/// A message held back from the index, with the reason it could not be indexed.
public struct QuarantineEntry: Sendable, Hashable {
    public var sourceKey: String
    public var mailboxURL: String
    public var sourceRowID: Int64
    /// Stable machine-readable code, for example `empty_input`.
    public var reason: String
    public var detail: String
    public var attempts: Int
    public var firstFailedAt: Date
    public var lastFailedAt: Date
    public var nextRetryAt: Date
}

/// Quarantine codes (the `reason` column).
public enum QuarantineReason {
    public static let emptyInput = "empty_input"
    public static let inputTooLarge = "input_too_large"
    public static let missingIdentity = "missing_identity"
    public static let invalidMailboxURL = "invalid_mailbox_url"
    public static let invalidAccount = "invalid_account"
    public static let emptyRootMessageID = "empty_root_message_id"
    public static let fieldTooLong = "field_too_long"
}

/// Key of a source copy in the quarantine table.
public func quarantineKey(mailboxURL: String, rowID: Int64) -> String {
    "\(mailboxURL)#\(rowID)"
}

/// What the index derives from a Mail mailbox URL (`imap://ACCOUNT-UUID@host/INBOX`).
struct MailboxURLParts: Sendable, Equatable {
    var accountID: String
    var accountName: String
    var accountKind: String
    var path: String
    var role: MailboxRole?

    /// Returns nil when the URL has no scheme, authority or account identifier.
    ///
    /// The account identifier is the user-info part of the authority (Mail puts the account UUID
    /// there); without user info it is the whole authority. The account name is the host.
    init?(url: String) {
        guard let separator = url.range(of: "://") else { return nil }
        let scheme = String(url[..<separator.lowerBound]).lowercased()
        let remainder = url[separator.upperBound...]
        let authorityEnd = remainder.firstIndex { "/?#".contains($0) } ?? remainder.endIndex
        let authority = String(remainder[..<authorityEnd])
        guard !scheme.isEmpty, !authority.isEmpty else { return nil }
        if let at = authority.lastIndex(of: "@") {
            accountID = String(authority[..<at])
            accountName = String(authority[authority.index(after: at)...])
        } else {
            accountID = authority
            accountName = authority
        }
        guard !accountID.isEmpty else { return nil }
        accountKind = scheme
        var rawPath = String(remainder[authorityEnd...])
        if let cut = rawPath.firstIndex(where: { "?#".contains($0) }) { rawPath = String(rawPath[..<cut]) }
        if rawPath.hasPrefix("/") { rawPath.removeFirst() }
        path = rawPath.removingPercentEncoding ?? rawPath
        role = Self.role(forPath: path)
    }

    static func role(forPath path: String) -> MailboxRole? {
        let last = path.split(separator: "/").last.map { String($0).lowercased() } ?? ""
        switch last {
        case "inbox": return .inbox
        case "sent", "sent messages", "sent mail", "sent items": return .sent
        case "drafts", "draft": return .drafts
        case "trash", "deleted messages", "deleted items", "bin": return .trash
        case "junk", "spam", "junk email", "junk e-mail": return .junk
        case "archive", "archives": return .archive
        case "all mail": return .allMail
        default: return nil
        }
    }
}

/// Mail's category for a message as the index stores it (decision 0024). `unrecognized` is a code or model version the
/// server hasn't checked: it shows as no category and is counted in `server_status`, never guessed.
public enum SourceCategory: Sendable, Hashable {
    case none
    case known(MailCategory)
    case unrecognized

    /// Supported category model versions for the adapter.
    static let verifiedModelVersions: Set<Int> = [2, 3]

    /// From `message_global_data.model_category` and `category_model_version`: 0 primary, 1 transactions,
    /// 2 updates, 3 promotions.
    public static func from(code: Int?, version: Int?) -> SourceCategory {
        guard let code else { return .none }
        guard let version, verifiedModelVersions.contains(version) else { return .unrecognized }
        switch code {
        case 0: return .known(.primary)
        case 1: return .known(.transactions)
        case 2: return .known(.updates)
        case 3: return .known(.promotions)
        default: return .unrecognized
        }
    }

    /// Mail's important mark counts only under a checked model version.
    public static func important(_ value: Int?, version: Int?) -> Bool {
        guard let version, verifiedModelVersions.contains(version) else { return false }
        return value == 1
    }

    /// The `messages.category` column value.
    var stored: String? {
        switch self {
        case .none: nil
        case .known(let category): category.rawValue
        case .unrecognized: "unrecognized"
        }
    }

    /// The column value read back. A value this build doesn't write is an internal error, not a guess.
    static func stored(_ value: String?) throws -> SourceCategory {
        guard let value else { return .none }
        if value == "unrecognized" { return .unrecognized }
        guard let category = MailCategory(rawValue: value) else {
            throw MailServiceError.internalError(reason: "unknown stored category")
        }
        return .known(category)
    }

    public var category: MailCategory? {
        if case .known(let category) = self { return category }
        return nil
    }
}
