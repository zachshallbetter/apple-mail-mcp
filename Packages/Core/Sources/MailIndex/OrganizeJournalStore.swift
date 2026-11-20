import CryptoKit
import Darwin
import Foundation
import GRDB
import MailIdentity
import MailModel

extension TimedActionStore {
    func validateOrganizeFile() throws(MailServiceError) {
        var info = stat()
        guard lstat(journalPath, &info) == 0, info.st_dev == journalDevice, info.st_ino == journalInode,
            info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == getuid(),
            info.st_mode & 0o077 == 0
        else {
            throw .policyDenied(reason: "actions store replaced or missing; recovery required")
        }
    }

    public static let organizeHistorySeconds: TimeInterval = 90 * 86_400
    public static let maxOrganizeKeys = 100_000
    public static let maxOrganizeItems = 1_000_000

    static func createOrganizeJournal(_ db: Database) throws {
        try db.execute(
            sql: """
                CREATE TABLE organize_journal_meta (
                    singleton INTEGER PRIMARY KEY CHECK(singleton=1), format_version INTEGER NOT NULL,
                    generation TEXT NOT NULL, revision INTEGER NOT NULL DEFAULT 0
                ) STRICT;
                INSERT INTO organize_journal_meta(singleton,format_version,generation) VALUES (1,1,lower(hex(randomblob(16))));
                CREATE TABLE organize_operations (
                    id TEXT PRIMARY KEY NOT NULL, scope TEXT NOT NULL, key_digest TEXT NOT NULL,
                    request_digest TEXT NOT NULL, action TEXT NOT NULL CHECK(action IN ('archive','move','trash')),
                    created REAL NOT NULL, updated REAL NOT NULL, accounts TEXT NOT NULL,
                    UNIQUE(scope,key_digest)
                ) STRICT;
                CREATE TABLE organize_items (
                    operation_id TEXT NOT NULL REFERENCES organize_operations(id) ON DELETE CASCADE,
                    ordinal INTEGER NOT NULL CHECK(ordinal >= 0), message_id TEXT NOT NULL,
                    account_id TEXT NOT NULL, source_id TEXT NOT NULL, destination_id TEXT NOT NULL,
                    destination_account_id TEXT NOT NULL,
                    state TEXT NOT NULL CHECK(state IN ('prepared','dispatching','uncertain','verified','unchanged','rejected','reconciled')),
                    attempt TEXT, reason TEXT, source_count INTEGER, destination_count INTEGER, destination_before INTEGER, observed REAL,
                    PRIMARY KEY(operation_id,ordinal), UNIQUE(operation_id,message_id)
                ) STRICT;
                CREATE INDEX organize_holds ON organize_items(state,message_id);
                CREATE TABLE organize_events (
                    sequence INTEGER PRIMARY KEY AUTOINCREMENT, operation_id TEXT NOT NULL
                        REFERENCES organize_operations(id) ON DELETE CASCADE,
                    ordinal INTEGER NOT NULL, state TEXT NOT NULL, reason TEXT, at REAL NOT NULL
                ) STRICT;
                CREATE TABLE organize_tombstones (
                    id TEXT PRIMARY KEY NOT NULL, scope TEXT NOT NULL, key_digest TEXT NOT NULL,
                    request_digest TEXT NOT NULL, action TEXT NOT NULL, created REAL NOT NULL,
                    updated REAL NOT NULL, accounts TEXT NOT NULL, UNIQUE(scope,key_digest)
                ) STRICT;
                """)
        for table in ["organize_operations", "organize_items", "organize_tombstones"] {
            for action in ["INSERT", "UPDATE", "DELETE"] {
                try db.execute(
                    sql:
                        "CREATE TRIGGER \(table)_\(action)_revision AFTER \(action) ON \(table) BEGIN UPDATE organize_journal_meta SET revision=revision+1 WHERE singleton=1; END;"
                )
            }
        }
    }

    public static func organizeKeyDigest(_ key: String) throws(MailServiceError) -> String {
        guard key.utf8.count == 36, let uuid = UUID(uuidString: key) else {
            throw .invalidArgument(field: "operation_key", reason: "must be a UUID retained across retries")
        }
        return digest(uuid.uuidString.lowercased())
    }

