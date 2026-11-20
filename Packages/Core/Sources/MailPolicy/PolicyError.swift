import MailModel

/// Why an attachment path was refused (PRD §6: attachments only from the allowlisted folder).
public enum AttachmentRejection: String, Sendable, Hashable, CaseIterable {
    case empty
    case containsNUL = "contains_nul"
    case notAbsolute = "not_absolute"
    case traversal
    case folderUnavailable = "folder_unavailable"
    case notFound = "not_found"
    case outsideFolder = "outside_folder"
    case notRegularFile = "not_regular_file"
    case ioError = "io_error"
}

/// Every failure in MailPolicy. Nothing here is retried or swallowed (critical-path rule: unknown error fails).
public enum PolicyError: Error, Sendable, Equatable {
    case invalidSettings(field: String, reason: String)

    case attachmentRejected(AttachmentRejection)
    /// An attachment file's size or content changed after the confirmation was requested.
    case attachmentChanged

    /// The draft digest could not be built (a field exceeded the serializer's range).
    case digestUnavailable
    case unknownConfirmation(id: String)
    case illegalTransition(phase: SendPhase, event: SendEvent)
    /// The draft changed (or is a different draft) between request and send; the confirmation is now declined.
    case digestMismatch(confirmationID: String)
    /// The confirmation lapsed before it was used; it is now expired.
    case confirmationExpired(confirmationID: String)
    /// A send for this draft is already in flight.
    case sendInFlight(draftID: String)
    case tooManyPending(limit: Int)
    /// The user declined this exact draft a moment ago; it cannot be put to them again until the cooldown ends.
    case recentlyDeclined(draftID: String)
    case confirmationIDCollision

    case auditInvalidField(String)
    case auditIO(operation: String, errno: Int32)
    case auditInsecureFile(reason: String)

    /// The error as the service contract reports it.
    public var serviceError: MailServiceError {
        switch self {
        case .invalidSettings(let field, let reason):
            return .invalidArgument(field: field, reason: reason)
        case .attachmentRejected(let reason):
            return .policyDenied(reason: "attachment path rejected: \(reason.rawValue)")
        case .attachmentChanged:
            return .policyDenied(reason: "attachment changed after the confirmation was requested")
        case .digestUnavailable:
            return .internalError(reason: "draft digest unavailable")
        case .unknownConfirmation(let id):
            return .notFound(id: id)
        case .illegalTransition:
            return .internalError(reason: "illegal send state transition")
        case .digestMismatch:
            return .policyDenied(reason: "draft changed after the confirmation was requested")
        case .confirmationExpired:
            return .policyDenied(reason: "confirmation expired")
        case .sendInFlight:
            return .policyDenied(reason: "a send for this draft is already in flight")
        case .tooManyPending:
            return .policyDenied(reason: "too many pending confirmations")
        case .recentlyDeclined:
            return .policyDenied(
                reason: "the user declined this draft recently; change the draft or wait before asking again")
        case .confirmationIDCollision:
            return .internalError(reason: "confirmation id collision")
        case .auditInvalidField, .auditIO, .auditInsecureFile:
            return .internalError(reason: "audit log unavailable")
        }
    }
}
