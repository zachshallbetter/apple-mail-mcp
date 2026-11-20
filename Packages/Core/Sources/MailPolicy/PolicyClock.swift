import Foundation

public protocol PolicyClock: Sendable {
    func now() -> Date
}

public struct SystemPolicyClock: PolicyClock {
    public init() {}
    public func now() -> Date { Date() }
}

/// Produces confirmation IDs. These are bearer tokens for a pending send, not identity hashes, so they are random.
public protocol ConfirmationIDGenerator: Sendable {
    func next() -> String
}

/// `cfm_` plus 32 lower-case hex characters: 128 bits from `SystemRandomNumberGenerator`.
public struct SystemConfirmationIDGenerator: ConfirmationIDGenerator {
    public init() {}

    public func next() -> String {
        var generator = SystemRandomNumberGenerator()
        let high = generator.next()
        let low = generator.next()
        return "cfm_" + Self.hex(high) + Self.hex(low)
    }

    private static func hex(_ value: UInt64) -> String {
        let digits = String(value, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }
}
