import CryptoKit
import Foundation
import MailIndex
import MailModel
import SQLite3
import Testing

@testable import MailService

// Every test builds a synthetic Envelope Index and `.emlx` tree in a temporary directory. Nothing reads
// the owner's ~/Library/Mail.

private let syncInbox = "imap://AAAA-1111@imap.alpha.test/INBOX"
private let syncArchive = "imap://AAAA-1111@imap.alpha.test/Archive"

private let syncDDL = [
    "CREATE TABLE message_global_data (ROWID INTEGER PRIMARY KEY, message_id_header TEXT, model_category INTEGER, model_subcategory INTEGER, category_model_version INTEGER, model_high_impact INTEGER)",
    "CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT)",
    "CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT)",
    "CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT, total_count INTEGER, unread_count INTEGER)",
    """
    CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, message_id INTEGER, global_message_id INTEGER, \
    sender INTEGER, subject_prefix TEXT, subject INTEGER, date_sent INTEGER, date_received INTEGER, mailbox INTEGER, \
    flags INTEGER, read INTEGER, flagged INTEGER, deleted INTEGER, size INTEGER, conversation_id INTEGER, \
    flag_color INTEGER, is_urgent INTEGER DEFAULT 0)
    """,
    "CREATE TABLE recipients (message INTEGER, address INTEGER, type INTEGER, position INTEGER)",
]

private enum FileKind { case full, partial, missing, empty }

/// A Mail data root with a synthetic Envelope Index, built in a temporary directory.
private struct SyncFixture {
    let root: URL
    var mailRoot: URL { root.appendingPathComponent("mail", isDirectory: true) }
    var indexPath: String { mailRoot.appendingPathComponent("V10/MailData/Envelope Index").path }
    var storePath: String { root.appendingPathComponent("index.sqlite").path }

    init(_ root: URL) throws {
        self.root = root
        let manager = FileManager.default
        try manager.createDirectory(
            at: mailRoot.appendingPathComponent("V10/MailData"), withIntermediateDirectories: true)
        try sql(
            syncDDL + [
                "INSERT INTO addresses VALUES (1, 'alice@example.com', 'Alice')",
                "INSERT INTO mailboxes VALUES (1, '\(syncInbox)', 0, 0), (2, '\(syncArchive)', 0, 0)",
            ])
    }

    func sql(_ statements: [String]) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(indexPath, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK
        else { throw SyncTestError.sqlite(code: sqlite3_errcode(handle), message: "open") }
        defer { sqlite3_close(handle) }
        // The engine's polling reads can hold a shared lock; wait for it like Mail's own writer would.
        sqlite3_busy_timeout(handle, 5_000)
        for statement in statements {
            let rc = sqlite3_exec(handle, statement, nil, nil, nil)
            guard rc == SQLITE_OK else {
                throw SyncTestError.sqlite(code: rc, message: String(cString: sqlite3_errmsg(handle)))
            }
        }
    }

    func messageURL(_ rowID: Int, kind: FileKind, mailbox: String = "INBOX") -> URL {
        let name = kind == .partial ? "\(rowID).partial.emlx" : "\(rowID).emlx"
        return mailRoot.appendingPathComponent("V10/AAAA-1111/\(mailbox).mbox/Data/Messages/\(name)")
    }

    /// Adds a message row and (for `.full`, `.partial` and `.empty`) its file.
    func add(
        _ rowID: Int, header: String?, subject: String, body: String = "body", mailbox: Int = 1, read: Bool = false,
        flagged: Bool = false, file: FileKind = .full
    ) throws {
        let global = header.map { "'<\($0)>'" } ?? "NULL"
        try sql([
            "INSERT OR REPLACE INTO message_global_data (ROWID, message_id_header) VALUES (\(rowID), \(global))",
            "INSERT OR REPLACE INTO subjects VALUES (\(rowID), '\(subject)')",
            """
            INSERT INTO messages (ROWID, message_id, global_message_id, subject_prefix, subject, sender, \
            date_sent, date_received, mailbox, flags, read, flagged, flag_color, deleted, size, conversation_id) \
            VALUES (\(rowID), \(rowID + 900), \(rowID), NULL, \(rowID), 1, 1710000000, 1710000000 + \(rowID), \
            \(mailbox), 0, \(read ? 1 : 0), \(flagged ? 1 : 0), \(flagged ? 2 : 0), 0, 100, NULL)
            """,
        ])
        try writeFile(rowID, header: header, subject: subject, body: body, kind: file, mailbox: mailbox)
    }

