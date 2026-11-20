import Foundation
import MailKit
import XPCProtocol
import os

// Principal class of the MailKit extension (spike S6). It declares one capability, the message action handler, and
// uses it only to tell the agent that a message arrived; it never acts on the message.
//
// The SDK marks MEExtension as main-actor, but Mail creates this object and asks it for handlers on a background
// thread, so Swift 6's isolation check trapped in init (live run, 2026-11-18). Both are nonisolated: they touch no
// main-actor state.
final class MailExtension: NSObject, @preconcurrency MEExtension {
    nonisolated override init() { super.init() }

    nonisolated func handlerForMessageActions() -> MEMessageActionHandler { MessageArrivalHandler.shared }
}

/// Mail calls this for each message it downloads. The handler reports the message's Message-ID to the agent and
/// always answers "no action", so Mail's behaviour is unchanged.
final class MessageArrivalHandler: NSObject, MEMessageActionHandler, @unchecked Sendable {
    static let shared = MessageArrivalHandler()

    /// The one header the agent needs to find the message in its index.
    var requiredHeaders: [String] { ["message-id"] }

    func decideAction(for message: MEMessage) async -> MEMessageActionDecision? {
        let raw = message.headers?.first { $0.key.lowercased() == "message-id" }?.value.first ?? ""
        let messageID = raw.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t"))
        AgentLink.shared.messageArrived(messageID)
        return nil
    }
}

/// The connection to the agent's events service, named in Info.plist and checked against the agent's code-signing
/// requirement. Reconnects on the next message after an interruption or invalidation.
final class AgentLink: @unchecked Sendable {
    static let shared = AgentLink()

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "apple-mail-mcp.mailextension", category: "events")
    private let lock = NSLock()
    private var connection: NSXPCConnection?

    func messageArrived(_ messageID: String) {
        guard let proxy = proxy() else { return }
        proxy.messageArrived(messageID) { [logger] accepted in
            if !accepted { logger.error("the agent refused a mail event") }
        }
    }

    private func proxy() -> MailEventsXPC? {
        lock.lock()
        defer { lock.unlock() }
        if connection == nil {
            guard let service = Bundle.main.object(forInfoDictionaryKey: "AMMEventsService") as? String,
                let requirement = Bundle.main.object(forInfoDictionaryKey: "AMMAgentRequirement") as? String
            else {
                logger.fault("missing AMMEventsService or AMMAgentRequirement in Info.plist")
                return nil
            }
            let link = NSXPCConnection(machServiceName: service, options: [])
            link.remoteObjectInterface = NSXPCInterface(with: MailEventsXPC.self)
            link.setCodeSigningRequirement(requirement)
            link.invalidationHandler = { [weak self] in self?.drop() }
            link.interruptionHandler = { [weak self] in self?.drop() }
            link.resume()
            connection = link
        }
        return connection?.remoteObjectProxyWithErrorHandler { [logger] error in
            logger.error("mail event not delivered: \(error.localizedDescription, privacy: .public)")
        } as? MailEventsXPC
    }

    private func drop() {
        lock.lock()
        connection?.invalidate()
        connection = nil
        lock.unlock()
    }
}
