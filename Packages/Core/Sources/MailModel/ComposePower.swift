import Foundation

// Signatures, templates and scheduled send (decision 0023). Signatures are Mail's; templates are kept by the server;
// a scheduled send is confirmed when it is scheduled and checked again, by digest, when it goes out (decision 0018).

// MARK: Signatures

public struct MailSignature: Codable, Sendable, Hashable {
    public var name: String
    /// The signature as plain text, as Mail reports it.
    public var text: UntrustedText

    public init(name: String, text: UntrustedText) {
        self.name = name
        self.text = text
    }
}

// MARK: Templates

public struct MailTemplate: Codable, Sendable, Hashable {
    public static let maxNameCharacters = 120
    public static let maxSubjectCharacters = 998
    public static let maxBodyCharacters = 100_000
    public static let maxPlaceholders = 50
    public var name: String
    public var subject: String
    public var body: String
    /// Every `{{name}}` in the subject and body, in order of first use.
    public var placeholders: [String]
    public var updatedAt: Date

    public init(name: String, subject: String, body: String, placeholders: [String], updatedAt: Date) {
        self.name = name
        self.subject = subject
        self.body = body
        self.placeholders = placeholders
        self.updatedAt = updatedAt
    }
}

public struct TemplateInput: Codable, Sendable, Hashable {
    public var name: String
    public var subject: String
    public var body: String

    public init(name: String, subject: String, body: String) {
        self.name = name
        self.subject = subject
        self.body = body
    }
}

/// A draft from a template: every placeholder must have a value, and every value a placeholder.
public struct TemplateDraftRequest: Codable, Sendable, Hashable {
    public static let maxValueCharacters = 10_000
    public var name: String
    public var values: [String: String]
    /// Everything but subject and body, which come from the template.
    public var draft: DraftInput

    public init(name: String, values: [String: String], draft: DraftInput) {
        self.name = name
        self.values = values
        self.draft = draft
    }
}

// MARK: Scheduled send

public enum ScheduledSendState: String, Codable, Sendable, Hashable, CaseIterable {
    case pendingConfirmation = "pending_confirmation"
    case declined, expired
    /// Confirmed; waits for its time.
    case scheduled
    case sent
    /// Not sent: the draft changed, sending was turned off, or Mail failed. `error` says which.
    case failed
    /// Not sent: the agent wasn't running until more than an hour after the time.
    case missed
    case cancelled
}

public struct ScheduledSend: Codable, Sendable, Hashable {
    /// The latest a send may go out after its time; later it is `missed`.
    public static let lateness: TimeInterval = 3_600
    public static let minSecondsAhead: TimeInterval = 60
    public static let maxDaysAhead = 366
    /// `sch_` plus 32 lower-case hex characters; also the confirmation ID.
    public var id: String
    public var draftID: String
    public var accountID: String
    public var at: Date
    public var state: ScheduledSendState
    public var error: MailServiceError?

    public init(
        id: String, draftID: String, accountID: String, at: Date, state: ScheduledSendState,
        error: MailServiceError? = nil
    ) {
        self.id = id
        self.draftID = draftID
        self.accountID = accountID
        self.at = at
        self.state = state
        self.error = error
    }
}

/// What the host app shows for a scheduled send: the send, as for sending now, and when it goes out.
public struct ScheduledSendPrompt: Codable, Sendable, Hashable {
    public var confirmationID: String
    /// Covers the draft's d2 digest and the time.
    public var digest: String
    public var send: ConfirmationPrompt
    public var at: Date
    public var expiresAt: Date

    public init(confirmationID: String, digest: String, send: ConfirmationPrompt, at: Date, expiresAt: Date) {
        self.confirmationID = confirmationID
        self.digest = digest
        self.send = send
        self.at = at
        self.expiresAt = expiresAt
    }
}