    func writeFile(
        _ rowID: Int, header: String?, subject: String, body: String, kind: FileKind, mailbox: Int = 1
    ) throws {
        guard kind != .missing else { return }
        let url = messageURL(rowID, kind: kind, mailbox: mailbox == 1 ? "INBOX" : "Archive")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if kind == .empty {
            try Data().write(to: url)
            return
        }
        var message = ""
        if let header { message += "Message-ID: <\(header)>\r\n" }
        message += "From: Alice <alice@example.com>\r\nTo: bob@example.net\r\nSubject: \(subject)\r\n"
        message += "Content-Type: text/plain; charset=utf-8\r\n\r\n\(body)\r\n"
        let bytes = message.utf8.count
        try Data("\(bytes)\n\(message)<plist/>".utf8).write(to: url)
    }

    func setFlags(_ rowID: Int, read: Bool, flagged: Bool) throws {
        try sql([
            "UPDATE messages SET read = \(read ? 1 : 0), flagged = \(flagged ? 1 : 0), flag_color = \(flagged ? 4 : 0) WHERE ROWID = \(rowID)"
        ])
    }

    func markDeleted(_ rowID: Int) throws { try sql(["UPDATE messages SET deleted = 1 WHERE ROWID = \(rowID)"]) }
    func remove(_ rowID: Int) throws { try sql(["DELETE FROM messages WHERE ROWID = \(rowID)"]) }

    func fingerprint() async throws -> String {
        try await EnvelopeIndexAdapter(path: indexPath, supportedFingerprints: []).schemaStatus().fingerprint
    }

    func digests() throws -> [String: String] {
        var result: [String: String] = [:]
        let enumerator = FileManager.default.enumerator(at: mailRoot, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = enumerator?.nextObject() as? URL {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let data = try Data(contentsOf: url)
            result[url.path] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return result
    }

    func engine(
        store: MailIndexStore, supported: Bool = true, clock: SyncClock? = nil,
        configuration: SyncConfiguration = SyncConfiguration(), embedder: (any EmbeddingProvider)? = nil
    ) async throws -> SyncEngine {
        let extra: Set<String> = supported ? [try await fingerprint()] : []
        if let clock {
            return SyncEngine(
                store: store, envelopeIndexPath: indexPath, mailRoot: mailRoot, additionalFingerprints: extra,
                configuration: configuration, embedder: embedder, now: { clock.now })
        }
        return SyncEngine(
            store: store, envelopeIndexPath: indexPath, mailRoot: mailRoot, additionalFingerprints: extra,
            configuration: configuration, embedder: embedder)
    }
}

private enum SyncTestError: Error {
    case sqlite(code: Int32, message: String)
    case timeout
}

/// One axis per topic word; text without a topic word has no vector.
private struct TopicEmbedder: EmbeddingProvider {
    func currentModelIDs() async -> Set<String> { ["topics-1"] }
    func embed(_ text: String) async -> TextEmbedding? {
        let lower = text.lowercased()
        let vector: [Float] = ["zebra", "tractor"].map { lower.contains($0) ? 1 : 0 }
        return vector.contains(1) ? TextEmbedding(model: "topics-1", vector: vector) : nil
    }
}

private final class SyncClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }
    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private func withSyncFixture<T>(_ body: (SyncFixture) async throws -> T) async throws -> T {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "sync-engine-tests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try await body(try SyncFixture(directory))
}

private func search(_ store: MailIndexStore, _ query: String) async throws -> [MessageSummary] {
    try await MailIndexService(store: store).search(SearchRequest(query: query, limit: 100)).items
}

private func waitUntil(_ condition: () async -> Bool) async throws {
    for _ in 0..<500 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw SyncTestError.timeout
}

@Suite struct SyncEngineTests {
    @Test func fullBuildIndexesLiveRowsAndReportsStatus() async throws {
        try await withSyncFixture { fixture in
            try fixture.add(1, header: "a@x", subject: "Alpha", body: "zebra stripes")
            try fixture.add(2, header: "b@x", subject: "Beta", read: true, flagged: true)
            try fixture.add(3, header: "c@x", subject: "Gamma")
            try fixture.add(4, header: "d@x", subject: "Deleted")
            try fixture.markDeleted(4)
            let store = try MailIndexStore(path: fixture.storePath)
            let engine = try await fixture.engine(store: store)

            #expect(await engine.status().partial)
            let report = try await engine.syncNow()
            #expect(report.fullBuild && report.indexed == 3 && report.quarantined == 0 && report.cursor == 3)

            let status = await engine.status()
            #expect(status.indexedMessages == 3 && status.quarantinedMessages == 0)
            #expect(status.partial == false && status.lastError == nil && status.lastPassAt != nil)
            #expect(status.mailDataVersion == "V10")
            #expect(status.apply(to: ServerStatusInfo()).mailDataVersion == "V10")
            guard case .supported = status.schema else {
                Issue.record("schema \(status.schema)")
                return
            }
            #expect(try await search(store, "zebra").map(\.subject.text) == ["Alpha"])
            let beta = try await search(store, "Beta")
            #expect(beta.first?.flags.read == true && beta.first?.flags.flagged == true)
            #expect(try await MailIndexService(store: store).status().schemaSupported)
        }
    }

