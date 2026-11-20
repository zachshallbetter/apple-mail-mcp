import Foundation
import MailModel
import Synchronization

// The confirmation channel (decision 0017): a Mach service of the agent's own that admits only the signed host app,
// separate from the shim's service, so nothing the model reaches can answer a confirmation. The app connects and
// exports a presenter; the agent sends it prompts and takes the app's answers.

/// What the agent exports to the app: a call the app makes so the connection exists before any prompt, and the
/// cleanup review and restore behind the app's Activity page (decision 0027). Each reply is a JSON
/// `CleanupDeskReply`.
@objc public protocol ConfirmationAgentXPC: Sendable {
    @objc(attachWithReply:)
    func attach(reply: @escaping @Sendable (Bool) -> Void)

    /// `period` is `day`, `week` or `month`; `cleanupID` nil for every cleanup. Replies with a `CleanupReview`.
    @objc(reviewCleanups:cleanupID:reply:)
    func reviewCleanups(_ period: String, cleanupID: String?, reply: @escaping @Sendable (Data) -> Void)

    /// Moves a run's messages that aren't restored yet back where they came from. Replies with a `WriteResult`.
    @objc(restoreCleanupRun:reply:)
    func restoreCleanupRun(_ runID: String, reply: @escaping @Sendable (Data) -> Void)
}

/// The answer to a cleanup call on the confirmation channel: the value, or the service's error.
public enum CleanupDeskReply<Value: Codable & Sendable>: Codable, Sendable {
    case value(Value)
    case failure(MailServiceError)
}

/// The agent's cleanup review and restore, as the app's Activity page uses them. The agent supplies its write
/// service's calls, so policy, the account allowlist and the audit log apply as they do to a client.
public struct CleanupDesk: Sendable {
    public var review: @Sendable (CleanupPeriod, String?) async throws(MailServiceError) -> CleanupReview
    public var restore: @Sendable (String) async throws(MailServiceError) -> WriteResult

    public init(
        review: @escaping @Sendable (CleanupPeriod, String?) async throws(MailServiceError) -> CleanupReview,
        restore: @escaping @Sendable (String) async throws(MailServiceError) -> WriteResult
    ) {
        self.review = review
        self.restore = restore
    }
}

/// What the app exports to the agent. `prompt` is a JSON `ConfirmationRequest` (a send or a rule change); `reply`
/// receives a JSON `ConfirmationReply`, or empty data when the prompt went unanswered.
@objc public protocol ConfirmationPresenterXPC: Sendable {
    @objc(presentPrompt:reply:)
    func present(_ prompt: Data, reply: @escaping @Sendable (Data) -> Void)
}

/// The agent's side: keeps the app's connection and asks it to confirm. One presenter at a time; a newer connection
/// replaces an older one.
///
/// `@unchecked Sendable`: inherits `NSObject`; the only mutable state is guarded by a `Mutex`.
public final class ConfirmationBroker: NSObject, NSXPCListenerDelegate, ConfirmationAgentXPC, @unchecked Sendable {
    public enum Outcome: Sendable, Equatable { case send, cancel, noAnswer }

    /// `NSXPCConnection` is thread-safe but not marked `Sendable`; this box lets the `Mutex` hold it.
    private struct Held: @unchecked Sendable {
        let connection: NSXPCConnection
    }

    private let presenter = Mutex<Held?>(nil)
    private let desk = Mutex<CleanupDesk?>(nil)
    private let requirement: String?
    private let launchApp: @Sendable () -> Void
    private let attachWait: Duration

    /// `requirement` is the app's code-signing requirement, applied to every connection. `launchApp` opens the app
    /// when a prompt arrives with no app connected; the broker then waits up to `attachWait` for it to connect.
    public init(requirement: String?, attachWait: Duration = .seconds(20), launchApp: @escaping @Sendable () -> Void) {
        self.requirement = requirement
        self.launchApp = launchApp
        self.attachWait = attachWait
        super.init()
    }

