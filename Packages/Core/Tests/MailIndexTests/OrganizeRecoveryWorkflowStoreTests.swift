import Foundation
import GRDB
import MailModel
import Testing

@testable import MailIndex

@Suite struct OrganizeRecoveryWorkflowStoreTests {
    let fixture = OrganizeJournalStoreTests()
    let oldBoot = "10000000-0000-0000-0000-000000000001"
    let newBoot = "20000000-0000-0000-0000-000000000002"

    @Test func sameBootOrMissingEvidenceCannotClearRecoveredHoldButLaterBootCan() async throws {
        try await fixture.withStore { store, path in
            let req = fixture.request()
            let r = try await store.organizePrepare(
                scope: "caller", request: req, items: fixture.items(), now: fixture.now)
            #expect(
                try await store.organizeClaim(id: r.operationID, ordinal: 0, now: fixture.now, bootSession: oldBoot))
            let restarted = try TimedActionStore(path: path)
            try await restarted.organizeRecover(now: fixture.now)
            for boot in [oldBoot, "invalid"] {
                await #expect(throws: MailServiceError.self) {
                    try await restarted.organizeSettle(
                        id: r.operationID, ordinal: 0, state: .reconciled, reason: .observed,
                        sourceCount: 0, destinationCount: 1, now: fixture.now, reconciliationBoot: boot)
                }
            }
            await #expect(throws: MailServiceError.self) {
                try await restarted.organizeSettle(
                    id: r.operationID, ordinal: 0, state: .reconciled, reason: .observed,
                    sourceCount: 1, destinationCount: 1, now: fixture.now, reconciliationBoot: newBoot)
            }
            #expect(try await restarted.organizeHasHolds())
            #expect(try await restarted.organizePending(scope: "other").isEmpty)
            #expect(try await restarted.organizePending(scope: "caller").count == 1)
            #expect(
                try await restarted.organizeLookup(scope: "caller", key: r.operationID, allowOperationID: true)?
                    .operationID == r.operationID)
            #expect(
                try await restarted.organizeLookup(scope: "other", key: r.operationID, allowOperationID: true) == nil)
            try await restarted.organizeSettle(
                id: r.operationID, ordinal: 0, state: .reconciled, reason: .observed,
                sourceCount: 0, destinationCount: 1, now: fixture.now, reconciliationBoot: newBoot)
            #expect(!(try await restarted.organizeHasHolds()))
            #expect(
                !(try await restarted.organizeClaim(
                    id: r.operationID, ordinal: 0, now: fixture.now, bootSession: newBoot)))
        }
    }

    @Test func cleanupProjectionAndReceiptAreOneTransactionAcrossFailureAndRestart() async throws {
        try await fixture.withStore { store, path in
            try await store.queue.write { db in
                try db.execute(sql: "INSERT INTO cleanup_runs VALUES ('run_test','cln_test','Synthetic',1800000000,0)")
            }
            let req = fixture.request()
            let r = try await store.organizePrepare(
                scope: "caller", request: req, items: fixture.items(), now: fixture.now, cleanupRunID: "run_test")
            #expect(
                try await store.organizeClaim(id: r.operationID, ordinal: 0, now: fixture.now, bootSession: oldBoot))
            try await store.queue.write { db in
                try db.execute(
                    sql:
                        "CREATE TRIGGER fail_projection BEFORE INSERT ON cleanup_moves BEGIN SELECT RAISE(ABORT,'synthetic disk failure'); END"
                )
            }
            await #expect(throws: MailServiceError.self) {
                try await store.organizeSettle(
                    id: r.operationID, ordinal: 0, state: .verified, reason: nil,
                    sourceCount: 0, destinationCount: 1, now: fixture.now)
            }
            #expect(try await store.organizeLookup(scope: "caller", key: req.key)?.items.first?.state == .dispatching)
            #expect(try await store.cleanupMoves(since: .distantPast).isEmpty)
            try await store.queue.write { db in try db.execute(sql: "DROP TRIGGER fail_projection") }
            let restarted = try TimedActionStore(path: path)
            try await restarted.organizeRecover(now: fixture.now)
            try await restarted.organizeSettle(
                id: r.operationID, ordinal: 0, state: .reconciled, reason: .observed,
                sourceCount: 0, destinationCount: 1, now: fixture.now, reconciliationBoot: newBoot)
            let moves = try await restarted.cleanupMoves(since: .distantPast)
            #expect(moves.count == 1 && moves[0].messageID == "msg_one" && !moves[0].restored)
            #expect(
                try await restarted.queue.read { db in
                    try Int.fetchOne(db, sql: "SELECT moved FROM cleanup_runs WHERE id='run_test'")
                } == 1)
        }
    }

    @Test func v4UpgradeDoesNotInventBootEvidenceForAnExistingIntent() async throws {
        try await fixture.withStore { store, path in
            let req = fixture.request()
            let r = try await store.organizePrepare(
                scope: "caller", request: req, items: fixture.items(), now: fixture.now)
            #expect(try await store.organizeClaim(id: r.operationID, ordinal: 0, now: fixture.now))
            try await store.queue.write { db in
                try db.execute(
                    sql:
                        "DROP TABLE organize_cleanup_links; ALTER TABLE cleanups DROP COLUMN last_run_id; ALTER TABLE organize_items DROP COLUMN dispatch_boot; DELETE FROM grdb_migrations WHERE identifier='v5-organize-recovery-workflows'"
                )
            }
            let upgraded = try TimedActionStore(path: path)
            try await upgraded.organizeRecover(now: fixture.now)
            #expect(
                !(try await upgraded.organizeRecoveredLifetimeEnded(id: r.operationID, ordinal: 0, bootSession: newBoot))
            )
            #expect(try await upgraded.organizeHasHolds())
        }
    }
}

