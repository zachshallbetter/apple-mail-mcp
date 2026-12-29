import Foundation
import GRDB
import MailModel
import Testing

@testable import MailIndex

@Suite struct OrganizeJournalStoreTests {
    func withStore(_ body: (TimedActionStore, String) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("actions.sqlite").path
        try await body(TimedActionStore(path: path), path)
    }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func request(_ key: String = UUID().uuidString, id: String = "msg_one") -> OrganizeRequest {
        OrganizeRequest(key: key, action: .archive, ids: [id])
    }
    func items(_ id: String = "msg_one") -> [OrganizeItemReceipt] {
        [
            OrganizeItemReceipt(
                ordinal: 0, messageID: id, accountID: "acc_one", sourceID: "mbx_inbox",
                destinationID: "mbx_archive", destinationAccountID: "acc_one")
        ]
    }

    @Test func restartPreservesIntentReceiptsAndNeverReclaimsAnUncertainDispatch() async throws {
        try await withStore { store, path in
            let req = request()
            let prepared = try await store.organizePrepare(scope: "caller", request: req, items: items(), now: now)
            #expect(try await store.organizeClaim(id: prepared.operationID, ordinal: 0, now: now))
            let reopened = try TimedActionStore(path: path)
            try await reopened.organizeRecover(now: now)
            let receipt = try #require(try await reopened.organizeLookup(scope: "caller", key: req.key))
            #expect(receipt.items[0].state == .uncertain)
            #expect(receipt.items[0].reason == .recovered)
            #expect(!(try await reopened.organizeClaim(id: prepared.operationID, ordinal: 0, now: now)))
            #expect(try await reopened.organizeHasHolds())
            await #expect(throws: MailServiceError.sourceBusy) {
                try await reopened.organizePrepare(
                    scope: "other", request: request(id: "msg_other"), items: items("msg_other"), now: now)
            }
        }
    }

    @Test func restartAlsoPreservesLateEventRiskOfAnAlreadySavedTimeout() async throws {
        try await withStore { store, path in
            let req = request()
            let prepared = try await store.organizePrepare(scope: "caller", request: req, items: items(), now: now)
            #expect(try await store.organizeClaim(id: prepared.operationID, ordinal: 0, now: now))
            try await store.organizeSettle(
                id: prepared.operationID, ordinal: 0, state: .uncertain, reason: .timeout, now: now)
            let reopened = try TimedActionStore(path: path)
            try await reopened.organizeRecover(now: now)
            let receipt = try #require(try await reopened.organizeLookup(scope: "caller", key: req.key))
            #expect(receipt.items[0].reason == .recovered)
            await #expect(throws: MailServiceError.self) {
                try await reopened.organizeSettle(
                    id: prepared.operationID, ordinal: 0, state: .reconciled, reason: .observed,
                    sourceCount: 0, destinationCount: 1, now: now)
            }
            #expect(try await reopened.organizeHasHolds())
        }
    }

    @Test func identicalRetryIsStableButPayloadAndCallerAreBound() async throws {
        try await withStore { store, _ in
            let req = request()
            let first = try await store.organizePrepare(scope: "caller", request: req, items: items(), now: now)
            let retry = try await store.organizePrepare(scope: "caller", request: req, items: items(), now: now)
            #expect(first == retry)
            #expect(try await store.organizeLookup(scope: "foreign", key: req.key) == nil)
            var changed = req
            changed.action = .trash
            await #expect(throws: MailServiceError.self) {
                try await store.organizeLookup(scope: "caller", key: req.key, request: changed)
            }
        }
    }

    @Test func competingDatabaseConnectionsClaimOnlyOnce() async throws {
        try await withStore { store, path in
            let peer = try TimedActionStore(path: path)
            let first = try await store.organizePrepare(scope: "caller", request: request(), items: items(), now: now)
            async let one = store.organizeClaim(id: first.operationID, ordinal: 0, now: now)
            async let two = peer.organizeClaim(id: first.operationID, ordinal: 0, now: now)
            let results = try await [one, two]
            #expect(results.filter { $0 }.count == 1)
        }
    }

    @Test func retentionKeepsTombstonesAndUnresolvedHolds() async throws {
        try await withStore { store, path in
            let req = request()
            let first = try await store.organizePrepare(scope: "caller", request: req, items: items(), now: now)
            #expect(try await store.organizeClaim(id: first.operationID, ordinal: 0, now: now))
            try await store.organizeSettle(
                id: first.operationID, ordinal: 0, state: .verified, reason: nil,
                sourceCount: 0, destinationCount: 1, now: now)
            let unresolvedReq = request(id: "msg_two")
            let unresolved = try await store.organizePrepare(
                scope: "caller", request: unresolvedReq, items: items("msg_two"), now: now)
            #expect(try await store.organizeClaim(id: unresolved.operationID, ordinal: 0, now: now))
            let reopened = try TimedActionStore(path: path)
            let later = now.addingTimeInterval(100 * 86_400)
            try await reopened.organizeRecover(now: later)
            let expired = try #require(try await reopened.organizeLookup(scope: "caller", key: req.key))
            #expect(expired.expired && expired.items.isEmpty)
            #expect(expired.accountIDs == ["acc_one"])
            let retry = try await reopened.organizePrepare(scope: "caller", request: req, items: items(), now: later)
            #expect(retry.expired && retry.operationID == first.operationID)
            #expect(
                try await reopened.organizeLookup(scope: "caller", key: unresolvedReq.key)?.items.first?.state
                    == .uncertain)
        }
    }

    @Test func capacityFailsClosedWithoutEvictingKeys() async throws {
        try await withStore { store, _ in
            let req = request()
            let first = try await store.organizePrepare(scope: "caller", request: req, items: items(), now: now)
            try await store.organizeSettle(id: first.operationID, ordinal: 0, state: .unchanged, reason: nil, now: now)
            await #expect(throws: MailServiceError.sourceBusy) {
                try await store.organizePrepare(
                    scope: "caller", request: request(id: "msg_two"), items: items("msg_two"), now: now, keyLimit: 1)
            }
            #expect(try await store.organizeLookup(scope: "caller", key: req.key)?.operationID == first.operationID)
        }
    }

    @Test func failedReceiptTransactionLeavesDurableDispatchIntent() async throws {
        try await withStore { store, path in
            let first = try await store.organizePrepare(scope: "caller", request: request(), items: items(), now: now)
            #expect(try await store.organizeClaim(id: first.operationID, ordinal: 0, now: now))
            try await store.queue.write { db in
                try db.execute(
                    sql:
                        "CREATE TRIGGER fail_receipt BEFORE UPDATE ON organize_items WHEN NEW.state = 'verified' BEGIN SELECT RAISE(ABORT,'injected disk failure'); END;"
                )
            }
            await #expect(throws: MailServiceError.self) {
                try await store.organizeSettle(
                    id: first.operationID, ordinal: 0, state: .verified, reason: nil, now: now)
            }
            let peer = try TimedActionStore(path: path)
            try await peer.organizeRecover(now: now)
            #expect(try await peer.organizeHasHolds())
            #expect(!(try await peer.organizeClaim(id: first.operationID, ordinal: 0, now: now)))
        }
    }

    @Test func futureSchemaAndHostileKeysFailClosed() async throws {
        try await withStore { store, path in
            await #expect(throws: MailServiceError.self) {
                try await store.organizeLookup(scope: "caller", key: "private@example.com")
            }
            try await store.queue.write { db in
                try db.execute(sql: "UPDATE organize_journal_meta SET format_version=99")
            }
            #expect(throws: MailServiceError.schemaUnsupported(fingerprint: "organize-journal")) {
                try TimedActionStore(path: path)
            }
        }
    }

    @Test func stateMachineRejectsReplayAndWeakReconciliationEvidence() async throws {
        try await withStore { store, _ in
            let first = try await store.organizePrepare(scope: "caller", request: request(), items: items(), now: now)
            await #expect(throws: MailServiceError.self) {
                try await store.organizeSettle(
                    id: first.operationID, ordinal: 0, state: .verified, reason: nil, now: now)
            }
            #expect(try await store.organizeClaim(id: first.operationID, ordinal: 0, now: now))
            try await store.organizeSettle(
                id: first.operationID, ordinal: 0, state: .uncertain, reason: .timeout, now: now)
            await #expect(throws: MailServiceError.self) {
                try await store.organizeSettle(
                    id: first.operationID, ordinal: 0, state: .reconciled, reason: .observed,
                    sourceCount: 1, destinationCount: 1, now: now)
            }
            #expect(!(try await store.organizeClaim(id: first.operationID, ordinal: 0, now: now)))
        }
    }
}

