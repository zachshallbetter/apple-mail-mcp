import Foundation

// Standing cleanups (decision 0027). A cleanup moves mail older than what it keeps out of one mailbox, by archiving it
// or moving it to Trash. The agent runs it on a schedule after the user confirms its definition once in the host app
// (decision 0018). Every run is recorded, so the user can review what moved by day, week or month and restore it.

/// A calendar period: what a cleanup keeps, or how far back a review looks.
public enum CleanupPeriod: String, Codable, Sendable, Hashable, CaseIterable {
    /// Since local midnight today.
    case day
    /// Since the start of this week, Monday, local time.
    case week
    /// Since the 1st of this month.
    case month
}

/// What a cleanup keeps: mail since the start of a calendar period, or from the last N days.
public enum CleanupKeep: Sendable, Hashable, Codable {
    case period(CleanupPeriod)
    case days(Int)

    public static let maxDays = 3_650

    /// `day`, `week`, `month`, or a whole number of days from 1 to `maxDays`.
    public init?(parsing text: String) {
        let value = text.trimmingCharacters(in: .whitespaces).lowercased()
        if let period = CleanupPeriod(rawValue: value) {
            self = .period(period)
        } else if let days = Int(value), (1...Self.maxDays).contains(days) {
            self = .days(days)
        } else {
            return nil
        }
    }

    /// `day`, `week`, `month` or the number of days, as `init(parsing:)` reads it.
    public var text: String {
        switch self {
        case .period(let period): period.rawValue
        case .days(let days): String(days)
        }
    }

    /// The oldest instant kept: anything received before it is cleaned up.
    public func cutoff(now: Date, calendar: Calendar) -> Date {
        switch self {
        case .period(let period): period.start(containing: now, calendar: calendar)
        case .days(let days): now.addingTimeInterval(-Double(days) * 86_400)
        }
    }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let keep = CleanupKeep(parsing: text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "keep"))
        }
        self = keep
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}

extension CleanupPeriod {
    /// The start of the period that contains `date`, in `calendar`'s time zone. Weeks start on Monday.
    public func start(containing date: Date, calendar: Calendar) -> Date {
        var calendar = calendar
        calendar.firstWeekday = 2
        let component: Calendar.Component =
            switch self {
            case .day: .day
            case .week: .weekOfYear
            case .month: .month
            }
        return calendar.dateInterval(of: component, for: date)?.start ?? calendar.startOfDay(for: date)
    }
}

public enum CleanupAction: String, Codable, Sendable, Hashable, CaseIterable {
    case archive, trash
}

/// What the user confirms.
public struct CleanupDefinition: Codable, Sendable, Hashable {
    public static let maxNameCharacters = 80
    public var name: String
    /// A search query (the `search_messages` language), applied within `mailboxID`.
    public var query: String
    public var mailboxID: String
    public var keep: CleanupKeep
    public var action: CleanupAction

    public init(name: String, query: String, mailboxID: String, keep: CleanupKeep, action: CleanupAction) {
        self.name = name
        self.query = query
        self.mailboxID = mailboxID
        self.keep = keep
        self.action = action
    }
}

public enum CleanupState: String, Codable, Sendable, Hashable, CaseIterable {
    case active
    /// A run found far more mail than was confirmed and stopped; confirming the cleanup again resumes it.
    case pausedGrew = "paused_grew"
}

public struct Cleanup: Codable, Sendable, Hashable {
    /// `cln_` plus 32 lower-case hex characters.
    public var id: String
    public var definition: CleanupDefinition
    public var accountID: String
    public var state: CleanupState
    /// How many messages the first run would have moved when the user confirmed it.
    public var confirmedCount: Int
    public var createdAt: Date
    public var updatedAt: Date
    public var lastRunAt: Date?
    public var lastRunMoved: Int?

    public init(
        id: String, definition: CleanupDefinition, accountID: String, state: CleanupState, confirmedCount: Int,
        createdAt: Date, updatedAt: Date, lastRunAt: Date? = nil, lastRunMoved: Int? = nil
    ) {
        self.id = id
        self.definition = definition
        self.accountID = accountID
        self.state = state
        self.confirmedCount = confirmedCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastRunAt = lastRunAt
        self.lastRunMoved = lastRunMoved
    }
}

public struct CleanupMessage: Codable, Sendable, Hashable {
    public var messageID: String
    public var from: Address?
    public var subject: UntrustedText
    public var dateReceived: Date

    public init(messageID: String, from: Address?, subject: UntrustedText, dateReceived: Date) {
        self.messageID = messageID
        self.from = from
        self.subject = subject
        self.dateReceived = dateReceived
    }
}

/// `preview_cleanup`: what a cleanup would move now. Changes nothing.
public struct CleanupPreview: Codable, Sendable, Hashable {
    public static let maxSamples = 10
    /// Messages received before this are cleaned up.
    public var cutoff: Date
    public var count: Int
    /// More matched than one run moves.
    public var truncated: Bool
    public var samples: [CleanupMessage]

