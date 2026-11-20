import Foundation
import MailModel
import Synchronization

/// Serial gate for every Mail write (decisions 0006, 0012).
///
/// - One call runs at a time, in arrival order (the actor serializes the gate, not the awaited work, so an explicit
///   FIFO hand-off is used instead of relying on actor isolation).
/// - At most `maxQueueDepth` calls are pending (running plus waiting); more are refused with `sourceBusy`.
/// - Each call has a deadline (default 30 s). It is handed to Mail as the Apple event timeout, and enforced here
///   with `grace` on top by a timer that does not depend on the executor or its thread, so a hung executor still
///   surfaces `timeout` (RunnerStallTests). Callers must not be on the main actor, which `AppleScriptExecutor` occupies
///   during a call. A call that times out may or may not have
///   changed Mail: callers must treat `timeout` as "outcome unknown" and verify by reading back.
/// - Task cancellation removes a waiting call from the queue, or abandons a running one with `cancelled`. A running
///   Apple event cannot be recalled; the executor's own queue keeps the next call behind it.
public actor MailScriptRunner {
    public static let defaultTimeout: Duration = .seconds(30)
    public static let defaultMaxQueueDepth = 16

    private struct Waiter {
        var id: UInt64
        var continuation: CheckedContinuation<Void, any Error>
    }

    private let executor: any ScriptExecutor
    private let beforeDispatch: @Sendable (ScriptHandler) async throws(MailServiceError) -> Void
    private let maxQueueDepth: Int
    private let defaultLimit: Duration
    private let grace: Duration
    private var busy = false
    private var executing = 0
    /// Actual executor calls, including work whose caller has already timed out.
    public var hasUnsettledExecution: Bool { executing > 0 }
    private func executionFinished() { executing -= 1 }
    private var waiters: [Waiter] = []
    private var nextWaiterID: UInt64 = 0

    public init(
        executor: any ScriptExecutor, maxQueueDepth: Int = MailScriptRunner.defaultMaxQueueDepth,
        defaultTimeout: Duration = MailScriptRunner.defaultTimeout, grace: Duration = .seconds(5),
        beforeDispatch: @escaping @Sendable (ScriptHandler) async throws(MailServiceError) -> Void = { _ in }
    ) {
        self.executor = executor
        self.beforeDispatch = beforeDispatch
        self.maxQueueDepth = max(1, maxQueueDepth)
        self.defaultLimit = defaultTimeout
        self.grace = grace
    }

    /// Number of calls running or waiting.
    public var pendingCount: Int { waiters.count + (busy ? 1 : 0) }

    public func call(
        _ handler: ScriptHandler, _ parameters: [ScriptValue], timeout: Duration? = nil
    ) async throws(MailServiceError) -> ScriptValue {
        let limit = timeout ?? defaultLimit
        try await acquire()
        defer { release() }
        try await beforeDispatch(handler)
        if Task.isCancelled { throw .cancelled }
        let components = limit.components
        let seconds = max(1, Int(components.seconds) + (components.attoseconds > 0 ? 1 : 0))
        let scriptCall = ScriptCall(handler: handler, parameters: parameters, timeoutSeconds: seconds)
        executing += 1
        let outcome = await Self.race(executor, scriptCall, limit: limit + grace) {
            await self.executionFinished()
        }
        switch outcome {
        case .success(let value): return value
        case .failure(let error): throw ScriptErrorMapping.map(error)
        }
    }

    // MARK: Gate

    private func acquire() async throws(MailServiceError) {
        if Task.isCancelled { throw .cancelled }
        if !busy {
            busy = true
            return
        }
        if pendingCount >= maxQueueDepth { throw .sourceBusy }
        let id = nextWaiterID
        nextWaiterID += 1
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    // Registration and this check run in one actor-isolated step, so a cancellation either
                    // is seen here or finds the waiter registered.
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        waiters.append(Waiter(id: id, continuation: continuation))
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        } catch {
            throw .cancelled
        }
    }

    private func cancelWaiter(_ id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            // Ownership passes to the next waiter; `busy` stays true.
            waiters.removeFirst().continuation.resume()
        }
    }

    // MARK: Deadline and cancellation

    private static func race(
        _ executor: any ScriptExecutor, _ call: ScriptCall, limit: Duration,
        finished: @escaping @Sendable () async -> Void
    ) async -> Result<ScriptValue, ScriptExecutionError> {
        let slot = ResultSlot()
        return await withTaskCancellationHandler {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Result<ScriptValue, ScriptExecutionError>, Never>) in
                slot.install(continuation)
                let work = Task {
                    do throws(ScriptExecutionError) {
                        slot.finish(.success(try await executor.execute(call)))
                    } catch {
                        slot.finish(.failure(error))
                    }
                    await finished()
                }
                let timer = Task {
                    try? await Task.sleep(for: limit)
                    slot.finish(.failure(.timeout))
                }
                slot.setTasks(work: work, timer: timer)
            }
        } onCancel: {
            slot.cancel()
        }
    }
}

/// First-result-wins hand-off between the executor task, the deadline timer and cancellation.
private final class ResultSlot: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Result<ScriptValue, ScriptExecutionError>, Never>?
        var result: Result<ScriptValue, ScriptExecutionError>?
        var work: Task<Void, Never>?
        var timer: Task<Void, Never>?
    }

    private let state = Mutex(State())

    func install(_ continuation: CheckedContinuation<Result<ScriptValue, ScriptExecutionError>, Never>) {
        let ready = state.withLock { s -> Result<ScriptValue, ScriptExecutionError>? in
            if let result = s.result { return result }
            s.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(returning: ready) }
    }

    func setTasks(work: Task<Void, Never>, timer: Task<Void, Never>) {
        let finished = state.withLock { s -> Bool in
            s.work = work
            s.timer = timer
            return s.result != nil
        }
        if finished { timer.cancel() }
    }

    func finish(_ result: Result<ScriptValue, ScriptExecutionError>) {
        let (continuation, timer) = state.withLock {
            s -> (CheckedContinuation<Result<ScriptValue, ScriptExecutionError>, Never>?, Task<Void, Never>?) in
            guard s.result == nil else { return (nil, nil) }
            s.result = result
            let taken = s.continuation
            s.continuation = nil
            return (taken, s.timer)
        }
        timer?.cancel()
        continuation?.resume(returning: result)
    }

    func cancel() {
        let work = state.withLock { $0.work }
        finish(.failure(.cancelled))
        work?.cancel()
    }
}
