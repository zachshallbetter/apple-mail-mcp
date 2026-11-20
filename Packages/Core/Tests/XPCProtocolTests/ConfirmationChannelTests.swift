import Foundation
import MailModel
import Synchronization
import Testing

@testable import XPCProtocol

/// Decision 0017: the agent's broker shows a prompt through the app's presenter and acts only on a reply that names
/// the same confirmation and digest.
@Suite struct ConfirmationChannelTests {
    let sendPrompt = ConfirmationPrompt(
        confirmationID: "cfm_1", digest: String(repeating: "a", count: 64), from: "me@example.com",
        to: ["ann@example.com"], cc: [], bcc: [], subject: "Hello", attachments: [], bodyExcerpt: "Hi",
        bodyTruncated: false, expiresAt: Date().addingTimeInterval(30))
    var prompt: ConfirmationRequest { .send(sendPrompt) }

    /// A broker on an anonymous listener and a presenter connected to it, answering with `answer`.
    private func roundTrip(answer: ConfirmationReply.Answer?) async throws -> ConfirmationBroker.Outcome {
        let broker = ConfirmationBroker(requirement: nil, attachWait: .seconds(5)) {}
        let listener = NSXPCListener.anonymous()
        listener.delegate = broker
        listener.resume()
        defer { listener.invalidate() }
        let seen = Mutex<ConfirmationRequest?>(nil)
        let presenter = ConfirmationPresenter { prompt, reply in
            seen.withLock { $0 = prompt }
            reply(answer)
        }
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        presenter.connect(connection, agentRequirement: nil)
        defer { connection.invalidate() }
        let outcome = await broker.ask(prompt)
        #expect(seen.withLock { $0 } == prompt)
        return outcome
    }

    @Test func sendAnswerSends() async throws {
        #expect(try await roundTrip(answer: .send) == .send)
    }

    @Test func cancelAnswerCancels() async throws {
        #expect(try await roundTrip(answer: .cancel) == .cancel)
    }

    @Test func noAnswerIsNoAnswer() async throws {
        #expect(try await roundTrip(answer: nil) == .noAnswer)
    }