extension OrganizeJournalStoreTests {
    @Test func additiveMigrationPreservesExistingTimedActionsAndUsesFullSync() async throws {
        try await withStore { store, path in
            try await store.queue.write { db in
                try db.execute(sql: "INSERT INTO templates VALUES ('synthetic','Fixture subject','Fixture body',0)")
                // Build a v3 fixture by removing only the new schema and its migration marker.
                try db.execute(
                    sql:
                        "DROP TABLE organize_cleanup_links; ALTER TABLE cleanups DROP COLUMN last_run_id; DROP TABLE organize_events; DROP TABLE organize_items; DROP TABLE organize_operations; DROP TABLE organize_tombstones; DROP TABLE organize_journal_meta;"
                )
                try db.execute(
                    sql:
                        "DELETE FROM grdb_migrations WHERE identifier IN ('v4-organize-journal','v5-organize-recovery-workflows')"
                )
            }
            let upgraded = try TimedActionStore(path: path)
            let preserved = try await upgraded.queue.read { db in
                try String.fetchOne(db, sql: "SELECT body FROM templates WHERE name='synthetic'")
            }
            #expect(preserved == "Fixture body")
            #expect(try await upgraded.queue.read { db in try Int.fetchOne(db, sql: "PRAGMA synchronous") } == 2)
            #expect(try await upgraded.organizeCheckpoint().hasSuffix(":0"))
        }
    }

