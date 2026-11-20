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

/// Blocks a thread of its own (not the cooperative pool) for `seconds` before answering, like `NSAppleScript` waiting
/// on Mail. Calls run one at a time on its serial queue.
private final class BlockingExecutor: ScriptExecutor, Sendable {
    let seconds: Double
    private let queue = DispatchQueue(label: "test.blocking-executor")
    private let started = Counter()

    init(seconds: Double) { self.seconds = seconds }

    var startedCount: Int { started.count }

    func execute(_ call: ScriptCall) async throws(ScriptExecutionError) -> ScriptValue {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [seconds, started] in
                started.increment()
                Thread.sleep(forTimeInterval: seconds)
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
    @Test func deadlineFiresWhileTheExecutorBlocksAThread() async throws {
        let executor = BlockingExecutor(seconds: 3)
        let runner = MailScriptRunner(executor: executor, grace: .milliseconds(100))
        let started = ContinuousClock.now
        await #expect(throws: MailServiceError.timeout) {
            try await runner.call(.readMessage, [], timeout: .milliseconds(200))
        }
        let elapsed = ContinuousClock.now - started
        #expect(elapsed < .seconds(1), "returned after \(elapsed)")
        #expect(await runner.pendingCount == 0)
    }

    @Test func deadlineFiresWhenTheExecutorNeverAnswers() async throws {
        let runner = MailScriptRunner(executor: SilentExecutor(), grace: .milliseconds(100))
        let started = ContinuousClock.now
        await #expect(throws: MailServiceError.timeout) {
            try await runner.call(.readMessage, [], timeout: .milliseconds(200))
        }
        #expect(ContinuousClock.now - started < .seconds(1))
        // The gate is free: the next call is admitted and gets its own deadline.
        await #expect(throws: MailServiceError.timeout) {
            try await runner.call(.readMessage, [], timeout: .milliseconds(200))
        }
        #expect(await runner.pendingCount == 0)
    }

    @Test func otherWorkKeepsRunningDuringAStuckCall() async throws {
        let runner = MailScriptRunner(executor: BlockingExecutor(seconds: 2), grace: .milliseconds(100))
        let ticks = Counter()
        let ticker = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
                ticks.increment()
            }
        }
        _ = try? await runner.call(.readMessage, [], timeout: .milliseconds(500))
        ticker.cancel()
        #expect(ticks.count >= 10, "ticker advanced \(ticks.count) times")
    }

    @Test func callAfterATimeoutWaitsForTheExecutorThenRuns() async throws {
        let executor = BlockingExecutor(seconds: 0.6)
        let runner = MailScriptRunner(executor: executor, grace: .milliseconds(50))
        await #expect(throws: MailServiceError.timeout) {
            try await runner.call(.readMessage, [], timeout: .milliseconds(100))
        }
        // The abandoned call still occupies the executor's queue; the next call queues behind it and then succeeds.
        let value = try await runner.call(.readMessage, [], timeout: .seconds(3))
        #expect(value == .list([.string("ok")]))
        #expect(executor.startedCount == 2)
    }
}
