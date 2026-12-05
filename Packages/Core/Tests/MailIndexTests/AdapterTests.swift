import Foundation
import GRDB
import MailModel
import Testing

@testable import MailIndex

private func fingerprint(of path: String) async throws -> String {
    try await EnvelopeIndexAdapter(path: path, supportedFingerprints: []).schemaStatus().fingerprint
}

private func supportedAdapter(
    _ path: String, retry: EnvelopeIndexAdapter.BusyRetry = .default
) async throws -> EnvelopeIndexAdapter {
    EnvelopeIndexAdapter(path: path, supportedFingerprints: [try await fingerprint(of: path)], retry: retry)
}

@Suite struct EnvelopeIndexAdapterTests {
    @Test func fingerprintIgnoresDataAndCreationOrderButNotSchema() async throws {
        try await withTemporaryDirectory { dir in
            let a = dir.appendingPathComponent("a.db").path
            let b = dir.appendingPathComponent("b.db").path
            let c = dir.appendingPathComponent("c.db").path
            let d = dir.appendingPathComponent("d.db").path
            try makeEnvelopeIndex(at: a)
            try makeEnvelopeIndex(at: b, ddl: envelopeDDL.reversed())
            try makeEnvelopeIndex(at: c, ddl: envelopeDDL + ["ALTER TABLE messages ADD COLUMN extra INTEGER"])
            try makeEnvelopeIndex(at: d, ddl: envelopeDDL + ["CREATE INDEX messages_date ON messages(date_received)"])
            let fa = try await fingerprint(of: a)
            #expect(fa.count == 64)
            #expect(fa == (try await fingerprint(of: b)))
            #expect(fa != (try await fingerprint(of: c)))
            #expect(fa != (try await fingerprint(of: d)))
            // Rows do not change it.
            let queue = try DatabaseQueue(path: a)
            try await queue.write { try $0.execute(sql: "DELETE FROM recipients") }
            #expect(fa == (try await fingerprint(of: a)))
        }
    }

