import Foundation

// Follow-up and snooze (decision 0022). Follow-ups are watched by the agent and change no mail. A snooze moves
// messages to a Snoozed mailbox now and back to the Inbox later, so it is confirmed in the host app like a send.

// MARK: Follow-ups

public enum FollowUpState: String, Codable, Sendable, Hashable, CaseIterable {
    /// Before the due date, with no reply yet.
    case waiting
    /// Past the due date with no reply.
    case due
    /// Someone else wrote in the thread after the follow-up was set.
    case answered
}

public struct FollowUpRequest: Codable, Sendable, Hashable {
    public static let maxNoteCharacters = 500
    /// How far ahead a follow-up may be set.
    public static let maxDaysAhead = 366
    public var threadID: String
    public var due: Date
    public var note: String?
    /// Also create a reminder in Reminders, with the due date and a link to the message.
    public var remind: Bool

    public init(threadID: String, due: Date, note: String? = nil, remind: Bool = false) {
        self.threadID = threadID
        self.due = due
        self.note = note
        self.remind = remind
    }
}

public struct FollowUp: Codable, Sendable, Hashable {
    /// `fup_` plus 32 lower-case hex characters.
    public var id: String
    public var threadID: String
    /// The thread's newest message when the follow-up was set.
    public var messageID: String
    public var subject: UntrustedText
    public var setAt: Date
    public var due: Date
    public var note: String?
    /// The reminder the server made in Reminders, if any.
    public var reminderID: String?
    public var state: FollowUpState

    public init(
        id: String, threadID: String, messageID: String, subject: UntrustedText, setAt: Date, due: Date, note: String?,
        reminderID: String?, state: FollowUpState
    ) {
        self.id = id
        self.threadID = threadID
        self.messageID = messageID
        self.subject = subject
        self.setAt = setAt
        self.due = due
        self.note = note
        self.reminderID = reminderID
        self.state = state
    }
}

/// `list_follow_ups`: follow-ups set through the server, and threads whose newest message is the user's.
public struct FollowUpList: Codable, Sendable, Hashable {
    public var followUps: [FollowUp]
    public var awaitingReply: [MessageSummary]

    public init(followUps: [FollowUp], awaitingReply: [MessageSummary]) {
        self.followUps = followUps
        self.awaitingReply = awaitingReply
    }
}

// MARK: Snooze

public struct SnoozeRequest: Codable, Sendable, Hashable {
    public static let maxIDs = 50
    /// The earliest `until`, in seconds from now.
    public static let minSeconds: TimeInterval = 60
    public static let maxDaysAhead = 366
    public var ids: [String]
    public var until: Date

    public init(ids: [String], until: Date) {
        self.ids = ids
        self.until = until
    }
}

public enum SnoozeRequestState: String, Codable, Sendable, Hashable, CaseIterable {
    case pendingConfirmation = "pending_confirmation"
    /// Confirmed and moved; `snoozed` lists each message's outcome.
    case applied, declined, expired, failed
}

public struct SnoozeStatus: Codable, Sendable, Hashable {
    public var confirmationID: String
    public var state: SnoozeRequestState
    public var until: Date
    /// One outcome per requested message once applied.
    public var outcomes: [WriteOutcome]
    public var error: MailServiceError?

    public init(
        confirmationID: String, state: SnoozeRequestState, until: Date, outcomes: [WriteOutcome] = [],
        error: MailServiceError? = nil
    ) {
        self.confirmationID = confirmationID
        self.state = state
        self.until = until
        self.outcomes = outcomes
        self.error = error
    }
}

public enum SnoozedState: String, Codable, Sendable, Hashable, CaseIterable {
    /// In the Snoozed mailbox, waiting for its time.
    case snoozed
    /// Moved back to the Inbox and marked unread.
    case returned
    /// Moved out of Snoozed by someone else before its time; left where it was.
    case movedAway = "moved_away"
    /// The move back failed; the message stays in Snoozed.
    case failed
}

public struct SnoozedMessage: Codable, Sendable, Hashable {
    public var messageID: String
    public var accountID: String
    public var subject: UntrustedText
    public var until: Date
    public var state: SnoozedState

    public init(messageID: String, accountID: String, subject: UntrustedText, until: Date, state: SnoozedState) {
        self.messageID = messageID
        self.accountID = accountID
        self.subject = subject
        self.until = until
        self.state = state
    }
}

/// What the host app shows for a snooze: each message, where it is, and when it comes back.
public struct SnoozePrompt: Codable, Sendable, Hashable {
    public var confirmationID: String
    public var digest: String
    /// One line per message: sender and subject, display-safe.
    public var messages: [String]
    public var until: Date
    public var expiresAt: Date

    public init(confirmationID: String, digest: String, messages: [String], until: Date, expiresAt: Date) {
        self.confirmationID = confirmationID
        self.digest = digest
        self.messages = messages
        self.until = until
        self.expiresAt = expiresAt
    }
}
