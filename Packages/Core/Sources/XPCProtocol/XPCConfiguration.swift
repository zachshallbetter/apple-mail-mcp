import Foundation
import Security

/// Anything that can pin its peer's code signature: `NSXPCConnection`; the server applies it to each accepted connection.
public protocol XPCPeerRequirementApplicable {
    func setCodeSigningRequirement(_ requirement: String)
}

extension NSXPCConnection: XPCPeerRequirementApplicable {}

public enum XPCConfigurationError: Error, Sendable, Hashable {
    /// The string is not a valid code signing requirement.
    case invalidPeerRequirement
}

/// Settings shared by both ends of the connection.
///
/// `peerRequirement` is a code signing requirement string (for example pinned to the team ID and
/// bundle identifier). When set it is applied to every connection end this configuration touches;
/// when nil nothing is applied, which is only acceptable for in-process tests. Real enforcement is
/// verified by spike S2.
public struct XPCConfiguration: Sendable, Equatable {
    public let peerRequirement: String?
    /// Deadline applied by the client when a call does not name one.
    public var defaultTimeout: Duration
    /// Longest deadline a server honours, whatever the client asked for.
    public var maxTimeout: Duration
    /// Most requests a server runs at once per connection.
    public var maxInFlight: Int

    public init(
        peerRequirement: String? = nil, defaultTimeout: Duration = .seconds(30), maxTimeout: Duration = .seconds(300),
        maxInFlight: Int = 64
    ) throws(XPCConfigurationError) {
        if let peerRequirement {
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(peerRequirement as CFString, [], &requirement) == errSecSuccess,
                requirement != nil
            else { throw .invalidPeerRequirement }
        }
        self.peerRequirement = peerRequirement
        self.defaultTimeout = defaultTimeout
        self.maxTimeout = maxTimeout
        self.maxInFlight = maxInFlight
    }

    /// Applies the requirement to one connection end when one is configured.
    public func applyPeerRequirement(to endpoint: some XPCPeerRequirementApplicable) {
        guard let peerRequirement else { return }
        endpoint.setCodeSigningRequirement(peerRequirement)
    }
}
