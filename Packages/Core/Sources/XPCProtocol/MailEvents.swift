import Foundation

// Mail events (spike S6; decision 0001): the MailKit extension tells the agent about each message Mail downloads, so
// the index can pick it up at once instead of on the next timed pass. The agent serves this on a Mach service named
// under the app group, the only names a sandboxed extension may look up, and admits only the signed extension. Only
// the Message-ID crosses; no message content leaves Mail this way.

/// What the agent exports to the extension.
@objc public protocol MailEventsXPC: Sendable {
    /// `messageID` is the Message-ID header without angle brackets, or empty when the message has none.
    @objc(messageArrived:reply:)
    func messageArrived(_ messageID: String, reply: @escaping @Sendable (Bool) -> Void)
}