    public static func organizeRequestDigest(_ request: OrganizeRequest) throws(MailServiceError) -> String {
        guard (1...WriteResult.maxIDs).contains(request.ids.count), Set(request.ids).count == request.ids.count,
            request.ids.allSatisfy(validJournalID),
            request.action == .move ? request.destinationID.map(validJournalID) == true : request.destinationID == nil
        else { throw .invalidArgument(field: "request", reason: "invalid IDs or destination for organize action") }
        do {
            let bytes = try CanonicalSerializer.serialize(
                [
                    "organize-v1", request.action.rawValue,
                    request.destinationID ?? "", String(request.ids.count),
                ] + request.ids)
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        } catch { throw .internalError(reason: "organize request digest unavailable") }
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func validJournalID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128
            && value.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || [45, 46, 58, 95].contains($0)
            }
    }

    public func organizeLookup(
        scope: String, key: String, request: OrganizeRequest? = nil, allowOperationID: Bool = false
    )
        async throws(MailServiceError) -> OrganizeReceipt?
    {
        let keyHash = try Self.organizeKeyDigest(key)
        let expected = try request.map(Self.organizeRequestDigest)
        return try await mapServiceErrors {
            try self.validateOrganizeFile()
            return try await queue.read { db in
                let scoped = Self.digest(scope)
                if let found = try Self.lookup(db, scope: scoped, keyHash: keyHash, expected: expected) { return found }
                guard allowOperationID, request == nil,
                    let storedKey = try String.fetchOne(
                        db,
                        sql:
                            "SELECT key_digest FROM organize_operations WHERE scope=? AND id=? UNION ALL SELECT key_digest FROM organize_tombstones WHERE scope=? AND id=?",
                        arguments: [scoped, key.lowercased(), scoped, key.lowercased()])
                else { return nil }
                return try Self.lookup(db, scope: scoped, keyHash: storedKey, expected: nil)
            }
        }
    }

    public func organizePending(scope: String) async throws(MailServiceError) -> [OrganizeReceipt] {
        try await mapServiceErrors {
            try self.validateOrganizeFile()
            return try await self.queue.read { db in
                let scoped = Self.digest(scope)
                let keys = try String.fetchAll(
                    db,
                    sql:
                        "SELECT key_digest FROM organize_operations o WHERE scope=? AND EXISTS(SELECT 1 FROM organize_items i WHERE i.operation_id=o.id AND i.state IN ('prepared','dispatching','uncertain')) ORDER BY created LIMIT 100",
                    arguments: [scoped])
                return try keys.compactMap { try Self.lookup(db, scope: scoped, keyHash: $0, expected: nil) }
            }
        }
    }

    /// One transaction reserves every input and prevents overlap even across new keys/processes.
    public func organizePrepare(
        scope: String, request: OrganizeRequest, items: [OrganizeItemReceipt], now: Date,
        keyLimit: Int = TimedActionStore.maxOrganizeKeys,
        itemLimit: Int = TimedActionStore.maxOrganizeItems,
        cleanupRunID: String? = nil, restoringCleanup: Bool = false
    )
        async throws(MailServiceError) -> OrganizeReceipt
    {
        let keyHash = try Self.organizeKeyDigest(request.key)
        let requestHash = try Self.organizeRequestDigest(request)
        guard now.timeIntervalSince1970.isFinite, !scope.isEmpty, scope.utf8.count <= 512,
            items.count == request.ids.count,
            items.enumerated().allSatisfy({ index, item in
                item.ordinal == index && item.messageID == request.ids[index] && item.state == .prepared
                    && [item.accountID, item.sourceID, item.destinationID, item.destinationAccountID].allSatisfy(
                        Self.validJournalID)
            })
        else { throw .invalidArgument(field: "items", reason: "invalid journal preflight") }
        return try await mapServiceErrors {
            try self.validateOrganizeFile()
            return try await self.writeOrganize { db in
                let scopeHash = Self.digest(scope)
                if let found = try Self.lookup(db, scope: scopeHash, keyHash: keyHash, expected: requestHash) {
                    return found
                }
                try Self.compact(db, now: now)
                let keys =
                    try Int.fetchOne(
                        db,
                        sql:
                            "SELECT (SELECT count(*) FROM organize_operations) + (SELECT count(*) FROM organize_tombstones)"
                    ) ?? 0
                let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM organize_items") ?? 0
                guard keys < max(0, keyLimit), items.count <= max(0, itemLimit) - min(count, max(0, itemLimit)) else {
                    throw MailServiceError.sourceBusy
                }
                // Global quarantine while an event may still be outstanding. Prepared holds prevent overlap only.
                if try Bool.fetchOne(
                    db,
                    sql:
                        "SELECT EXISTS(SELECT 1 FROM organize_items WHERE state IN ('prepared','dispatching','uncertain'))"
                ) == true {
                    throw MailServiceError.sourceBusy
                }
                for item in items {
                    if try Bool.fetchOne(
                        db,
                        sql: "SELECT EXISTS(SELECT 1 FROM organize_items WHERE message_id = ? AND state = 'prepared')",
                        arguments: [item.messageID]) == true
                    {
                        throw MailServiceError.sourceBusy
                    }
                }
                let id = UUID().uuidString.lowercased()
                let accounts = Array(Set(items.flatMap { [$0.accountID, $0.destinationAccountID] })).sorted()
                let accountsJSON = String(decoding: try JSONEncoder().encode(accounts), as: UTF8.self)
                try db.execute(
                    sql:
                        "INSERT INTO organize_operations(id,scope,key_digest,request_digest,action,created,updated,accounts) VALUES (?,?,?,?,?,?,?,?)",
                    arguments: [
                        id, scopeHash, keyHash, requestHash, request.action.rawValue,
                        now.timeIntervalSince1970, now.timeIntervalSince1970, accountsJSON,
                    ])
                if let cleanupRunID {
                    guard items.count == 1,
                        try Bool.fetchOne(
                            db, sql: "SELECT EXISTS(SELECT 1 FROM cleanup_runs WHERE id=?)", arguments: [cleanupRunID])
                            == true
                    else {
                        throw MailServiceError.invalidArgument(
                            field: "cleanup_run", reason: "missing run or non-single item")
                    }
                    try db.execute(
                        sql: "INSERT INTO organize_cleanup_links(operation_id,run_id,restoring) VALUES (?,?,?)",
                        arguments: [id, cleanupRunID, restoringCleanup])
                }
                for item in items {
                    try db.execute(
                        sql: """
                            INSERT INTO organize_items(operation_id,ordinal,message_id,account_id,source_id,destination_id,
                                destination_account_id,state) VALUES (?,?,?,?,?,?,?,'prepared')
                            """,
                        arguments: [
                            id, item.ordinal, item.messageID, item.accountID, item.sourceID, item.destinationID,
                            item.destinationAccountID,
                        ])
                    try Self.event(db, id: id, ordinal: item.ordinal, state: .prepared, reason: nil, now: now)
                }
                return OrganizeReceipt(
                    operationID: id, action: request.action, createdAt: now, updatedAt: now,
                    accountIDs: accounts, items: items)
            }
        }
    }

    /// Atomic compare-and-set; prepared is the only state that can acquire a dispatch attempt.
    public func organizeClaim(id: String, ordinal: Int, now: Date, bootSession: String? = nil)
        async throws(MailServiceError) -> Bool
    {
        return try await mapServiceErrors {
            let boot = try bootSession.map(Self.bootDigest)
            try self.validateOrganizeFile()
            return try await self.writeOrganize { db in
                if try Bool.fetchOne(
                    db, sql: "SELECT EXISTS(SELECT 1 FROM organize_items WHERE state IN ('dispatching','uncertain'))")
                    == true
                {
                    return false
                }
                try db.execute(
                    sql:
                        "UPDATE organize_items SET state='dispatching', attempt=?, dispatch_boot=? WHERE operation_id=? AND ordinal=? AND state='prepared'",
                    arguments: [UUID().uuidString.lowercased(), boot, id, ordinal])
                guard db.changesCount == 1 else { return false }
                try Self.event(db, id: id, ordinal: ordinal, state: .dispatching, reason: nil, now: now)
                return true
            }
        }
    }

    /// Only legal transitions, including a terminal rejection before dispatch. Errors never erase the intent.
    public func organizeSettle(
        id: String, ordinal: Int, state: OrganizeItemState, reason: OrganizeReason?,
        sourceCount: Int? = nil, destinationCount: Int? = nil, destinationBefore: Int? = nil, now: Date,
        reconciliationBoot: String? = nil
    )
        async throws(MailServiceError)
    {
        guard now.timeIntervalSince1970.isFinite, sourceCount.map({ $0 >= 0 }) ?? true,
            destinationCount.map({ $0 >= 0 }) ?? true, destinationBefore.map({ $0 >= 0 }) ?? true
        else { throw .invalidArgument(field: "observation", reason: "invalid counts or time") }
        try await mapServiceErrors {
            try self.validateOrganizeFile()
            return try await self.writeOrganize { db in
                guard
                    let raw = try String.fetchOne(
                        db, sql: "SELECT state FROM organize_items WHERE operation_id=? AND ordinal=?",
                        arguments: [id, ordinal]),
                    let before = OrganizeItemState(rawValue: raw)
                else { throw MailServiceError.notFound(id: id) }
                let legal =
                    (before == .prepared && (state == .rejected || state == .unchanged))
                    || (before == .dispatching && [.verified, .unchanged, .uncertain].contains(state))
                    || (before == .uncertain && [.uncertain, .reconciled, .rejected].contains(state))
                guard legal else { throw MailServiceError.policyDenied(reason: "illegal journal transition") }
                let previousReason = try String.fetchOne(
                    db, sql: "SELECT reason FROM organize_items WHERE operation_id=? AND ordinal=?",
                    arguments: [id, ordinal])
                if previousReason == OrganizeReason.recovered.rawValue && (state == .reconciled || reason != .recovered)
                {
                    guard state == .reconciled || (state == .rejected && reason == .sourceObserved),
                        let reconciliationBoot,
                        try Self.recoveredLifetimeEnded(db, id: id, ordinal: ordinal, bootSession: reconciliationBoot)
                    else {
                        throw MailServiceError.policyDenied(reason: "recovered dispatch requires a later system boot")
                    }
                }
                if before == .uncertain && state == .rejected {
                    guard previousReason == OrganizeReason.recovered.rawValue, reason == .sourceObserved,
                        sourceCount == 1, destinationCount == 0
                    else {
                        throw MailServiceError.policyDenied(reason: "insufficient source-state recovery evidence")
                    }
                }
                if state == .reconciled {
                    guard sourceCount == 0, destinationCount == 1 else {
                        throw MailServiceError.policyDenied(reason: "insufficient reconciliation evidence")
                    }
                }
                try db.execute(
                    sql:
                        "UPDATE organize_items SET state=?,reason=?,source_count=?,destination_count=?,destination_before=COALESCE(?,destination_before),observed=? WHERE operation_id=? AND ordinal=?",
                    arguments: [
                        state.rawValue, reason?.rawValue, sourceCount, destinationCount, destinationBefore,
                        sourceCount == nil ? nil : now.timeIntervalSince1970, id, ordinal,
                    ])
                if state == .verified || state == .reconciled {
                    try Self.projectCleanupReceipt(db, id: id, ordinal: ordinal)
                }
                try Self.event(db, id: id, ordinal: ordinal, state: state, reason: reason, now: now)
            }
        }
    }

    private static func projectCleanupReceipt(_ db: Database, id: String, ordinal: Int) throws {
        guard
            let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT l.run_id,l.restoring,i.message_id,i.source_id,i.destination_id
                    FROM organize_cleanup_links l JOIN organize_items i ON i.operation_id=l.operation_id
                    WHERE l.operation_id=? AND i.ordinal=?
                    """, arguments: [id, ordinal])
        else { return }
        let run: String = row["run_id"]
        let message: String = row["message_id"]
        if row["restoring"] as Bool {
            try db.execute(
                sql:
                    "UPDATE cleanup_moves SET restored=1 WHERE run_id=? AND message_id=? AND from_mailbox_id=? AND to_mailbox_id=?",
                arguments: [run, message, row["destination_id"] as String, row["source_id"] as String])
        } else {
            try db.execute(
                sql:
                    "INSERT OR IGNORE INTO cleanup_moves(run_id,message_id,from_mailbox_id,to_mailbox_id) VALUES (?,?,?,?)",
                arguments: [run, message, row["source_id"] as String, row["destination_id"] as String])
            try db.execute(
                sql: "UPDATE cleanup_runs SET moved=(SELECT count(*) FROM cleanup_moves WHERE run_id=?) WHERE id=?",
                arguments: [run, run])
            try db.execute(
                sql:
                    "UPDATE cleanups SET last_run_moved=(SELECT moved FROM cleanup_runs WHERE id=?) WHERE id=(SELECT cleanup_id FROM cleanup_runs WHERE id=?) AND last_run_id=?",
                arguments: [run, run, run])
        }
    }

    private static func bootDigest(_ bootSession: String) throws -> String {
        guard let uuid = UUID(uuidString: bootSession) else {
            throw MailServiceError.invalidArgument(field: "boot", reason: "invalid lifetime evidence")
        }
        return digest(uuid.uuidString.lowercased())
    }

    private static func recoveredLifetimeEnded(_ db: Database, id: String, ordinal: Int, bootSession: String) throws
        -> Bool
    {
        let current = try bootDigest(bootSession)
        let previous = try String.fetchOne(
            db, sql: "SELECT dispatch_boot FROM organize_items WHERE operation_id=? AND ordinal=?",
            arguments: [id, ordinal])
        return previous.map { $0 != current } ?? false
    }

    public func organizeRecoveredLifetimeEnded(id: String, ordinal: Int, bootSession: String)
        async throws(MailServiceError) -> Bool
    {
        try await mapServiceErrors {
            try self.validateOrganizeFile()
            return try await self.queue.read { db in
                try Self.recoveredLifetimeEnded(db, id: id, ordinal: ordinal, bootSession: bootSession)
            }
        }
    }

    /// Called only after acquiring process ownership, never as a way to unlock a running event.
    public func organizeRecover(now: Date) async throws(MailServiceError) {
        try await mapServiceErrors {
            try self.validateOrganizeFile()
            return try await self.writeOrganize { db in
                for row in try Row.fetchAll(
                    db,
                    sql:
                        "SELECT operation_id,ordinal FROM organize_items WHERE state IN ('dispatching','uncertain') AND (reason IS NULL OR reason <> 'recovered')"
                ) {
                    let id: String = row["operation_id"]
                    let ordinal: Int = row["ordinal"]
                    try db.execute(
                        sql:
                            "UPDATE organize_items SET state='uncertain',reason='recovered' WHERE operation_id=? AND ordinal=?",
                        arguments: [id, ordinal])
                    try Self.event(db, id: id, ordinal: ordinal, state: .uncertain, reason: .recovered, now: now)
                }
                try Self.compact(db, now: now)
            }
        }
    }

    /// Cancels only never-dispatched work, atomically with competing claims. Does not clear uncertainty.
    public func organizeCancelPrepared(id: String, now: Date) async throws(MailServiceError) {
        try await mapServiceErrors {
            try self.validateOrganizeFile()
            try await self.writeOrganize { db in
                let rows = try Row.fetchAll(
                    db, sql: "SELECT ordinal FROM organize_items WHERE operation_id=? AND state='prepared'",
                    arguments: [id])
                for row in rows {
                    let ordinal: Int = row["ordinal"]
                    try db.execute(
                        sql:
                            "UPDATE organize_items SET state='rejected',reason='cancelled' WHERE operation_id=? AND ordinal=? AND state='prepared'",
                        arguments: [id, ordinal])
                    try Self.event(db, id: id, ordinal: ordinal, state: .rejected, reason: .cancelled, now: now)
                }
            }
        }
    }

    public func organizeHasHolds(excluding operationID: String? = nil) async throws(MailServiceError) -> Bool {
        try await mapServiceErrors {
            try self.validateOrganizeFile()
            return try await queue.read { db in
                try Bool.fetchOne(
                    db,
                    sql: """
                        SELECT EXISTS(SELECT 1 FROM organize_items WHERE state IN ('prepared','dispatching','uncertain')
                            AND (? IS NULL OR operation_id <> ?))
                        """, arguments: [operationID, operationID]) ?? true
            }
        }
    }

    public func organizeCheckpoint() async throws(MailServiceError) -> String {
        try await mapServiceErrors {
            try self.validateOrganizeFile()
            return try await self.queue.read { db in try Self.checkpoint(db) }
        }
    }

    private static func checkpoint(_ db: Database) throws -> String {
        guard
            let row = try Row.fetchOne(
                db, sql: "SELECT generation, revision, format_version FROM organize_journal_meta WHERE singleton=1"),
            (row["format_version"] as Int) == 1, (row["revision"] as Int64) >= 0
        else {
            throw MailServiceError.schemaUnsupported(fingerprint: "organize-journal")
        }
        return "\(row["generation"] as String):\(row["revision"] as Int64)"
    }

    /// A failed external checkpoint never rolls back an already committed intent. It prevents dispatch and must
    /// fail closed at the next checkpoint too. Runtime anchors this in the existing fsynced audit log.
    private func writeOrganize<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T)
        async throws(MailServiceError) -> T
    {
        try await organizeCommitGate.acquire()
        defer { Task { await self.organizeCommitGate.release() } }
        return try await mapServiceErrors {
            try self.validateOrganizeFile()
            let (value, before, after) = try await self.queue.write { db in
                let before = try Self.checkpoint(db)
                let value = try body(db)
                return (value, before, try Self.checkpoint(db))
            }
            if let observer = self.organizeCheckpointObserver { try await observer(before, after) }
            return value
        }
    }

    private static func event(
        _ db: Database, id: String, ordinal: Int, state: OrganizeItemState, reason: OrganizeReason?, now: Date
    ) throws {
        // Repeated read-only reconciliation is bounded; retain the most recent observation without unbounded log growth.
        if state == .uncertain,
            (try Int.fetchOne(
                db, sql: "SELECT count(*) FROM organize_events WHERE operation_id=? AND ordinal=?",
                arguments: [id, ordinal]) ?? 0) >= 8
        {
            try db.execute(
                sql: "UPDATE organize_operations SET updated=? WHERE id=?", arguments: [now.timeIntervalSince1970, id])
            return
        }
        try db.execute(
            sql: "INSERT INTO organize_events(operation_id,ordinal,state,reason,at) VALUES (?,?,?,?,?)",
            arguments: [id, ordinal, state.rawValue, reason?.rawValue, now.timeIntervalSince1970])
        try db.execute(
            sql: "UPDATE organize_operations SET updated=? WHERE id=?", arguments: [now.timeIntervalSince1970, id])
    }

    private static func compact(_ db: Database, now: Date) throws {
        // Only terminal operations expire. Prepared/uncertain holds and all key tombstones survive.
        let horizon = now.timeIntervalSince1970 - organizeHistorySeconds
        try db.execute(
            sql: """
                INSERT INTO organize_tombstones SELECT o.* FROM organize_operations o
                WHERE o.updated < ? AND NOT EXISTS(SELECT 1 FROM organize_items i WHERE i.operation_id=o.id
                    AND i.state IN ('prepared','dispatching','uncertain'))
                """, arguments: [horizon])
        try db.execute(sql: "DELETE FROM organize_operations WHERE id IN (SELECT id FROM organize_tombstones)")
    }

    private static func lookup(_ db: Database, scope: String, keyHash: String, expected: String?) throws
        -> OrganizeReceipt?
    {
        var row = try Row.fetchOne(
            db, sql: "SELECT * FROM organize_operations WHERE scope=? AND key_digest=?", arguments: [scope, keyHash])
        let expired = row == nil
        if row == nil {
            row = try Row.fetchOne(
                db, sql: "SELECT * FROM organize_tombstones WHERE scope=? AND key_digest=?",
                arguments: [scope, keyHash])
        }
        guard let row else { return nil }
        let stored: String = row["request_digest"]
        if let expected, expected != stored {
            throw MailServiceError.invalidArgument(
                field: "operation_key", reason: "key already binds a different request")
        }
        let id: String = row["id"]
        guard let action = OrganizeRequest.Action(rawValue: row["action"]) else {
            throw MailServiceError.internalError(reason: "invalid journal action")
        }
        let accounts = try JSONDecoder().decode([String].self, from: Data((row["accounts"] as String).utf8))
        let items = try Row.fetchAll(
            db, sql: "SELECT * FROM organize_items WHERE operation_id=? ORDER BY ordinal", arguments: [id]
        ).map { r -> OrganizeItemReceipt in
            guard let state = OrganizeItemState(rawValue: r["state"]) else {
                throw MailServiceError.internalError(reason: "invalid journal state")
            }
            var item = OrganizeItemReceipt(
                ordinal: r["ordinal"], messageID: r["message_id"], accountID: r["account_id"], sourceID: r["source_id"],
                destinationID: r["destination_id"], destinationAccountID: r["destination_account_id"], state: state)
            let reason: String? = r["reason"]
            if let reason {
                guard let parsed = OrganizeReason(rawValue: reason) else {
                    throw MailServiceError.internalError(reason: "invalid journal reason")
                }
                item.reason = parsed
            }
            item.sourceCount = r["source_count"]
            item.destinationCount = r["destination_count"]
            item.destinationBefore = r["destination_before"]
            item.observedAt = (r["observed"] as Double?).map(Date.init(timeIntervalSince1970:))
            return item
        }
        return OrganizeReceipt(
            operationID: id, action: action, createdAt: Date(timeIntervalSince1970: row["created"]),
            updatedAt: Date(timeIntervalSince1970: row["updated"]), expired: expired, accountIDs: accounts, items: items
        )
    }
}

/// Serializes commit + external checkpoint, not merely the SQLite transaction. Runtime has one lease owner.
actor OrganizeCommitGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func acquire() async throws(MailServiceError) {
        if Task.isCancelled { throw .cancelled }
        if !busy {
            busy = true
            return
        }
        guard waiters.count < 64 else { throw .sourceBusy }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}