    @Test func incrementalPassIndexesOnlyNewRows() async throws {
        try await withSyncFixture { fixture in
            for id in 1...3 { try fixture.add(id, header: "m\(id)@x", subject: "Msg\(id)") }
            let store = try MailIndexStore(path: fixture.storePath)
            let engine = try await fixture.engine(store: store)
            _ = try await engine.syncNow()

            let idle = try await engine.syncNow()
            #expect(idle.indexed == 0 && idle.fullBuild == false)

            try fixture.add(4, header: "m4@x", subject: "Msg4")
            try fixture.add(5, header: "m5@x", subject: "Msg5")
            let report = try await engine.syncNow()
            #expect(report.indexed == 2 && report.fullBuild == false && report.cursor == 5)
            #expect(try await store.indexCounts().indexed == 5)
            #expect(try await store.syncCursor() == 5)
        }
    }

    @Test func backfillEmbedsABoundedBatchPerPassNewestFirst() async throws {
        try await withSyncFixture { fixture in
            try fixture.add(1, header: "m1@x", subject: "Zebra crossing")
            try fixture.add(2, header: "m2@x", subject: "Tractor repair")
            try fixture.add(3, header: "m3@x", subject: "Zebra tractor")
            let store = try MailIndexStore(path: fixture.storePath)
            var configuration = SyncConfiguration()
            configuration.embeddingBatchSize = 2
            let engine = try await fixture.engine(store: store, configuration: configuration, embedder: TopicEmbedder())
            let service = MailIndexService(store: store, embedder: TopicEmbedder())

            let first = try await engine.syncNow()
            #expect(first.indexed == 3 && first.embedded == 2)
            // Rows 3 and 2 are newest (date_received grows with the row id): row 1 waits for the next pass.
            let early = try await service.semanticSearch(SemanticSearchRequest(query: "zebra")).filter {
                $0.score > 0.1
            }
            #expect(early.map(\.summary.subject.text) == ["Zebra tractor"])

            let second = try await engine.syncNow()
            #expect(second.indexed == 0 && second.embedded == 1)
            let all = try await service.semanticSearch(SemanticSearchRequest(query: "zebra")).filter { $0.score > 0.1 }
            #expect(all.map(\.summary.subject.text) == ["Zebra crossing", "Zebra tractor"])
            #expect(all.first.map { abs($0.score - 1) < 1e-5 } == true)

            let idle = try await engine.syncNow()
            #expect(idle.embedded == 0 && idle.changedIndex == false)
        }
    }

    @Test func noEmbedderMeansNoBackfill() async throws {
        try await withSyncFixture { fixture in
            try fixture.add(1, header: "m1@x", subject: "Zebra crossing")
            let store = try MailIndexStore(path: fixture.storePath)
            let report = try await fixture.engine(store: store).syncNow()
            #expect(report.indexed == 1 && report.embedded == 0)
        }
    }

