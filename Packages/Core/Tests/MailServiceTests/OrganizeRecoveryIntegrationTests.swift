import Foundation
import MailIndex
import MailModel
import MailPolicy
import MailScripting
import Synchronization
import Testing
import XPCProtocol

@testable import MailService

@Suite struct OrganizeRecoveryIntegrationTests {
    @Test func cancelledXPCReplyAndReconnectDoNotRedispatch() async throws {
        let waiting = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let h = try await Harness(
            settings: policy(),
            responder: { _ in
                await withCheckedContinuation { continuation in waiting.withLock { $0 = continuation } }
                return relocation()
            })
        defer { h.cleanup() }
        await h.service.requireJournalFixtureWrites()
        let config = try XPCConfiguration()
        let listener = NSXPCListener.anonymous()
        let delegate = XPCMailListenerDelegate(
            service: MailIndexService(store: h.store), writeService: h.service, configuration: config)
        listener.delegate = delegate
        listener.resume()
        defer {
            listener.invalidate()
            withExtendedLifetime(delegate) {}
        }
        let client = XPCMailClient(endpoint: listener.endpoint, configuration: config)
        let req = OrganizeRequest(key: UUID().uuidString, action: .archive, ids: [mid(accA, "orig1@x")])
        let call = Task { try await client.organizeMessages(req) }
        defer {
            call.cancel()
            client.invalidate()
            waiting.withLock { value in
                let taken = value
                value = nil
                return taken
            }?.resume()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while waiting.withLock({ $0 == nil }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(waiting.withLock { $0 != nil })
        call.cancel()
        _ = await call.result
        client.invalidate()
        waiting.withLock { value in
            let taken = value
            value = nil
            return taken
        }?.resume()
        let reconnect = XPCMailClient(endpoint: listener.endpoint, configuration: config)
        defer { reconnect.invalidate() }
        var receipt = try await reconnect.organizeStatus(key: req.key)
        while receipt.items.first?.state == .dispatching, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            receipt = try await reconnect.organizeStatus(key: req.key)
        }
        // XPC cancellation and the completed reply race; either persisted outcome must suppress replay.
        #expect(receipt.items.first?.state == .uncertain || receipt.items.first?.state == .verified)
        let pending = try await reconnect.pendingOrganize()
        #expect(
            pending.contains { $0.operationID == receipt.operationID } == (receipt.items.first?.state == .uncertain))
        #expect(try await reconnect.organizeStatus(key: receipt.operationID) == receipt)
        let retry = try await reconnect.organizeMessages(req)
        #expect(retry.operationID == receipt.operationID)
        #expect(h.calls(.moveMessage).count == 1)
    }

    @Test func changedAccountPolicyHidesReceiptsButReadOnlyAllowsCancellation() async throws {
        try await withHarness { h in
            await h.service.requireJournalFixtureWrites()
            await h.service.setTestOrganizeWindow(.zero)
            let request = OrganizeRequest(key: UUID().uuidString, action: .archive, ids: [mid(accA, "orig1@x")])
            _ = try await h.service.organizeMessages(request)
            func another(_ settings: PolicySettings) -> AppleMailWriteService {
                AppleMailWriteService(
                    resolver: MailResolver(store: h.store), reader: MailIndexService(store: h.store),
                    bridge: MailScriptBridge(runner: MailScriptRunner(executor: h.executor)), settings: settings,
                    audit: h.audit, registry: h.registry, timedActions: h.timedActions)
            }
            let denied = another(try policy(allowlist: ["foreign"])(h.folder))
            await #expect(throws: MailServiceError.self) { try await denied.organizeStatus(key: request.key) }
            #expect(try await denied.pendingOrganize().isEmpty)
            let readOnly = another(try policy(readOnly: true)(h.folder))
            #expect(try await readOnly.organizeStatus(key: request.key).items.first?.state == .prepared)
            await #expect(throws: MailServiceError.self) { try await readOnly.resumeOrganize(key: request.key) }
            let cancelled = try await readOnly.cancelOrganize(key: request.key)
            #expect(cancelled.items.first?.state == .rejected && cancelled.items.first?.reason == .cancelled)
            #expect(h.calls.isEmpty)
        }
    }

    @Test func staleDatabaseRevisionIsRefusedByIndependentAuditCheckpoint() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try AuditLogConfiguration(path: dir.appendingPathComponent("audit.log").path)
        let audit = AuditLog(configuration: config)
        let path = dir.appendingPathComponent("actions.sqlite").path
        let store = try TimedActionStore(
            path: path,
            organizeCheckpointObserver: { (before, after) async throws(MailServiceError) in
                do throws(PolicyError) { try await audit.advanceOrganizeCheckpoint(from: before, to: after) } catch {
                    throw error.serviceError
                }
            })
        let old = try await store.organizeCheckpoint()
        // Initial migration is committed, with no concurrent writes; capture a real pre-operation SQLite image.
        let oldImage = try Data(contentsOf: URL(fileURLWithPath: path))
        try await store.organizeRecover(now: Date())
        let request = OrganizeRequest(key: UUID().uuidString, action: .archive, ids: ["msg_one"])
        _ = try await store.organizePrepare(
            scope: "caller", request: request,
            items: [
                OrganizeItemReceipt(
                    ordinal: 0, messageID: "msg_one", accountID: "acc_one", sourceID: "mbx_inbox",
                    destinationID: "mbx_archive", destinationAccountID: "acc_one")
            ], now: Date())
        let current = try await store.organizeCheckpoint()
        #expect(old != current)
        // New process, same audit history, database checkpoint from the earlier snapshot.
        let restoredPath = dir.appendingPathComponent("restored.sqlite").path
        #expect(
            FileManager.default.createFile(
                atPath: restoredPath, contents: oldImage, attributes: [.posixPermissions: 0o600]))
        let independentLog = AuditLog(configuration: config)
        let restored = try TimedActionStore(
            path: restoredPath,
            organizeCheckpointObserver: { (before, after) async throws(MailServiceError) in
                do throws(PolicyError) {
                    try await independentLog.advanceOrganizeCheckpoint(from: before, to: after)
                } catch { throw error.serviceError }
            })
        #expect(try await restored.organizeCheckpoint() == old)
        await #expect(throws: MailServiceError.self) { try await restored.organizeRecover(now: Date()) }
        let restartedAudit = AuditLog(configuration: config)
        await #expect(throws: PolicyError.self) {
            try await restartedAudit.advanceOrganizeCheckpoint(from: old, to: old)
        }
        try await restartedAudit.advanceOrganizeCheckpoint(from: current, to: current)
    }
}