extension OrganizeRecoveryWorkflowStoreTests {
    @Test func interruptedV5MigrationRollsBackWithoutLosingV4Intent() async throws {
        try await fixture.withStore { store, path in
            let req = fixture.request()
            let receipt = try await store.organizePrepare(
                scope: "caller", request: req, items: fixture.items(), now: fixture.now)
            try await store.queue.write { db in
                try db.execute(
                    sql: """
                        DROP TABLE organize_cleanup_links; ALTER TABLE cleanups DROP COLUMN last_run_id;
                        ALTER TABLE organize_items DROP COLUMN dispatch_boot;
                        DELETE FROM grdb_migrations WHERE identifier='v5-organize-recovery-workflows';
                        CREATE TABLE organize_cleanup_links(synthetic_fault INTEGER);
                        """)
            }
            #expect(throws: MailServiceError.self) { try TimedActionStore(path: path) }
            #expect(
                try await store.queue.read { db in
                    try db.columns(in: "organize_items").contains { $0.name == "dispatch_boot" }
                } == false)
            #expect(try await store.organizeLookup(scope: "caller", key: req.key)?.operationID == receipt.operationID)
            try await store.queue.write { db in try db.execute(sql: "DROP TABLE organize_cleanup_links") }
            let upgraded = try TimedActionStore(path: path)
            #expect(try await upgraded.organizeLookup(scope: "caller", key: req.key)?.items.first?.state == .prepared)
        }
    }
}

extension OrganizeRecoveryWorkflowStoreTests {
    @Test func laterBootUniqueSourceResolvesAsRejectedWithoutPermittingReplay() async throws {
        try await fixture.withStore { store, path in
            let req = fixture.request()
            let r = try await store.organizePrepare(
                scope: "caller", request: req, items: fixture.items(), now: fixture.now)
            #expect(
                try await store.organizeClaim(id: r.operationID, ordinal: 0, now: fixture.now, bootSession: oldBoot))
            let restarted = try TimedActionStore(path: path)
            try await restarted.organizeRecover(now: fixture.now)
            await #expect(throws: MailServiceError.self) {
                try await restarted.organizeSettle(
                    id: r.operationID, ordinal: 0, state: .rejected, reason: .sourceObserved,
                    sourceCount: 1, destinationCount: 0, now: fixture.now, reconciliationBoot: oldBoot)
            }
            await #expect(throws: MailServiceError.self) {
                try await restarted.organizeSettle(
                    id: r.operationID, ordinal: 0, state: .rejected, reason: .sourceObserved,
                    sourceCount: 2, destinationCount: 0, now: fixture.now, reconciliationBoot: newBoot)
            }
            try await restarted.organizeSettle(
                id: r.operationID, ordinal: 0, state: .rejected, reason: .sourceObserved,
                sourceCount: 1, destinationCount: 0, now: fixture.now, reconciliationBoot: newBoot)
            #expect(!(try await restarted.organizeHasHolds()))
            let same = try await restarted.organizePrepare(
                scope: "caller", request: req, items: fixture.items(), now: fixture.now)
            #expect(same.operationID == r.operationID && same.items.first?.reason == .sourceObserved)
            #expect(
                !(try await restarted.organizeClaim(
                    id: r.operationID, ordinal: 0, now: fixture.now, bootSession: newBoot)))
        }
    }
}

extension OrganizeRecoveryWorkflowStoreTests {
    @Test func lateReceiptCannotOverwriteANewerCleanupRunSummary() async throws {
        try await fixture.withStore { store, _ in
            let cleanup = Cleanup(
                id: "cln_test",
                definition: CleanupDefinition(
                    name: "Synthetic", query: "x", mailboxID: "mbx_inbox", keep: .days(1), action: .archive),
                accountID: "acc_one", state: .active, confirmedCount: 1, createdAt: fixture.now, updatedAt: fixture.now)
            try await store.saveCleanup(cleanup)
            try await store.recordCleanupRun(runID: "run_first", cleanup: cleanup, at: fixture.now, moves: [])
            let r = try await store.organizePrepare(
                scope: "caller", request: fixture.request(), items: fixture.items(), now: fixture.now,
                cleanupRunID: "run_first")
            #expect(
                try await store.organizeClaim(id: r.operationID, ordinal: 0, now: fixture.now, bootSession: oldBoot))
            // Another run's metadata can be recorded while an earlier event is outstanding. It makes no Mail call.
            try await store.recordCleanupRun(runID: "run_second", cleanup: cleanup, at: fixture.now, moves: [])
            try await store.organizeSettle(
                id: r.operationID, ordinal: 0, state: .verified, reason: nil,
                sourceCount: 0, destinationCount: 1, now: fixture.now)
            #expect(try await store.cleanups().first?.lastRunMoved == 0)
            #expect(
                try await store.queue.read { db in
                    try Int.fetchOne(db, sql: "SELECT moved FROM cleanup_runs WHERE id='run_first'")
                } == 1)
            #expect(
                try await store.queue.read { db in
                    try String.fetchOne(db, sql: "SELECT last_run_id FROM cleanups WHERE id='cln_test'")
                } == "run_second")
        }
    }
}