    public init(cutoff: Date, count: Int, truncated: Bool, samples: [CleanupMessage]) {
        self.cutoff = cutoff
        self.count = count
        self.truncated = truncated
        self.samples = samples
    }
}

public enum CleanupChangeKind: String, Codable, Sendable, Hashable, CaseIterable {
    case create, update, delete
}

public struct CleanupChangeRequest: Codable, Sendable, Hashable {
    public var kind: CleanupChangeKind
    /// Required for update and delete.
    public var cleanupID: String?
    /// Required for create and update.
    public var definition: CleanupDefinition?

    public init(kind: CleanupChangeKind, cleanupID: String? = nil, definition: CleanupDefinition? = nil) {
        self.kind = kind
        self.cleanupID = cleanupID
        self.definition = definition
    }
}

public enum CleanupChangeState: String, Codable, Sendable, Hashable, CaseIterable {
    case pendingConfirmation = "pending_confirmation"
    case applied, declined, expired, failed
}

public struct CleanupChangeStatus: Codable, Sendable, Hashable {
    public var confirmationID: String
    public var kind: CleanupChangeKind
    public var state: CleanupChangeState
    /// The cleanup as saved once applied (absent for a delete).
    public var cleanup: Cleanup?
    public var error: MailServiceError?

    public init(
        confirmationID: String, kind: CleanupChangeKind, state: CleanupChangeState, cleanup: Cleanup? = nil,
        error: MailServiceError? = nil
    ) {
        self.confirmationID = confirmationID
        self.kind = kind
        self.state = state
        self.cleanup = cleanup
        self.error = error
    }
}

/// What the host app shows for a cleanup change. Every text line is display-safe.
public struct CleanupPrompt: Codable, Sendable, Hashable {
    public var confirmationID: String
    public var digest: String
    public var kind: CleanupChangeKind
    public var name: String
    /// The definition in words: what it matches, where, what it keeps and what it does with the rest.
    public var lines: [String]
    /// What the first run would move now (0 for a delete).
    public var firstRunCount: Int
    /// Sender and subject of up to 10 of those messages.
    public var samples: [String]
    public var expiresAt: Date

    public init(
        confirmationID: String, digest: String, kind: CleanupChangeKind, name: String, lines: [String],
        firstRunCount: Int, samples: [String], expiresAt: Date
    ) {
        self.confirmationID = confirmationID
        self.digest = digest
        self.kind = kind
        self.name = name
        self.lines = lines
        self.firstRunCount = firstRunCount
        self.samples = samples
        self.expiresAt = expiresAt
    }
}

/// One run of a cleanup.
public struct CleanupRun: Codable, Sendable, Hashable {
    /// `run_` plus 32 lower-case hex characters, or empty when nothing ran.
    public var runID: String
    public var cleanupID: String
    public var at: Date
    public var moved: Int
    public var outcomes: [WriteOutcome]
    /// Why nothing moved: `paused_grew`, `read_only`, `account_not_allowed`, or empty.
    public var skipped: String

    public init(runID: String, cleanupID: String, at: Date, moved: Int, outcomes: [WriteOutcome], skipped: String) {
        self.runID = runID
        self.cleanupID = cleanupID
        self.at = at
        self.moved = moved
        self.outcomes = outcomes
        self.skipped = skipped
    }
}

public struct CleanupReviewItem: Codable, Sendable, Hashable {
    public var runID: String
    public var cleanupID: String
    public var cleanupName: String
    public var at: Date
    /// Subject and sender come from the index; a message the index no longer has shows none.
    public var message: CleanupMessage
    public var fromMailboxID: String
    public var toMailboxID: String
    public var restored: Bool

    public init(
        runID: String, cleanupID: String, cleanupName: String, at: Date, message: CleanupMessage,
        fromMailboxID: String, toMailboxID: String, restored: Bool
    ) {
        self.runID = runID
        self.cleanupID = cleanupID
        self.cleanupName = cleanupName
        self.at = at
        self.message = message
        self.fromMailboxID = fromMailboxID
        self.toMailboxID = toMailboxID
        self.restored = restored
    }
}

public struct CleanupCount: Codable, Sendable, Hashable {
    /// A cleanup's name, or a sender's address.
    public var key: String
    public var count: Int

    public init(key: String, count: Int) {
        self.key = key
        self.count = count
    }
}

/// `review_cleanups`: what moved in the last day, week or month, newest first.
public struct CleanupReview: Codable, Sendable, Hashable {
    public static let maxItems = 500
    public var period: CleanupPeriod
    public var since: Date
    public var moved: Int
    public var byCleanup: [CleanupCount]
    public var bySender: [CleanupCount]
    /// Up to `maxItems`, newest first.
    public var items: [CleanupReviewItem]

    public init(
        period: CleanupPeriod, since: Date, moved: Int, byCleanup: [CleanupCount], bySender: [CleanupCount],
        items: [CleanupReviewItem]
    ) {
        self.period = period
        self.since = since
        self.moved = moved
        self.byCleanup = byCleanup
        self.bySender = bySender
        self.items = items
    }
}