    public var hasPresenter: Bool { presenter.withLock { $0 != nil } }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        if let requirement { connection.setCodeSigningRequirement(requirement) }
        connection.exportedInterface = NSXPCInterface(with: ConfirmationAgentXPC.self)
        connection.exportedObject = self
        connection.remoteObjectInterface = NSXPCInterface(with: ConfirmationPresenterXPC.self)
        let id = ObjectIdentifier(connection)
        let clear: @Sendable () -> Void = { [weak self] in
            self?.presenter.withLock { current in
                if let held = current, ObjectIdentifier(held.connection) == id { current = nil }
            }
        }
        connection.invalidationHandler = clear
        connection.interruptionHandler = clear
        let held = Held(connection: connection)
        presenter.withLock { $0 = held }
        connection.resume()
        return true
    }

    public func attach(reply: @escaping @Sendable (Bool) -> Void) { reply(true) }

    /// Supplies the cleanup review and restore; until then those calls reply with an error.
    public func serve(_ desk: CleanupDesk) { self.desk.withLock { $0 = desk } }

    public func reviewCleanups(_ period: String, cleanupID: String?, reply: @escaping @Sendable (Data) -> Void) {
        let desk = desk.withLock { $0 }
        Task {
            reply(
                await Self.answer(desk) { desk throws(MailServiceError) in
                    guard let period = CleanupPeriod(rawValue: period) else {
                        throw .invalidArgument(field: "period", reason: "day, week or month")
                    }
                    return try await desk.review(period, cleanupID)
                })
        }
    }

    public func restoreCleanupRun(_ runID: String, reply: @escaping @Sendable (Data) -> Void) {
        let desk = desk.withLock { $0 }
        Task { reply(await Self.answer(desk) { desk throws(MailServiceError) in try await desk.restore(runID) }) }
    }

    static func answer<Value: Codable & Sendable>(
        _ desk: CleanupDesk?, _ call: (CleanupDesk) async throws(MailServiceError) -> Value
    ) async -> Data {
        let reply: CleanupDeskReply<Value>
        if let desk {
            do throws(MailServiceError) { reply = .value(try await call(desk)) } catch { reply = .failure(error) }
        } else {
            reply = .failure(.internalError(reason: "cleanup review isn't available yet"))
        }
        return (try? JSONEncoder().encode(reply)) ?? Data()
    }

    /// Shows `prompt` in the app and waits for the answer until the prompt expires. `.send` only when the reply
    /// repeats the prompt's confirmation ID and digest; anything else is `.cancel` or `.noAnswer`.
    public func ask(_ prompt: ConfirmationRequest) async -> Outcome {
        if !hasPresenter {
            launchApp()
            let deadline = ContinuousClock.now + attachWait
            while !hasPresenter, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(200)) }
        }
        guard let connection = presenter.withLock({ $0 })?.connection, let data = try? JSONEncoder().encode(prompt)
        else {
            return .noAnswer
        }
        let wait = max(prompt.expiresAt.timeIntervalSinceNow, 0) + 5
        return await withCheckedContinuation { continuation in
            let resumed = Mutex(false)
            let finish: @Sendable (Outcome) -> Void = { outcome in
                let first = resumed.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: outcome) }
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in finish(.noAnswer) }
            guard let presenter = proxy as? ConfirmationPresenterXPC else {
                finish(.noAnswer)
                return
            }
            presenter.present(data) { replyData in finish(Self.outcome(of: replyData, for: prompt)) }
            Task {
                try? await Task.sleep(for: .seconds(wait))
                finish(.noAnswer)
            }
        }
    }

    /// The answer a reply gives to `prompt`: `.send` or `.cancel` only when it names the same confirmation and digest.
    static func outcome(of replyData: Data, for prompt: ConfirmationRequest) -> Outcome {
        guard !replyData.isEmpty, let reply = try? JSONDecoder().decode(ConfirmationReply.self, from: replyData),
            reply.confirmationID == prompt.confirmationID, reply.digest == prompt.digest
        else { return .noAnswer }
        return reply.answer == .send ? .send : .cancel
    }
}

/// The app's side: decodes prompts and hands them to `show`, which calls back with the user's answer (nil when the
/// prompt closes unanswered).
///
/// `@unchecked Sendable`: inherits `NSObject`; its only property is an immutable `Sendable` closure.
public final class ConfirmationPresenter: NSObject, ConfirmationPresenterXPC, @unchecked Sendable {
    public typealias Show =
        @Sendable (ConfirmationRequest, @escaping @Sendable (ConfirmationReply.Answer?) -> Void) -> Void
    private let show: Show

    public init(show: @escaping Show) {
        self.show = show
        super.init()
    }

    public func present(_ prompt: Data, reply: @escaping @Sendable (Data) -> Void) {
        guard let decoded = try? JSONDecoder().decode(ConfirmationRequest.self, from: prompt) else {
            reply(Data())
            return
        }
        show(decoded) { answer in
            guard let answer,
                let data = try? JSONEncoder().encode(
                    ConfirmationReply(confirmationID: decoded.confirmationID, digest: decoded.digest, answer: answer))
            else {
                reply(Data())
                return
            }
            reply(data)
        }
    }

    /// Configures `connection` to the agent's confirmation service: this presenter exported, the agent's interface
    /// expected, and `agentRequirement` checked. Resumes it and attaches.
    public func connect(_ connection: NSXPCConnection, agentRequirement: String?) {
        if let agentRequirement { connection.setCodeSigningRequirement(agentRequirement) }
        connection.exportedInterface = NSXPCInterface(with: ConfirmationPresenterXPC.self)
        connection.exportedObject = self
        connection.remoteObjectInterface = NSXPCInterface(with: ConfirmationAgentXPC.self)
        connection.resume()
        (connection.remoteObjectProxyWithErrorHandler { _ in } as? ConfirmationAgentXPC)?.attach { _ in }
    }
}