    @Test func changeObserverRunsOnlyWhenAPassChangesTheIndex() async throws {
        try await withSyncFixture { fixture in
            try fixture.add(1, header: "m1@x", subject: "Msg1")
            let store = try MailIndexStore(path: fixture.storePath)
            let engine = try await fixture.engine(store: store)
            let seen = ReportLog()
            await engine.setChangeObserver { report in await seen.append(report) }
            _ = try await engine.syncNow()  // indexes m1
            _ = try await engine.syncNow()  // nothing new
            try fixture.add(2, header: "m2@x", subject: "Msg2")
            _ = try await engine.syncNow()  // indexes m2
            let reports = await seen.reports
            #expect(reports.count == 2)
            #expect(reports.allSatisfy { $0.changedIndex })
        }
    }

    /// A message the server just wrote to is read on the very next pass, without waiting for the rolling scan.
    @Test func markedMessagesAreReadOnTheNextPass() async throws {
        try await withSyncFixture { fixture in
            for id in 1...3 { try fixture.add(id, header: "m\(id)@x", subject: "Msg\(id)") }
            let store = try MailIndexStore(path: fixture.storePath)
            var configuration = SyncConfiguration()
            configuration.hotPasses = 1
            configuration.rescanEveryPasses = 1_000_000  // rolling scan effectively off
            let engine = try await fixture.engine(store: store, configuration: configuration)
            _ = try await engine.syncNow()
            _ = try await engine.syncNow()  // the hot set has aged out

            try fixture.setFlags(2, read: true, flagged: true)
            #expect(try await engine.syncNow().flagUpdates == 0)  // nothing would notice it now
            let id = try #require(try await search(store, "Msg2").first?.id)
            await engine.markHot(messageIDs: [id, "msg_unknown"])
            #expect(try await engine.syncNow().flagUpdates == 1)
            #expect(try await search(store, "Msg2").first?.flags.flagged == true)
        }
    }

    @Test func flagChangesReachTheIndex() async throws {
        try await withSyncFixture { fixture in
            for id in 1...3 { try fixture.add(id, header: "m\(id)@x", subject: "Msg\(id)") }
            let store = try MailIndexStore(path: fixture.storePath)
            var configuration = SyncConfiguration()
            configuration.hotPasses = 1
            configuration.rollingBatchSize = 2
            let engine = try await fixture.engine(store: store, configuration: configuration)
            _ = try await engine.syncNow()
            _ = try await engine.syncNow()  // the hot set has aged out; only the rolling scan finds changes now

            try fixture.setFlags(1, read: true, flagged: true)
            try fixture.setFlags(3, read: true, flagged: false)
            var updates = 0
            for _ in 0..<3 { updates += try await engine.syncNow().flagUpdates }
            #expect(updates == 2)
            var byID: [String: MessageSummary] = [:]
            for name in ["Msg1", "Msg2", "Msg3"] { byID[name] = try await search(store, name).first }
            #expect(byID["Msg1"]?.flags.read == true && byID["Msg1"]?.flags.flagged == true)
            #expect(byID["Msg1"]?.flags.flagColor == 4)
            #expect(byID["Msg2"]?.flags.read == false)
            #expect(byID["Msg3"]?.flags.read == true && byID["Msg3"]?.flags.flagged == false)

            // Unflagging clears the colour; an unchanged index is not touched.
            try fixture.setFlags(1, read: true, flagged: false)
            for _ in 0..<3 { _ = try await engine.syncNow() }
            #expect(try await search(store, "Msg1").first?.flags.flagColor == nil)
            #expect(try await engine.syncNow().flagUpdates == 0)
        }
    }

    @Test func newRowsAreReReadFromTheHotSet() async throws {
        try await withSyncFixture { fixture in
            try fixture.add(1, header: "m1@x", subject: "Fresh")
            let store = try MailIndexStore(path: fixture.storePath)
            var configuration = SyncConfiguration()
            configuration.rescanEveryPasses = 1_000_000  // rolling scan effectively off
            configuration.rollingBatchSize = 1
            let engine = try await fixture.engine(store: store, configuration: configuration)
            _ = try await engine.syncNow()
            try fixture.setFlags(1, read: true, flagged: false)
            #expect(try await engine.syncNow().flagUpdates == 1)
            #expect(try await search(store, "Fresh").first?.flags.read == true)
        }
    }

