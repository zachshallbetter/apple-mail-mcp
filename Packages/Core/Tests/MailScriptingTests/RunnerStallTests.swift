import Foundation
import MailModel
import Synchronization
import Testing

@testable import MailScripting

/// Thread-safe counter that escaping closures can share.
private final class Counter: Sendable {
    private let value = Mutex(0)
    func increment() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}

/// Blocks a thread of its own (not the cooperative pool) until `release()`, like `NSAppleScript` waiting on Mail. Calls
/// run one at a time on its serial queue. Tests assert on what happened while it was blocked, not on elapsed time,
/// which depends on how busy the cooperative pool is. `ceiling` only keeps a broken test from blocking forever.
private final class BlockingExecutor: ScriptExecutor, Sendable {
    private let ceiling: Double
    private let queue = DispatchQueue(label: "test.blocking-executor")
    private let gate = DispatchSemaphore(value: 0)
    private let entered = Counter()
    private let started = Counter()
    private let finished = Counter()

    init(ceiling: Double = 30) { self.ceiling = ceiling }

    var enteredCount: Int { entered.count }
    var startedCount: Int { started.count }
    var finishedCount: Int { finished.count }

    /// Lets every blocked and later call answer.
    func release() { gate.signal() }

    func execute(_ call: ScriptCall) async throws(ScriptExecutionError) -> ScriptValue {
        entered.increment()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [ceiling, gate, started, finished] in
                started.increment()
                _ = gate.wait(timeout: .now() + ceiling)
                gate.signal()
                finished.increment()
                continuation.resume()
            }
        }
        return .list([.string("ok")])
    }
}

/// Never answers at all.
private struct SilentExecutor: ScriptExecutor {
    func execute(_ call: ScriptCall) async throws(ScriptExecutionError) -> ScriptValue {
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
        return .null
    }
}

// The S5 live run froze while a script was stuck (docs/spikes/s5-live-mail-writes.md, defect B). The deadline must
// not depend on the executor answering or on the executor's thread being free.
@Suite struct RunnerStallTests {
    @Test(.timeLimit(.minutes(1)))
    func deadlineFiresWhileTheExecutorBlocksAThread() async throws {
        let executor = BlockingExecutor()
        defer { executor.release() }
        let runner = MailScriptRunner(executor: executor, grace: .milliseconds(100))
        await #expect(throws: MailServiceError.timeout) {
            try await runner.call(.readMessage, [], timeout: .milliseconds(200))
        }
        #expect(executor.finishedCount == 0, "the call returned before the executor answered")
        #expect(await runner.pendingCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func deadlineFiresWhenTheExecutorNeverAnswers() async throws {
        let runner = MailScriptRunner(executor: SilentExecutor(), grace: .milliseconds(100))
        await #expect(throws: MailServiceError.timeout) {
            try await runner.call(.readMessage, [], timeout: .milliseconds(200))
        }
        // The gate is free: the next call is admitted and gets its own deadline.
        await #expect(throws: MailServiceError.timeout) {
            try await runner.call(.readMessage, [], timeout: .milliseconds(200))
        }
        #expect(await runner.pendingCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func otherWorkKeepsRunningDuringAStuckCall() async throws {
        let executor = BlockingExecutor()
        defer { executor.release() }
        let runner = MailScriptRunner(executor: executor, grace: .milliseconds(100))
        let ticks = Counter()
        let ticker = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
                ticks.increment()
            }
        }
        let stuck = Task { try? await runner.call(.readMessage, [], timeout: .seconds(30)) }
        try await waitUntil { executor.startedCount == 1 }
        // The executor's thread is blocked and the call is pending; other work still advances.
        try await waitUntil { ticks.count >= 10 }
        #expect(executor.finishedCount == 0)
        ticker.cancel()
        executor.release()
        _ = await stuck.value
    }

    @Test(.timeLimit(.minutes(1)))
    func callAfterATimeoutWaitsForTheExecutorThenRuns() async throws {
        let executor = BlockingExecutor()
        defer { executor.release() }
        let runner = MailScriptRunner(executor: executor, grace: .milliseconds(50))
        await #expect(throws: MailServiceError.timeout) {
            try await runner.call(.readMessage, [], timeout: .milliseconds(100))
        }
        // The abandoned call still occupies the executor's queue; the next call queues behind it and then succeeds.
        let next = Task { try await runner.call(.readMessage, [], timeout: .seconds(30)) }
        try await waitUntil { executor.enteredCount == 2 }
        #expect(executor.startedCount == 1)
        executor.release()
        let value = try await next.value
        #expect(value == .list([.string("ok")]))
        #expect(executor.startedCount == 2)
    }
}
