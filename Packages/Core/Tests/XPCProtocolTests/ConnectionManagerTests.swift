import Foundation
import MailModel
import Synchronization
import Testing

@testable import XPCProtocol

/// The listener endpoint and captured connections are only used through thread-safe XPC entry points.
private struct CapturedConnection: @unchecked Sendable {
    let value: NSXPCConnection
}

private final class ConnectionSource: @unchecked Sendable {
    let endpoint: NSXPCListenerEndpoint
    let made = Mutex<[CapturedConnection]>([])
    init(_ endpoint: NSXPCListenerEndpoint) { self.endpoint = endpoint }
    func make() -> NSXPCConnection {
        let connection = NSXPCConnection(listenerEndpoint: endpoint)
        made.withLock { $0.append(CapturedConnection(value: connection)) }
        return connection
    }
}

@Suite struct ConnectionManagerTests {
    @Test func concurrentRequestsShareConnectionAndExplicitCloseIsFinal() async throws {
        let configuration = try XPCConfiguration()
        let service = FakeService()
        let harness = Harness(service: service, configuration: configuration)
        defer { harness.tearDown() }
        let source = ConnectionSource(harness.listener.endpoint)
        let client = XPCMailClient(configuration: configuration) { source.make() }
        defer { client.invalidate() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask { _ = try await client.listAccounts() }
            }
            try await group.waitForAll()
        }
        #expect(source.made.withLock { $0.count } == 1)
        #expect(service.recorded.withLock { $0.calls } == 20)
        client.invalidate()
        await #expect(throws: MailServiceError.self) { _ = try await client.listAccounts() }
        #expect(source.made.withLock { $0.count } == 1)
    }

    @Test func invalidationReplacesOnlyFutureCallsAndStaleCallbacksCannotRetireReplacement() async throws {
        let configuration = try XPCConfiguration()
        let harness = Harness(service: FakeService(), configuration: configuration)
        defer { harness.tearDown() }
        let source = ConnectionSource(harness.listener.endpoint)
        let manager = XPCConnectionManager(configuration: configuration) { source.make() }
        defer { manager.close() }
        let first = try manager.connection()
        let invalidated = try #require(first.invalidationHandler)
        first.invalidate()
        // Deterministically deliver the lifecycle event; real XPC delivery may also race with this callback.
        invalidated()
        let second = try manager.connection()
        #expect(first !== second)
        invalidated()
        #expect(try manager.connection() === second)
        #expect(source.made.withLock { $0.count } == 2)
    }

    @Test func connectionLossDoesNotReplayAnInFlightWrite() async throws {
        let configuration = try XPCConfiguration()
        let writes = FakeWriteService()
        let harness = Harness(service: FakeService(), writeService: writes, configuration: configuration)
        defer { harness.tearDown() }
        let source = ConnectionSource(harness.listener.endpoint)
        let client = XPCMailClient(configuration: configuration) { source.make() }
        defer { client.invalidate() }
        let request = Task { () -> MailServiceError? in
            do throws(MailServiceError) {
                _ = try await client.moveMessages(ids: ["hang"], toMailboxID: "mbx_archive")
                return nil
            } catch { return error }
        }
        #expect(await waitUntil { writes.started == 1 })
        let first = try #require(source.made.withLock { $0.first?.value })
        let invalidated = try #require(first.invalidationHandler)
        first.invalidate()
        invalidated()
        #expect(await request.value != nil)
        _ = try await client.listAccounts()
        #expect(writes.started == 1)
        #expect(writes.log.withLock { $0.count } == 1)
        #expect(source.made.withLock { $0.count } == 2)
    }
}