    @Test func deletedAndVanishedRowsLeaveTheIndex() async throws {
        try await withSyncFixture { fixture in
            for id in 1...4 { try fixture.add(id, header: "m\(id)@x", subject: "Msg\(id)") }
            // Rows 5 and 6 are copies of one message in two mailboxes.
            try fixture.add(5, header: "dup@x", subject: "Twin", mailbox: 1)
            try fixture.add(6, header: "dup@x", subject: "Twin", mailbox: 2)
            let store = try MailIndexStore(path: fixture.storePath)
            let engine = try await fixture.engine(store: store)
            _ = try await engine.syncNow()
            #expect(try await store.indexCounts().indexed == 5)

            try fixture.markDeleted(1)
            try fixture.remove(2)
            let first = try await engine.syncNow()
            #expect(first.removedCopies == 2 && first.removedMessages == 2)
            #expect(try await store.indexCounts().indexed == 3)
            #expect(try await search(store, "Msg1").isEmpty)
            #expect(try await search(store, "Msg2").isEmpty)

            // One copy of the twin goes: the message stays, with the remaining copy.
            try fixture.markDeleted(6)
            let second = try await engine.syncNow()
            #expect(second.removedCopies == 1 && second.removedMessages == 0)
            #expect(try await search(store, "Twin").count == 1)

            try fixture.remove(5)
            let third = try await engine.syncNow()
            #expect(third.removedCopies == 1 && third.removedMessages == 1)
            #expect(try await search(store, "Twin").isEmpty)
            #expect(try await store.indexCounts().indexed == 2)
        }
    }

    @Test func rowIDReuseAfterTopRowsRemovedIsIndexed() async throws {
        try await withSyncFixture { fixture in
            for id in 1...3 { try fixture.add(id, header: "m\(id)@x", subject: "Msg\(id)") }
            let store = try MailIndexStore(path: fixture.storePath)
            let engine = try await fixture.engine(store: store)
            _ = try await engine.syncNow()
            try fixture.remove(3)
            _ = try await engine.syncNow()
            try fixture.add(3, header: "reused@x", subject: "Reused")  // the source reuses ROWID 3
            let report = try await engine.syncNow()
            #expect(report.indexed == 1)
            #expect(try await search(store, "Reused").count == 1)
        }
    }

    @Test func missingFileIsIndexedAsIncompleteThenCompletedWhenItArrives() async throws {
        try await withSyncFixture { fixture in
            try fixture.add(1, header: "ok@x", subject: "Whole")
            try fixture.add(2, header: "late@x", subject: "Late", body: "secretword", file: .missing)
            try fixture.add(3, header: nil, subject: "Anonymous", file: .missing)
            let store = try MailIndexStore(path: fixture.storePath)
            var configuration = SyncConfiguration()
            configuration.partialRetryEveryPasses = 1
            let engine = try await fixture.engine(store: store, configuration: configuration)

            let report = try await engine.syncNow()
            #expect(report.indexed == 2 && report.quarantined == 1)
            var status = await engine.status()
            #expect(status.partialMessages == 1 && status.quarantinedMessages == 1 && status.partial)
            #expect(try await search(store, "secretword").isEmpty)
            #expect(try await search(store, "Late").count == 1)

            try fixture.writeFile(2, header: "late@x", subject: "Late", body: "secretword", kind: .full)
            let retry = try await engine.syncNow()
            #expect(retry.reindexed == 1)
            status = await engine.status()
            #expect(status.partialMessages == 0)
            #expect(try await search(store, "secretword").map(\.subject.text) == ["Late"])
        }
    }

    @Test func partialEmlxFileIsReadAndFlagged() async throws {
        try await withSyncFixture { fixture in
            try fixture.add(1, header: "p@x", subject: "Partly", body: "halfword", file: .partial)
            let store = try MailIndexStore(path: fixture.storePath)
            let engine = try await fixture.engine(store: store)
            _ = try await engine.syncNow()
            #expect(try await search(store, "halfword").count == 1)
        }
    }

