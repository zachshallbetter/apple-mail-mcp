import Synchronization

/// Test double for `ScriptExecutor`: records every call and answers through a closure. Never touches Mail.
public final class RecordingScriptExecutor: ScriptExecutor, Sendable {
    public typealias Responder = @Sendable (ScriptCall) async throws(ScriptExecutionError) -> ScriptValue

    private struct State {
        var calls: [ScriptCall] = []
        var active = 0
        var maxActive = 0
    }

    private let state = Mutex(State())
    private let responder: Responder

    public init(responder: @escaping Responder = { _ in .list([.string("ok")]) }) {
        self.responder = responder
    }

    public var calls: [ScriptCall] { state.withLock { $0.calls } }

    /// Highest number of calls that were executing at the same time. A serial runner keeps this at 1.
    public var maxConcurrentCalls: Int { state.withLock { $0.maxActive } }

    public func execute(_ call: ScriptCall) async throws(ScriptExecutionError) -> ScriptValue {
        state.withLock {
            $0.calls.append(call)
            $0.active += 1
            $0.maxActive = max($0.maxActive, $0.active)
        }
        defer { state.withLock { $0.active -= 1 } }
        return try await responder(call)
    }
}
