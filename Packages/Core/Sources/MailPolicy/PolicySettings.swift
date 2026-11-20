import Foundation
import MailModel

/// Host-app policy settings (PRD §6; decisions 0002, 0003, 0012). Validated on construction and on decode,
/// so a `PolicySettings` value is always usable.
public struct PolicySettings: Codable, Sendable, Hashable {
    public static let defaultConfirmationTimeout: TimeInterval = 600
    public static let maximumConfirmationTimeout: TimeInterval = 86_400

    /// `~/Downloads/Apple Mail MCP` for the current user.
    public static var defaultAttachmentFolder: String {
        (NSHomeDirectory() as NSString).appendingPathComponent("Downloads/Apple Mail MCP")
    }

    /// When on, refuses every mutation and every send. Overrides everything else.
    public let readOnly: Bool
    /// Send policy; default off (0002).
    public let sendEnabled: Bool
    /// Accounts writes may touch. Nil means all accounts; an empty set means none.
    public let accountAllowlist: Set<String>?
    /// Lower-cased trusted addresses (`alice@example.com`) and domains (`example.com`) for 0012 choice A option 2
    /// (accepted 2026-11-16). A send skips the host-app dialog only when every To, Cc and Bcc recipient matches an
    /// address exactly or has exactly a listed domain (subdomains do not match). Empty by default.
    public let trustedRecipients: Set<String>
    /// Absolute path of the folder attachments may come from.
    public let attachmentFolder: String
    /// Seconds a send confirmation stays valid (default 10 minutes).
    public let confirmationTimeout: TimeInterval

    /// True when `email` is trusted: an exact address entry, or its domain is exactly a domain entry.
    public func isTrusted(_ email: String) -> Bool {
        let address = email.trimmingCharacters(in: .whitespaces).lowercased()
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
        return trustedRecipients.contains(address) || trustedRecipients.contains(String(parts[1]))
    }

    /// True when there is at least one recipient and every one is trusted.
    public func allTrusted(_ recipients: [Address]) -> Bool {
        !recipients.isEmpty && recipients.allSatisfy { isTrusted($0.email) }
    }

    public init(
        readOnly: Bool = false,
        sendEnabled: Bool = false,
        accountAllowlist: Set<String>? = nil,
        trustedRecipients: Set<String> = [],
        attachmentFolder: String = PolicySettings.defaultAttachmentFolder,
        confirmationTimeout: TimeInterval = PolicySettings.defaultConfirmationTimeout
    ) throws(PolicyError) {
        guard attachmentFolder.hasPrefix("/"), !attachmentFolder.utf8.contains(0),
            !attachmentFolder.split(separator: "/").isEmpty,
            !attachmentFolder.split(separator: "/").contains("..")
        else {
            throw .invalidSettings(
                field: "attachmentFolder", reason: "must be an absolute path below the root without '..'")
        }
        guard confirmationTimeout.isFinite, confirmationTimeout > 0,
            confirmationTimeout <= Self.maximumConfirmationTimeout
        else {
            throw .invalidSettings(field: "confirmationTimeout", reason: "must be in (0, 86400] seconds")
        }
        if let accountAllowlist, accountAllowlist.contains(where: \.isEmpty) {
            throw .invalidSettings(field: "accountAllowlist", reason: "empty account id")
        }
        for entry in trustedRecipients {
            guard !entry.isEmpty, entry == entry.lowercased(), !entry.contains(where: \.isWhitespace) else {
                throw .invalidSettings(field: "trustedRecipients", reason: "entries must be lower-case, no spaces")
            }
            let parts = entry.split(separator: "@", omittingEmptySubsequences: false)
            let domain = parts.last ?? ""
            guard parts.count <= 2, parts.allSatisfy({ !$0.isEmpty }), domain.contains("."),
                !domain.hasPrefix("."), !domain.hasSuffix(".")
            else {
                throw .invalidSettings(
                    field: "trustedRecipients", reason: "entries must be an address (a@b.c) or a domain (b.c)")
            }
        }
        self.readOnly = readOnly
        self.sendEnabled = sendEnabled
        self.accountAllowlist = accountAllowlist
        self.trustedRecipients = trustedRecipients
        self.attachmentFolder = attachmentFolder
        self.confirmationTimeout = confirmationTimeout
    }

    private enum CodingKeys: String, CodingKey {
        case readOnly, sendEnabled, accountAllowlist, trustedRecipients, attachmentFolder, confirmationTimeout
    }

    /// Missing keys take the documented defaults; invalid values fail decoding.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(
                readOnly: try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false,
                sendEnabled: try c.decodeIfPresent(Bool.self, forKey: .sendEnabled) ?? false,
                accountAllowlist: try c.decodeIfPresent(Set<String>.self, forKey: .accountAllowlist),
                trustedRecipients: try c.decodeIfPresent(Set<String>.self, forKey: .trustedRecipients) ?? [],
                attachmentFolder: try c.decodeIfPresent(String.self, forKey: .attachmentFolder)
                    ?? PolicySettings.defaultAttachmentFolder,
                confirmationTimeout: try c.decodeIfPresent(TimeInterval.self, forKey: .confirmationTimeout)
                    ?? PolicySettings.defaultConfirmationTimeout
            )
        } catch let error as PolicyError {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "invalid policy settings: \(error)"))
        }
    }
}