    /// Decision 0025: a partial file leaves the calendar part empty; Mail keeps it in `Attachments/<rowid>/<part>/`.
    @Test func partsInMailsAttachmentsFolderAreReadForInvitesAndAttachments() async throws {
        try await withSyncFixture { fixture in
            try fixture.add(1, header: "cal@x", subject: "Invitation", file: .missing)
            let url = fixture.messageURL(1, kind: .partial)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let message = [
                "Message-ID: <cal@x>", "From: org@example.com", "To: me@example.com", "Subject: Invitation",
                "MIME-Version: 1.0", "Content-Type: multipart/mixed; boundary=\"B\"", "", "--B",
                "Content-Type: text/plain; charset=utf-8", "", "Join us", "--B",
                "Content-Type: text/calendar; charset=utf-8; method=REQUEST; name=\"invite.ics\"",
                "Content-Disposition: attachment; filename=\"invite.ics\"", "", "", "--B--", "",
            ].joined(separator: "\r\n")
            try Data("\(message.utf8.count)\n\(message)<plist/>".utf8).write(to: url)
            let calendar = [
                "BEGIN:VCALENDAR", "METHOD:REQUEST", "BEGIN:VEVENT", "UID:disk-1", "DTSTART:20270115T170000Z",
                "SUMMARY:From disk", "ORGANIZER:mailto:org@example.com", "END:VEVENT", "END:VCALENDAR",
            ].joined(separator: "\r\n")
            let part = url.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Attachments/1/2")
            try FileManager.default.createDirectory(at: part, withIntermediateDirectories: true)
            try Data(calendar.utf8).write(to: part.appendingPathComponent("invite.ics"))
            // A link in another part's folder is never followed.
            let linked = part.deletingLastPathComponent().appendingPathComponent("3")
            try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: linked.appendingPathComponent("x.ics"),
                withDestinationURL: part.appendingPathComponent("invite.ics"))

            let store = try MailIndexStore(path: fixture.storePath)
            let engine = try await fixture.engine(store: store)
            _ = try await engine.syncNow()
            let service = MailIndexService(
                store: store, messageFile: engine.messageFileReader, attachmentPart: engine.attachmentPartReader)
            let found = try await service.search(SearchRequest(query: "has:invite", limit: 5))
            #expect(found.items.map(\.subject.text) == ["Invitation"])
            let invite = try await service.getInvite(messageID: found.items[0].id)
            #expect(invite.invite.uid == "disk-1" && invite.invite.summary.text == "From disk")
            let text = try await service.getAttachment(messageID: found.items[0].id, index: 0, mode: .text)
            #expect(text.text?.text.hasPrefix("BEGIN:VCALENDAR") == true)
            #expect(await engine.attachmentPartBytes(sourceRowID: 1, section: "3") == nil)
            #expect(await engine.attachmentPartBytes(sourceRowID: 1, section: "../1/2") == nil)
            #expect(await engine.attachmentPartBytes(sourceRowID: 1, section: "9") == nil)
            #expect(SyncEngine.isSection("1.2") && !SyncEngine.isSection("0") && !SyncEngine.isSection("1..2"))
        }
    }

    @Test func quarantinedMessageIsRetriedAfterBackoff() async throws {
        try await withSyncFixture { fixture in
            try fixture.add(1, header: "bad@x", subject: "Broken", body: "fixedword", file: .empty)
            let clock = SyncClock()
            let store = try MailIndexStore(path: fixture.storePath, now: { clock.now })
            let engine = try await fixture.engine(store: store, clock: clock)

            let first = try await engine.syncNow()
            #expect(first.quarantined == 1)
            #expect(try await store.indexCounts() == IndexCounts(indexed: 0, quarantined: 1, partialContent: 0))

            try fixture.writeFile(1, header: "bad@x", subject: "Broken", body: "fixedword", kind: .full)
            #expect(try await engine.syncNow().reindexed == 0)  // not due yet
            clock.advance(by: 61)
            #expect(try await engine.syncNow().reindexed == 1)
            #expect(try await store.indexCounts().quarantined == 0)
            #expect(try await search(store, "fixedword").count == 1)

            // A quarantined row that disappears from the source is dropped from quarantine.
            try fixture.add(2, header: "bad2@x", subject: "Gone", file: .empty)
            _ = try await engine.syncNow()
            #expect(try await store.indexCounts().quarantined == 1)
            try fixture.remove(2)
            clock.advance(by: 61)
            _ = try await engine.syncNow()
            #expect(try await store.indexCounts().quarantined == 0)
        }
    }