    /// A reply for another confirmation or another digest never sends.
    @Test func mismatchedRepliesDoNotCount() throws {
        func outcome(_ reply: ConfirmationReply) throws -> ConfirmationBroker.Outcome {
            ConfirmationBroker.outcome(of: try JSONEncoder().encode(reply), for: prompt)
        }
        #expect(try outcome(.init(confirmationID: "cfm_2", digest: prompt.digest, answer: .send)) == .noAnswer)
        #expect(
            try outcome(.init(confirmationID: "cfm_1", digest: String(repeating: "b", count: 64), answer: .send))
                == .noAnswer)
        #expect(try outcome(.init(confirmationID: "cfm_1", digest: prompt.digest, answer: .send)) == .send)
        #expect(ConfirmationBroker.outcome(of: Data(), for: prompt) == .noAnswer)
        #expect(ConfirmationBroker.outcome(of: Data("junk".utf8), for: prompt) == .noAnswer)
    }

    /// With no app connected the broker opens it, waits, and gives up with no answer.
    @Test func noPresenterLaunchesTheAppThenGivesUp() async {
        let launched = Mutex(0)
        let broker = ConfirmationBroker(requirement: nil, attachWait: .milliseconds(300)) {
            launched.withLock { $0 += 1 }
        }
        #expect(await broker.ask(prompt) == .noAnswer)
        #expect(launched.withLock { $0 } == 1)
    }

    /// A rule change goes through the same channel and binds to its own digest (decision 0020).
    @Test func ruleChangeRoundTrips() async throws {
        let change = ConfirmationRequest.ruleChange(
            RuleChangePrompt(
                confirmationID: "rul_1", digest: String(repeating: "d", count: 64), kind: .create, name: "Invoices",
                before: [], after: ["“Invoices”, on"], notes: [], expiresAt: Date().addingTimeInterval(30)))
        let broker = ConfirmationBroker(requirement: nil, attachWait: .seconds(5)) {}
        let listener = NSXPCListener.anonymous()
        listener.delegate = broker
        listener.resume()
        defer { listener.invalidate() }
        let seen = Mutex<ConfirmationRequest?>(nil)
        let presenter = ConfirmationPresenter { request, reply in
            seen.withLock { $0 = request }
            reply(.send)
        }
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        presenter.connect(connection, agentRequirement: nil)
        defer { connection.invalidate() }
        #expect(await broker.ask(change) == .send)
        #expect(seen.withLock { $0 } == change)
        // A send reply for the rule's ID but another digest doesn't count.
        let wrong = try JSONEncoder().encode(
            ConfirmationReply(confirmationID: "rul_1", digest: sendPrompt.digest, answer: .send))
        #expect(ConfirmationBroker.outcome(of: wrong, for: change) == .noAnswer)
    }

    @Test func snoozeRoundTripsAndCanBeDeclined() async throws {
        let snooze = ConfirmationRequest.snooze(
            SnoozePrompt(
                confirmationID: "snz_1", digest: String(repeating: "e", count: 64),
                messages: ["Ann — Lease", "Bob — Invoice"], until: Date(timeIntervalSince1970: 1_800_000_000),
                expiresAt: Date().addingTimeInterval(30)))
        let broker = ConfirmationBroker(requirement: nil, attachWait: .seconds(5)) {}
        let listener = NSXPCListener.anonymous()
        listener.delegate = broker
        listener.resume()
        defer { listener.invalidate() }
        let seen = Mutex<ConfirmationRequest?>(nil)
        let presenter = ConfirmationPresenter { request, reply in
            seen.withLock { $0 = request }
            reply(.cancel)
        }
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        presenter.connect(connection, agentRequirement: nil)
        defer { connection.invalidate() }
        #expect(await broker.ask(snooze) == .cancel)
        #expect(seen.withLock { $0 } == snooze)
    }

    // MARK: Cleanup review and restore (decision 0027)

    /// Calls the broker's agent interface over a real connection, as the app does, and decodes the reply.
    private func callDesk<Value: Codable & Sendable>(
        _ desk: CleanupDesk?, _ send: @escaping (ConfirmationAgentXPC, @escaping @Sendable (Data) -> Void) -> Void
    ) async throws -> CleanupDeskReply<Value> {
        let broker = ConfirmationBroker(requirement: nil, attachWait: .seconds(5)) {}
        if let desk { broker.serve(desk) }
        let listener = NSXPCListener.anonymous()
        listener.delegate = broker
        listener.resume()
        defer { listener.invalidate() }
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        ConfirmationPresenter { _, reply in reply(nil) }.connect(connection, agentRequirement: nil)
        defer { connection.invalidate() }
        let agent = try #require(connection.remoteObjectProxy as? ConfirmationAgentXPC)
        let data = await withCheckedContinuation { continuation in send(agent) { continuation.resume(returning: $0) } }
        return try JSONDecoder().decode(CleanupDeskReply<Value>.self, from: data)
    }

    /// The desk's calls, in order.
    final class Calls: Sendable {
        let list = Mutex<[String]>([])
        var all: [String] { list.withLock { $0 } }
        func add(_ call: String) { list.withLock { $0.append(call) } }
    }

    private func desk(seen: Calls) -> CleanupDesk {
        CleanupDesk(
            review: { period, cleanupID throws(MailServiceError) in
                seen.add("review \(period.rawValue) \(cleanupID ?? "all")")
                return CleanupReview(
                    period: period, since: Date(timeIntervalSince1970: 0), moved: 0, byCleanup: [], bySender: [],
                    items: [])
            },
            restore: { runID throws(MailServiceError) in
                seen.add("restore \(runID)")
                guard runID == "run_1" else { throw .notFound(id: runID) }
                return WriteResult(outcomes: [])
            })
    }

    @Test func reviewReachesTheDeskWithItsPeriod() async throws {
        let seen = Calls()
        let reply: CleanupDeskReply<CleanupReview> = try await callDesk(desk(seen: seen)) { agent, reply in
            agent.reviewCleanups("week", cleanupID: nil, reply: reply)
        }
        guard case .value(let review) = reply else {
            Issue.record("expected a review, got \(reply)")
            return
        }
        #expect(review.period == .week)
        #expect(seen.all == ["review week all"])
    }

    @Test func reviewRefusesAnUnknownPeriodWithoutCallingTheDesk() async throws {
        let seen = Calls()
        let reply: CleanupDeskReply<CleanupReview> = try await callDesk(desk(seen: seen)) { agent, reply in
            agent.reviewCleanups("year", cleanupID: nil, reply: reply)
        }
        guard case .failure(.invalidArgument(let field, _)) = reply else {
            Issue.record("expected invalidArgument, got \(reply)")
            return
        }
        #expect(field == "period")
        #expect(seen.all.isEmpty)
    }

    @Test func restorePassesTheRunAndItsErrors() async throws {
        let seen = Calls()
        let restored: CleanupDeskReply<WriteResult> = try await callDesk(desk(seen: seen)) { agent, reply in
            agent.restoreCleanupRun("run_1", reply: reply)
        }
        guard case .value = restored else {
            Issue.record("expected a result, got \(restored)")
            return
        }
        let missing: CleanupDeskReply<WriteResult> = try await callDesk(desk(seen: seen)) { agent, reply in
            agent.restoreCleanupRun("run_2", reply: reply)
        }
        guard case .failure(.notFound(let id)) = missing else {
            Issue.record("expected notFound, got \(missing)")
            return
        }
        #expect(id == "run_2")
        #expect(seen.all == ["restore run_1", "restore run_2"])
    }

    @Test func callsBeforeTheDeskIsServedFail() async throws {
        let reply: CleanupDeskReply<WriteResult> = try await callDesk(nil) { agent, reply in
            agent.restoreCleanupRun("run_1", reply: reply)
        }
        guard case .failure(.internalError) = reply else {
            Issue.record("expected internalError, got \(reply)")
            return
        }
    }
}
