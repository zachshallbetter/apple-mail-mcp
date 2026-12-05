import Foundation
import MailModel
import Testing

@testable import MailScripting

@Suite struct RunnerTests {
    @Test func callsAreSerialAndInOrder() async throws {
        let order = OrderLog()
        let executor = RecordingScriptExecutor { call in
            await order.append("start \(call.parameters[0].stringValue ?? "")")
            try? await Task.sleep(for: .milliseconds(20))
            await order.append("end \(call.parameters[0].stringValue ?? "")")
            return .list([.string("ok")])
        }
        let runner = MailScriptRunner(executor: executor)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<5 {
                group.addTask {
                    _ = try await runner.call(.readMessage, [.string("\(index)")])
                }
                // Stagger submission so arrival order is the index order.
                try await Task.sleep(for: .milliseconds(5))
            }
            try await group.waitForAll()
        }
        #expect(executor.maxConcurrentCalls == 1)
        let log = await order.entries
        #expect(log.count == 10)
        for index in 0..<5 {
            #expect(log[index * 2] == "start \(index)" && log[index * 2 + 1] == "end \(index)")
        }
    }

    @Test func queueIsBounded() async throws {
        let gate = Gate()
        let executor = RecordingScriptExecutor { _ in
            await gate.wait()
            return .list([.string("ok")])
        }
        let runner = MailScriptRunner(executor: executor, maxQueueDepth: 2)
        let first = Task { try await runner.call(.readMessage, []) }
        try await waitUntil { await runner.pendingCount == 1 }
        let second = Task { try await runner.call(.readMessage, []) }
        try await waitUntil { await runner.pendingCount == 2 }
        await #expect(throws: MailServiceError.sourceBusy) { try await runner.call(.readMessage, []) }
        await gate.open()
        _ = try await first.value
        _ = try await second.value
        #expect(await runner.pendingCount == 0)
        #expect(executor.calls.count == 2)
    }

    @Test func perCallTimeoutSurfacesTimeout() async throws {
        let executor = RecordingScriptExecutor { _ in
            try? await Task.sleep(for: .seconds(30))
            return .list([.string("ok")])
        }
        let runner = MailScriptRunner(executor: executor, defaultTimeout: .seconds(30), grace: .milliseconds(50))
        let started = ContinuousClock.now
        await #expect(throws: MailServiceError.timeout) {
            try await runner.call(.readMessage, [], timeout: .milliseconds(100))
        }
        // The executor sleeps 30 s; returning well before that shows the deadline, not the executor, ended the call.
        #expect(ContinuousClock.now - started < .seconds(20))
        // The timeout handed to the script is whole seconds, at least 1.
        #expect(executor.calls.first?.timeoutSeconds == 1)
        // The gate is free again for the next call.
        #expect(await runner.pendingCount == 0)
    }

    @Test func defaultTimeoutIsThirtySecondsOnTheScript() async throws {
        let (bridge, executor) = makeBridge { _ in .list([.string("not_found")]) }
        _ = try? await bridge.readMessage(sampleRef)
        #expect(executor.calls.first?.timeoutSeconds == 30)
    }

    @Test func cancellingARunningCallReturnsCancelled() async throws {
        let executor = RecordingScriptExecutor { _ in
            try? await Task.sleep(for: .seconds(30))
            return .list([.string("ok")])
        }
        let runner = MailScriptRunner(executor: executor)
        let task = Task { try await runner.call(.readMessage, []) }
        try await waitUntil { executor.calls.count == 1 }
        task.cancel()
        await #expect(throws: MailServiceError.cancelled) { try await task.value }
        #expect(await runner.pendingCount == 0)
    }

    @Test func cancellingAWaitingCallRemovesItFromTheQueue() async throws {
        let gate = Gate()
        let executor = RecordingScriptExecutor { _ in
            await gate.wait()
            return .list([.string("ok")])
        }
        let runner = MailScriptRunner(executor: executor)
        let first = Task { try await runner.call(.readMessage, [.string("first")]) }
        try await waitUntil { await runner.pendingCount == 1 }
        let second = Task { try await runner.call(.readMessage, [.string("second")]) }
        try await waitUntil { await runner.pendingCount == 2 }
        second.cancel()
        await #expect(throws: MailServiceError.cancelled) { try await second.value }
        #expect(await runner.pendingCount == 1)
        await gate.open()
        _ = try await first.value
        #expect(executor.calls.map { $0.parameters[0] } == [.string("first")])
    }

    @Test func alreadyCancelledCallNeverReachesTheExecutor() async {
        let (bridge, executor) = makeBridge()
        let task = Task { () -> MailServiceError? in
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(MailServiceError) {
                _ = try await bridge.moveMessage(sampleRef, to: archiveMailbox)
                return nil
            } catch {
                return error
            }
        }
        #expect(await task.value == .cancelled)
        #expect(executor.calls.isEmpty)
    }

    @Test func appleEventErrorsMapToTypedErrors() async {
        let cases: [(Int, MailServiceError)] = [
            (-1743, .permissionMissing(.automationMail)),
            (-600, .mailUnavailable(reason: "Mail is not running or not reachable (error -600)")),
            (-609, .mailUnavailable(reason: "Mail is not running or not reachable (error -609)")),
            (-1712, .timeout),
            (-1728, .mailUnavailable(reason: "Mail scripting error -1728: can't get it")),
        ]
        for (code, expected) in cases {
            let executor = RecordingScriptExecutor { _ throws(ScriptExecutionError) in
                throw .appleEvent(code: code, message: "can't get it")
            }
            let runner = MailScriptRunner(executor: executor)
            do throws(MailServiceError) {
                _ = try await runner.call(.readMessage, [])
                Issue.record("no error for \(code)")
            } catch { #expect(error == expected, "code \(code)") }
        }
    }

    @Test func otherExecutionErrorsMap() {
        #expect(ScriptErrorMapping.map(.timeout) == .timeout)
        #expect(ScriptErrorMapping.map(.cancelled) == .cancelled)
        guard case .internalError = ScriptErrorMapping.map(.compile(message: "x")) else {
            Issue.record("compile must be internalError")
            return
        }
        guard case .internalError = ScriptErrorMapping.map(.unsupportedResult("x")) else {
            Issue.record("unsupportedResult must be internalError")
            return
        }
        guard case .invalidArgument = ScriptErrorMapping.map(.invalidParameter("x")) else {
            Issue.record("invalidParameter must be invalidArgument")
            return
        }
    }

    @Test func longAppleErrorMessagesAreTruncated() {
        let long = String(repeating: "x", count: 5000)
        guard case .mailUnavailable(let reason) = ScriptErrorMapping.map(.appleEvent(code: 1, message: long)) else {
            Issue.record("wrong mapping")
            return
        }
        #expect(reason.count < 300)
    }
}

actor OrderLog {
    private(set) var entries: [String] = []
    func append(_ entry: String) { entries.append(entry) }
}

actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

func waitUntil(timeout: Duration = .seconds(30), _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while await !condition() {
        if ContinuousClock.now > deadline { throw MailServiceError.timeout }
        try await Task.sleep(for: .milliseconds(5))
    }
}