    @Test func unsupportedSchemaReportsAndReadsNothing() async throws {
        try await withSyncFixture { fixture in
            try fixture.add(1, header: "a@x", subject: "Alpha")
            let store = try MailIndexStore(path: fixture.storePath)
            let engine = try await fixture.engine(store: store, supported: false)
            let fingerprint = try await fixture.fingerprint()

            await #expect(throws: MailServiceError.schemaUnsupported(fingerprint: fingerprint)) {
                try await engine.syncNow()
            }
            let status = await engine.status()
            #expect(status.schema == .unsupported(fingerprint: fingerprint))
            #expect(status.lastError == .schemaUnsupported(fingerprint: fingerprint) && status.partial)
            #expect(try await store.indexCounts() == IndexCounts(indexed: 0, quarantined: 0, partialContent: 0))
            #expect(try await store.syncCursor() == nil)
            #expect(try await MailIndexService(store: store).status().schemaSupported == false)
        }
    }

    @Test func cancelledPassKeepsCommittedProgress() async throws {
        try await withSyncFixture { fixture in
            for id in 1...6 { try fixture.add(id, header: "m\(id)@x", subject: "Msg\(id)") }
            let store = try MailIndexStore(path: fixture.storePath)
            var configuration = SyncConfiguration()
            configuration.batchSize = 2
            let engine = try await fixture.engine(store: store, configuration: configuration)

            let task = Task { try await engine.syncNow() }
            task.cancel()
            await #expect(throws: MailServiceError.cancelled) { try await task.value }
            #expect(await engine.status().lastError == .cancelled)

            let report = try await engine.syncNow()  // resumes from whatever was committed
            #expect(try await store.indexCounts().indexed == 6)
            #expect(report.cursor == 6)
        }
    }

    @Test func intervalLoopIndexesNewRowsUntilStopped() async throws {
        try await withSyncFixture { fixture in
            try fixture.add(1, header: "m1@x", subject: "Msg1")
            let store = try MailIndexStore(path: fixture.storePath)
            let engine = try await fixture.engine(store: store)
            await engine.start(interval: .milliseconds(20))
            #expect(await engine.status().running)
            try await waitUntil { await engine.status().indexedMessages == 1 }
            try fixture.add(2, header: "m2@x", subject: "Msg2")
            try await waitUntil { await engine.status().indexedMessages == 2 }
            await engine.stop()
            #expect(await engine.status().running == false)
            try await Task.sleep(for: .milliseconds(100))  // let a pass that was in flight finish
            let settled = await engine.status().passes
            try await Task.sleep(for: .milliseconds(150))
            #expect(await engine.status().passes == settled)
        }
    }

    @Test func syncNeverWritesToMailFiles() async throws {
        try await withSyncFixture { fixture in
            for id in 1...3 { try fixture.add(id, header: "m\(id)@x", subject: "Msg\(id)") }
            try fixture.add(4, header: "x@x", subject: "NoFile", file: .missing)
            let before = try fixture.digests()
            let store = try MailIndexStore(path: fixture.storePath)
            let engine = try await fixture.engine(store: store)
            for _ in 0..<3 { _ = try await engine.syncNow() }
            #expect(try fixture.digests() == before)
            #expect(!before.isEmpty)
        }
    }

    @Test func versionDirectoryIsTheHighestNumber() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-v-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["V2", "V10", "V9", "Vx", "MailData"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try Data().write(to: root.appendingPathComponent("V11"))  // a file, not a directory
        #expect(MessageFileLocator.highestVersionDirectory(in: root)?.lastPathComponent == "V10")
        #expect(MessageFileLocator.highestVersionDirectory(in: root.appendingPathComponent("nope")) == nil)
    }
}

@Suite struct MessageFileReaderTests {
    /// The engine's reader feeds MailIndexService: raw source comes from the synthetic `.emlx` on disk.
    @Test func indexServiceReadsSourceThroughTheEngine() async throws {
        try await withSyncFixture { fixture in
            try fixture.add(1, header: "a@x", subject: "Alpha", body: "zebra stripes")
            let store = try MailIndexStore(path: fixture.storePath)
            let engine = try await fixture.engine(store: store)
            _ = try await engine.syncNow()
            let service = MailIndexService(store: store, messageFile: engine.messageFileReader)
            let id = try #require(try await service.search(SearchRequest(query: "zebra")).items.first?.id)
            let detail = try await service.getMessage(id: id, mailboxID: nil, format: .source)
            #expect(detail.raw?.text.contains("zebra stripes") == true)
            #expect(await engine.messageFileBytes(sourceRowID: 999) == nil)
        }
    }
}

private actor ReportLog {
    private(set) var reports: [SyncReport] = []
    func append(_ report: SyncReport) { reports.append(report) }
}