    @Test func preparationFailureIsAtomicAndStoresNoRawKeyOrContent() async throws {
        try await withStore { store, _ in
            let key = UUID().uuidString
            let req = request(key)
            try await store.queue.write { db in
                try db.execute(
                    sql:
                        "CREATE TRIGGER fail_item BEFORE INSERT ON organize_items BEGIN SELECT RAISE(ABORT,'injected failure'); END"
                )
            }
            await #expect(throws: MailServiceError.self) {
                try await store.organizePrepare(scope: "private-caller-label", request: req, items: items(), now: now)
            }
            #expect(try await store.organizeLookup(scope: "private-caller-label", key: key) == nil)
            try await store.queue.write { db in try db.execute(sql: "DROP TRIGGER fail_item") }
            _ = try await store.organizePrepare(scope: "private-caller-label", request: req, items: items(), now: now)
            let stored = try await store.queue.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM organize_operations").map(String.init(describing:)).joined()
            }
            #expect(!stored.contains(key) && !stored.contains("private-caller-label"))
            let fields = try await store.queue.read { db in try db.columns(in: "organize_items").map(\.name) }
            #expect(!fields.contains("subject") && !fields.contains("body") && !fields.contains("headers"))
        }
    }

    @Test func cancellationCannotRecallClaimedItemOrLoseItsHold() async throws {
        try await withStore { store, _ in
            var req = request()
            req.ids.append("msg_two")
            var planned = items()
            var second = items("msg_two")[0]
            second.ordinal = 1
            planned.append(second)
            let receipt = try await store.organizePrepare(scope: "caller", request: req, items: planned, now: now)
            #expect(try await store.organizeClaim(id: receipt.operationID, ordinal: 0, now: now))
            try await store.organizeCancelPrepared(id: receipt.operationID, now: now)
            let result = try #require(try await store.organizeLookup(scope: "caller", key: req.key))
            #expect(result.items.map(\.state) == [.dispatching, .rejected])
            #expect(try await store.organizeHasHolds())
        }
    }

    @Test func reconciliationFloodIsBoundedAndFileReplacementRefusesWrites() async throws {
        try await withStore { store, path in
            let req = request()
            let receipt = try await store.organizePrepare(scope: "caller", request: req, items: items(), now: now)
            #expect(try await store.organizeClaim(id: receipt.operationID, ordinal: 0, now: now))
            try await store.organizeSettle(
                id: receipt.operationID, ordinal: 0, state: .uncertain, reason: .timeout, now: now)
            for _ in 0..<50 {
                try await store.organizeSettle(
                    id: receipt.operationID, ordinal: 0, state: .uncertain, reason: .observed,
                    sourceCount: 1, destinationCount: 0, now: now)
            }
            #expect(
                try await store.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM organize_events") }
                    == 8)
            try FileManager.default.moveItem(atPath: path, toPath: path + ".old")
            #expect(
                FileManager.default.createFile(atPath: path, contents: Data(), attributes: [.posixPermissions: 0o600]))
            await #expect(throws: MailServiceError.self) { try await store.organizeRecover(now: now) }
        }
    }

    @Test func openingRefusesLooseLinkedOrSymlinkedStores() async throws {
        try await withStore { _, path in
            let files = FileManager.default
            #expect(throws: Never.self) { try TimedActionStore(path: path) }
            try files.setAttributes([.posixPermissions: 0o640], ofItemAtPath: path)
            #expect(throws: MailServiceError.policyDenied(reason: "unsafe actions store")) {
                try TimedActionStore(path: path)
            }
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            try files.linkItem(atPath: path, toPath: path + ".hard")
            #expect(throws: MailServiceError.policyDenied(reason: "unsafe actions store")) {
                try TimedActionStore(path: path)
            }
            try files.removeItem(atPath: path + ".hard")
            try files.createSymbolicLink(atPath: path + ".soft", withDestinationPath: path)
            #expect(throws: MailServiceError.internalError(reason: "cannot open actions store")) {
                try TimedActionStore(path: path + ".soft")
            }
        }
    }
}
