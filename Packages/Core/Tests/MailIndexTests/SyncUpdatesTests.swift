import Foundation
import MailModel
import Testing

@testable import MailIndex

@Suite struct SyncUpdatesTests {
    private func state(
        _ rowID: Int64, read: Bool = true, flagged: Bool = false, color: Int? = nil, junk: Bool = false,
        deleted: Bool = false
    ) -> SourceFlagState {
        SourceFlagState(rowID: rowID, read: read, flagged: flagged, flagColor: color, junk: junk, deleted: deleted)
    }

    @Test func cursorRoundTrips() async throws {
        try await withTemporaryDirectory { directory in
            let store = try makeStore(in: directory)
            #expect(try await store.syncCursor() == nil)
            try await store.setSyncCursor(42)
            try await store.setSyncCursor(43)
            #expect(try await store.syncCursor() == 43)
        }
    }

    @Test func updatesOnlyDifferencesAndFollowsTheHighestCopy() async throws {
        try await withTemporaryDirectory { directory in
            let store = try makeStore(in: directory)
            let service = makeService(store)
            _ = try await store.ingest(dataset.map(\.item))

            // Row 1 is unread in the dataset; rows 2 and 8 are two copies of one flagged message.
            let report = try await store.applySourceStates(
                [state(1, read: true), state(2, read: true, flagged: false, junk: true)], scope: .rowIDs([1, 2]))
            #expect(report.updated == 1 && report.updatedRowIDs == [1] && report.removedCopies == 0)

            // Copy 2 is not the highest ROWID of its message (copy 8 is), so its state was ignored.
            let lunch = try await service.search(SearchRequest(query: "tomorrow")).items.first
            #expect(lunch?.flags.flagged == true && lunch?.flags.junk == false)

            let again = try await store.applySourceStates([state(1, read: true)], scope: .rowIDs([1]))
            #expect(again == SyncUpdateReport())

            let top = try await store.applySourceStates(
                [state(8, read: false, flagged: true, color: 5)], scope: .rowIDs([8]))
            #expect(top.updated == 1)
            let after = try await service.search(SearchRequest(query: "tomorrow")).items.first
            #expect(after?.flags.read == false && after?.flags.flagColor == 5)
        }
    }

    @Test func rangeScopeRemovesCopiesWithoutStateAndKeepsTheRestOutsideTheRange() async throws {
        try await withTemporaryDirectory { directory in
            let store = try makeStore(in: directory)
            _ = try await store.ingest(dataset.map(\.item))
            // Range (2, 6]: rows 3..6. Only 4 and 6 are present in the source; 3 and 5 are gone. Row 7 and
            // row 8 lie outside the range and stay even though no state was given for them.
            let report = try await store.applySourceStates(
                [state(4), state(6, read: false)], scope: .range(after: 2, through: 6))
            #expect(report.removedCopies == 2 && report.removedMessages == 2)
            let counts = try await store.indexCounts()
            #expect(counts.indexed == 5)  // seven messages (row 8 repeats row 2), minus rows 3 and 5
        }
    }

    @Test func partialCopiesAndClearQuarantine() async throws {
        try await withTemporaryDirectory { directory in
            let store = try makeStore(in: directory)
            let partial = dataset[0].item.withPayload(.none)
            let anonymous = Spec(
                rowID: 22, mailbox: alphaInbox, messageID: nil, subject: "x", from: nil, body: "b",
                received: date("2024-03-10T12:00:00Z")
            ).item.withPayload(.none)
            _ = try await store.ingest([partial, anonymous])
            let copies = try await store.partialCopies(afterRowID: 0, limit: 10)
            #expect(copies.map(\.sourceRowID) == [1] && copies.first?.mailboxURL == alphaInbox)
            let held = try await store.quarantineEntries()
            #expect(held.map(\.sourceRowID) == [22])
            try await store.clearQuarantine(sourceKeys: held.map(\.sourceKey))
            #expect(try await store.indexCounts().quarantined == 0)
        }
    }

    @Test func adapterReadsFlagStatesIncludingDeletedRows() async throws {
        try await withTemporaryDirectory { directory in
            let path = directory.appendingPathComponent("Envelope Index").path
            try makeEnvelopeIndex(at: path)
            let fingerprint = try await EnvelopeIndexAdapter(path: path, supportedFingerprints: []).schemaStatus()
                .fingerprint
            let adapter = EnvelopeIndexAdapter(path: path, supportedFingerprints: [fingerprint])

            let page = try await adapter.flagStates(afterRowID: 10, limit: 2)
            #expect(page.map(\.rowID) == [11, 12])
            let all = try await adapter.flagStates(afterRowID: 0, limit: 100)
            #expect(all.map(\.rowID) == [10, 11, 12, 13, 14])
            #expect(all[0].flagged && all[0].flagColor == 3 && !all[0].read && !all[0].deleted)
            #expect(all[1].flagColor == nil && all[1].read)
            #expect(all[2].junk)  // flags bit 24
            #expect(all[4].deleted)

            let some = try await adapter.flagStates(rowIDs: [14, 10, 999])
            #expect(some.map(\.rowID) == [10, 14])
            #expect(try await adapter.flagStates(rowIDs: []).isEmpty)

            let unsupported = EnvelopeIndexAdapter(path: path, supportedFingerprints: [])
            await #expect(throws: MailServiceError.schemaUnsupported(fingerprint: fingerprint)) {
                try await unsupported.flagStates(afterRowID: 0, limit: 10)
            }
            await #expect(throws: MailServiceError.self) { try await adapter.flagStates(afterRowID: 0, limit: 0) }
        }
    }
}

extension IngestItem {
    fileprivate func withPayload(_ payload: MessagePayload) -> IngestItem {
        IngestItem(source: source, payload: payload)
    }
}
