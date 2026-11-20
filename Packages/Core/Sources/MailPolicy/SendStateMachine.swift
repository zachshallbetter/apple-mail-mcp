import MailModel

/// Internal phase of a send request. `confirmed` is public as `pending_confirmation` (the contract has no
/// intermediate state) but blocks a second confirmation, so one request can never send twice.
public enum SendPhase: String, Sendable, Hashable, CaseIterable {
    case pending
    /// The user clicked and the digest matched; the send is in flight.
    case confirmed
    case sent
    case declined
    case expired
    case failed

    public var publicState: SendState {
        switch self {
        case .pending, .confirmed: return .pendingConfirmation
        case .sent: return .sent
        case .declined: return .declined
        case .expired: return .expired
        case .failed: return .failed
        }
    }

    public var isTerminal: Bool {
        switch self {
        case .pending, .confirmed: return false
        case .sent, .declined, .expired, .failed: return true
        }
    }
}

public enum SendEvent: String, Sendable, Hashable, CaseIterable {
    /// The user confirmed and the draft read back from Mail matches the requested digest.
    case confirmDigestMatch = "confirm_digest_match"
    /// The user confirmed but the draft no longer matches.
    case confirmDigestMismatch = "confirm_digest_mismatch"
    case decline
    /// The deadline passed.
    case expire
    /// Mail reported the send succeeded.
    case sendSucceeded = "send_succeeded"
    case sendFailed = "send_failed"
    /// Every recipient is on the trusted list (0012 choice A option 2): confirmed without the dialog.
    case autoConfirmTrusted = "auto_confirm_trusted"
}

/// The only place phase changes are defined. Every (phase, event) pair is spelled out; there are no default branches.
///
/// | phase     | confirmDigestMatch    | confirmDigestMismatch | decline  | expire                | sendSucceeded | sendFailed |
/// |-----------|-----------------------|-----------------------|----------|-----------------------|---------------|------------|
/// | pending   | confirmed (expired*)  | declined (expired*)   | declined | expired (illegal**)   | illegal       | illegal    |
///
/// `autoConfirmTrusted` behaves like `confirmDigestMatch` from `pending` and is illegal from every other phase.
///
/// | confirmed | illegal               | illegal               | illegal  | illegal               | sent          | failed     |
/// | sent      | illegal               | illegal               | illegal  | illegal               | illegal       | illegal    |
/// | declined  | illegal               | illegal               | illegal  | illegal               | illegal       | illegal    |
/// | expired   | illegal               | illegal               | illegal  | illegal               | illegal       | illegal    |
/// | failed    | illegal               | illegal               | illegal  | illegal               | illegal       | illegal    |
///
/// \* When the deadline has passed, a confirm event expires the request instead.
/// \*\* `expire` is legal only once the deadline has passed.
public enum SendStateMachine {
    public static func next(
        from phase: SendPhase, on event: SendEvent, deadlinePassed: Bool
    ) throws(PolicyError) -> SendPhase {
        let illegal = PolicyError.illegalTransition(phase: phase, event: event)
        switch phase {
        case .pending:
            switch event {
            case .confirmDigestMatch, .autoConfirmTrusted: return deadlinePassed ? .expired : .confirmed
            case .confirmDigestMismatch: return deadlinePassed ? .expired : .declined
            case .decline: return .declined
            case .expire:
                if deadlinePassed { return .expired }
                throw illegal
            case .sendSucceeded, .sendFailed: throw illegal
            }
        case .confirmed:
            switch event {
            case .sendSucceeded: return .sent
            case .sendFailed: return .failed
            case .confirmDigestMatch, .confirmDigestMismatch, .decline, .expire, .autoConfirmTrusted: throw illegal
            }
        case .sent, .declined, .expired, .failed:
            switch event {
            case .confirmDigestMatch, .confirmDigestMismatch, .decline, .expire, .sendSucceeded, .sendFailed,
                .autoConfirmTrusted:
                throw illegal
            }
        }
    }
}