    @Test func unknownFingerprintIsDegradedAndNeverRead() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir.appendingPathComponent("envelope.db").path
            try makeEnvelopeIndex(at: path, ddl: envelopeDDL + ["ALTER TABLE messages ADD COLUMN extra INTEGER"])
            let known = dir.appendingPathComponent("known.db").path
            try makeEnvelopeIndex(at: known)
            let adapter = EnvelopeIndexAdapter(
                path: path, supportedFingerprints: [try await fingerprint(of: known)])
            let actual = try await fingerprint(of: path)
            #expect(try await adapter.schemaStatus() == .unsupported(fingerprint: actual))
            await #expect(throws: MailServiceError.schemaUnsupported(fingerprint: actual)) {
                _ = try await adapter.messages(afterRowID: 0, limit: 10)
            }
            await #expect(throws: MailServiceError.schemaUnsupported(fingerprint: actual)) {
                _ = try await adapter.mailboxes()
            }
            // A supported adapter reports the same database as supported.
            let tolerant = EnvelopeIndexAdapter(path: path, supportedFingerprints: [actual])
            #expect(try await tolerant.schemaStatus() == .supported(fingerprint: actual))
        }
    }

    @Test func statusReachesServerStatus() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir.appendingPathComponent("envelope.db").path
            try makeEnvelopeIndex(at: path)
            let adapter = EnvelopeIndexAdapter(path: path, supportedFingerprints: [])
            let store = try makeStore(in: dir)
            let status = try await adapter.schemaStatus()
            try await store.recordSourceSchema(
                fingerprint: status.fingerprint, supported: status == .supported(fingerprint: status.fingerprint))
            let server = try await makeService(store).status()
            #expect(server.schemaFingerprint == status.fingerprint)
            #expect(server.schemaSupported == false)
            #expect(server.readOnly)
        }
    }

    @Test func mapsTheDocumentedColumns() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir.appendingPathComponent("envelope.db").path
            try makeEnvelopeIndex(at: path)
            let adapter = try await supportedAdapter(path)

            let rows = try await adapter.messages(afterRowID: 0, limit: 100)
            #expect(rows.map(\.rowID) == [10, 11, 12, 13])  // 14 is deleted

            let first = rows[0]
            #expect(first.mailboxURL == alphaInbox)
            #expect(first.messageIDHeader == "<e1@x>")
            #expect(first.subject == "Envelope one")
            #expect(first.from == Address(name: "Alice Example", email: "alice@example.com"))
            #expect(first.to == [Address(name: "Bob", email: "bob@example.net")])
            #expect(first.cc == [Address(name: nil, email: "carol@example.org")])  // the Bcc row is not read
            #expect(first.dateReceived == Date(timeIntervalSince1970: 1_710_000_100))
            #expect(first.dateSent == Date(timeIntervalSince1970: 1_710_000_000))
            #expect(first.size == 2048)
            #expect(!first.read && first.flagged && first.flagColor == 3 && !first.junk)
            #expect(first.conversationRootMessageID == "<e1@x>")

            #expect(rows[1].to == [Address(name: "Alice Example", email: "alice@example.com")])
            #expect(rows[1].read && !rows[1].flagged && rows[1].flagColor == nil)
            #expect(rows[1].conversationRootMessageID == "<e1@x>")  // same conversation, earliest sent wins

            #expect(rows[2].junk)
            #expect(rows[2].subject == "Re: Envelope three")
            #expect(rows[2].mailboxURL == alphaSent)
            #expect(rows[2].conversationRootMessageID == "<e3@x>")

            #expect(rows[3].messageIDHeader == nil)
            #expect(rows[3].dateSent == nil)
            #expect(rows[3].dateReceived == Date(timeIntervalSince1970: 1_710_003_100))
            #expect(rows[3].conversationRootMessageID == nil)

            // Keyset paging by ROWID.
            #expect(try await adapter.messages(afterRowID: 10, limit: 2).map(\.rowID) == [11, 12])
            #expect(try await adapter.messages(afterRowID: 13, limit: 5).isEmpty)
            #expect(try await adapter.maxRowID() == 14)
            await #expect(
                throws: MailServiceError.invalidArgument(field: "limit", reason: "must be between 1 and 10000")
            ) {
                _ = try await adapter.messages(afterRowID: 0, limit: 0)
            }

            let mailboxes = try await adapter.mailboxes()
            #expect(
                mailboxes == [
                    SourceMailbox(rowID: 1, url: alphaInbox, totalCount: 4, unreadCount: 2),
                    SourceMailbox(rowID: 2, url: alphaSent, totalCount: 1, unreadCount: 0),
                ])
        }
    }

    @Test func readsNeverModifyTheSource() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir.appendingPathComponent("envelope.db").path
            try makeEnvelopeIndex(at: path)
            let adapter = try await supportedAdapter(path)
            let digest = try fileDigest(path)
            let modified = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date

            _ = try await adapter.schemaStatus()
            _ = try await adapter.messages(afterRowID: 0, limit: 100)
            _ = try await adapter.mailboxes()
            _ = try await adapter.maxRowID()
            #expect(try fileDigest(path) == digest)
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date == modified)
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter {
                $0.hasPrefix("envelope.db-")
            }
            #expect(leftovers.isEmpty, "unexpected side files \(leftovers)")

            // A file the process may only read still works: no write access is needed.
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
            #expect(try await adapter.messages(afterRowID: 0, limit: 100).count == 4)
        }
    }

    @Test func busySourceRetriesThenReportsSourceBusy() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir.appendingPathComponent("envelope.db").path
            try makeEnvelopeIndex(at: path)
            let adapter = try await supportedAdapter(path, retry: .init(attempts: 3, delay: .milliseconds(20)))

            // Mail holds an exclusive lock (rollback-journal mode): readers get SQLITE_BUSY.
            let locker = try ExclusiveLock(path: path)
            let clock = ContinuousClock()
            let started = clock.now
            await #expect(throws: MailServiceError.sourceBusy) {
                _ = try await adapter.messages(afterRowID: 0, limit: 10)
            }
            let elapsed = started.duration(to: clock.now)
            #expect(elapsed >= .milliseconds(60), "retried 3 times with 20 ms between: \(elapsed)")
            // Upper bound only catches a hang; a loaded CI runner can add seconds to three 20 ms retries.
            #expect(elapsed < .seconds(30))

            locker.release()
            #expect(try await adapter.messages(afterRowID: 0, limit: 10).count == 4)
        }
    }

    @Test func aLockReleasedMidRetryIsRidden() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir.appendingPathComponent("envelope.db").path
            try makeEnvelopeIndex(at: path)
            let adapter = try await supportedAdapter(path, retry: .init(attempts: 50, delay: .milliseconds(20)))
            let locker = try ExclusiveLock(path: path)
            async let rows = adapter.messages(afterRowID: 0, limit: 10)
            try await Task.sleep(for: .milliseconds(100))
            locker.release()
            #expect(try await rows.count == 4)
        }
    }

    @Test func missingSourceIsATypedError() async throws {
        try await withTemporaryDirectory { dir in
            let adapter = EnvelopeIndexAdapter(
                path: dir.appendingPathComponent("absent.db").path, supportedFingerprints: [])
            await #expect(throws: MailServiceError.internalError(reason: "Envelope Index not found")) {
                _ = try await adapter.schemaStatus()
            }
        }
    }

    @Test func sourceRecordsFlowThroughIngestToSearch() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir.appendingPathComponent("envelope.db").path
            try makeEnvelopeIndex(at: path)
            let adapter = try await supportedAdapter(path)
            let store = try makeStore(in: dir)
            let service = makeService(store)

            let bodies: [Int64: String] = [
                10: "The quarterly numbers are attached.", 11: "Thanks, reviewing the numbers now.",
                12: "Spam about pills.",
            ]
            var items: [IngestItem] = []
            for source in try await adapter.messages(afterRowID: 0, limit: 100) {
                let payload: MessagePayload
                if let body = bodies[source.rowID] {
                    let text = "Subject: \(source.subject ?? "")\r\nFrom: x@example.com\r\n\r\n\(body)\r\n"
                    payload = .rfc822(Array(text.utf8))
                } else {
                    payload = .none
                }
                items.append(IngestItem(source: source, payload: payload))
            }
            let report = try await store.ingest(items)
            #expect(report.indexed == 3)
            #expect(report.quarantined == 1)  // row 13: no Message-ID and no message file
            #expect(try await store.quarantineEntries().first?.reason == QuarantineReason.missingIdentity)

            #expect(try await subjects(service, "numbers", sort: .oldest) == ["Envelope one", "Envelope two"])
            #expect(try await subjects(service, "is:flagged") == ["Envelope one"])
            let page = try await service.search(SearchRequest(query: "numbers", sort: .oldest))
            #expect(page.items[0].threadID != nil && page.items[0].threadID == page.items[1].threadID)
            let thread = try await service.getThread(id: try #require(page.items[0].threadID))
            #expect(thread.messages.map(\.subject.text) == ["Envelope one", "Envelope two"])
            // Source metadata (display name, flags) wins over the message headers.
            #expect(page.items[0].from == Address(name: "Alice Example", email: "alice@example.com"))
            #expect(page.items[0].flags == MessageFlags(read: false, flagged: true, flagColor: 3, junk: false))
            #expect(try await subjects(service, "in:\"Sent Messages\"") == ["Re: Envelope three"])
        }
    }
}
