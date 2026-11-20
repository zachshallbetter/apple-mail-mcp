import Foundation

/// What the host app shows to confirm one send (decisions 0003, 0017). Every string is already made safe for display
/// (control, format and line-separator characters removed, lengths capped), so the app shows it as it is.
public struct ConfirmationPrompt: Codable, Sendable, Hashable {
    public var confirmationID: String
    /// The draft digest the confirmation covers; the app's answer must repeat it.
    public var digest: String
    public var from: String
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    public var subject: String
    /// Attachment names with sizes, for example `report.pdf (1.2 MB)`.
    public var attachments: [String]
    /// The first characters of the body.
    public var bodyExcerpt: String
    public var bodyTruncated: Bool
    public var expiresAt: Date

    public init(
        confirmationID: String, digest: String, from: String, to: [String], cc: [String], bcc: [String],
        subject: String, attachments: [String], bodyExcerpt: String, bodyTruncated: Bool, expiresAt: Date
    ) {
        self.confirmationID = confirmationID
        self.digest = digest
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.attachments = attachments
        self.bodyExcerpt = bodyExcerpt
        self.bodyTruncated = bodyTruncated
        self.expiresAt = expiresAt
    }
}

/// The app's answer to one prompt. It counts only when `confirmationID` and `digest` match the prompt it answers.
public struct ConfirmationReply: Codable, Sendable, Hashable {
    public enum Answer: String, Codable, Sendable { case send, cancel }

    public var confirmationID: String
    public var digest: String
    public var answer: Answer

    public init(confirmationID: String, digest: String, answer: Answer) {
        self.confirmationID = confirmationID
        self.digest = digest
        self.answer = answer
    }
}
