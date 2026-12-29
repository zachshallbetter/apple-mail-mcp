import Foundation

/// Decision 0028. Keys are caller-generated UUIDs; retries must retain the same key and normalized payload.
public struct OrganizeRequest: Codable, Sendable, Hashable {
    public enum Action: String, Codable, Sendable { case archive, move, trash }
    public var key: String
    public var action: Action
    public var ids: [String]
    public var destinationID: String?
    public init(key: String, action: Action, ids: [String], destinationID: String? = nil) {
        self.key = key
        self.action = action
        self.ids = ids
        self.destinationID = destinationID
    }
}

public enum OrganizeItemState: String, Codable, Sendable {
    case prepared, dispatching, uncertain, verified, unchanged, rejected, reconciled
    public var terminal: Bool { self == .verified || self == .unchanged || self == .rejected || self == .reconciled }
}

/// Fixed codes only: do not persist localized AppleScript errors or other personal text.
public enum OrganizeReason: String, Codable, Sendable {
    case timeout, cancelled, rejected, identityChanged, verificationFailed, storageUnavailable, recovered, observed,
        sourceObserved
}

public struct OrganizeItemReceipt: Codable, Sendable, Hashable {
    public var ordinal: Int
    public var messageID: String
    public var accountID: String
    public var sourceID: String
    public var destinationID: String
    public var destinationAccountID: String
    public var state: OrganizeItemState
    public var reason: OrganizeReason?
    public var sourceCount: Int?
    public var destinationCount: Int?
    public var destinationBefore: Int?
    public var observedAt: Date?
    public init(
        ordinal: Int, messageID: String, accountID: String, sourceID: String,
        destinationID: String, destinationAccountID: String, state: OrganizeItemState = .prepared
    ) {
        self.ordinal = ordinal
        self.messageID = messageID
        self.accountID = accountID
        self.sourceID = sourceID
        self.destinationID = destinationID
        self.destinationAccountID = destinationAccountID
        self.state = state
    }
}

public struct OrganizeReceipt: Codable, Sendable, Hashable {
    public var operationID: String
    public var action: OrganizeRequest.Action
    public var createdAt: Date
    public var updatedAt: Date
    public var expired: Bool
    /// Retained even after detail expiry, so current account policy always gates status disclosure.
    public var accountIDs: [String]
    public var items: [OrganizeItemReceipt]
    public var complete: Bool { !items.isEmpty && items.allSatisfy { $0.state.terminal } }
    public init(
        operationID: String, action: OrganizeRequest.Action, createdAt: Date, updatedAt: Date,
        expired: Bool = false, accountIDs: [String], items: [OrganizeItemReceipt]
    ) {
        self.operationID = operationID
        self.action = action
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.expired = expired
        self.accountIDs = accountIDs
        self.items = items
    }
}

/// Unsupported implementations fail closed instead of silently falling back to unjournaled writes.
extension MailWriteService {
    public func pendingOrganize() async throws(MailServiceError) -> [OrganizeReceipt] {
        throw .policyDenied(reason: "organize journal upgrade required")
    }
    public func organizeMessages(_ request: OrganizeRequest) async throws(MailServiceError) -> OrganizeReceipt {
        throw .policyDenied(reason: "organize journal upgrade required")
    }
    public func organizeStatus(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        throw .policyDenied(reason: "organize journal upgrade required")
    }
    public func resumeOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        throw .policyDenied(reason: "organize journal upgrade required")
    }
    public func cancelOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        throw .policyDenied(reason: "organize journal upgrade required")
    }
    public func reconcileOrganize(key: String) async throws(MailServiceError) -> OrganizeReceipt {
        throw .policyDenied(reason: "organize journal upgrade required")
    }
}

/// Trusted in-process dispatch context. Never decoded from a client request.
public enum MailMutationContext {
    @TaskLocal public static var operationID: String?
}
