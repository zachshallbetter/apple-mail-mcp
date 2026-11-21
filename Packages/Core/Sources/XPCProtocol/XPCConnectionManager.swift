import Foundation
import MailModel
import Synchronization

/// Owns one connection generation. Replacement is lazy: only a new caller may reconnect, never a failed request.
/// launchd remains the process manager; every replacement retains the configured service and peer requirement.
final class XPCConnectionManager: Sendable {
    private struct State {
        var connection: NSXPCConnection?
        var generation = UUID()
        var closed = false
    }

    private let state = Mutex(State())
    private let configuration: XPCConfiguration
    private let factory: @Sendable () -> NSXPCConnection

    init(configuration: XPCConfiguration, factory: @escaping @Sendable () -> NSXPCConnection) {
        self.configuration = configuration
        self.factory = factory
    }

    func connection() throws(MailServiceError) -> NSXPCConnection {
        try state.withLock { state throws(MailServiceError) in
            guard !state.closed else { throw .internalError(reason: "xpc client closed") }
            if let connection = state.connection { return connection }
            let connection = factory()
            let generation = UUID()
            connection.remoteObjectInterface = MailXPCInterface.make()
            configuration.applyPeerRequirement(to: connection)
            connection.invalidationHandler = { [weak self] in self?.retire(generation) }
            // An interruption can reconnect on the existing NSXPCConnection. Permanent invalidation cannot.
            state.generation = generation
            state.connection = connection
            connection.resume()
            return connection
        }
    }

    private func retire(_ generation: UUID) {
        state.withLock { state in
            if state.generation == generation { state.connection = nil }
        }
    }

    func close() {
        let connection = state.withLock { state in
            state.closed = true
            let connection = state.connection
            state.connection = nil
            return connection
        }
        connection?.invalidate()
    }

    deinit { close() }
}
