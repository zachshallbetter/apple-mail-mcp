import Foundation
import MailIdentity
import MailModel
import Testing

@testable import MailIndex

@Suite struct ServiceTests {
    @discardableResult
    private func withDataset<T>(_ body: (MailIndexStore, MailIndexService) async throws -> T) async throws -> T {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest(dataset.map(\.item))
            return try await body(store, makeService(store))
        }
    }

    /// Decision 0016: addresses come from the provider at call time; an account it does not report keeps none.
    @Test func accountAddressesComeFromTheProvider() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest(dataset.map(\.item))
            let service = MailIndexService(
                store: store, accountAddresses: { [accountA: ["me@alpha.test", "alias@alpha.test"]] })
            let accounts = try await service.listAccounts()
            #expect(accounts.map(\.emailAddresses) == [["me@alpha.test", "alias@alpha.test"], []])
            #expect(try await makeService(store).listAccounts().allSatisfy(\.emailAddresses.isEmpty))
        }
    }

    @Test func accountsAndMailboxesWithCounts() async throws {
        try await withDataset { store, service in
            let accounts = try await service.listAccounts()
            #expect(accounts.map(\.id) == [accountA, accountB])
            #expect(accounts.map(\.name) == ["imap.alpha.test", "imap.beta.test"])
            #expect(accounts.map(\.kind) == ["imap", "imap"])

            let alpha = try await service.listMailboxes(accountID: accountA)
            #expect(alpha.count == 4)
            let inbox = try #require(alpha.first { $0.role == .inbox })
            #expect(inbox.path == "INBOX" && inbox.totalCount == 2 && inbox.unreadCount == 1)
            let id = try MailboxID(accountID: accountA, mailboxURL: alphaInbox).rawValue
            #expect(inbox.id == id)
            #expect(alpha.first { $0.role == .sent }?.path == "Sent Messages")
            #expect(alpha.first { $0.role == .drafts }?.totalCount == 1)
            #expect(alpha.first { $0.role == .allMail }?.path == "[Gmail]/All Mail")
            let beta = try await service.listMailboxes(accountID: accountB)
            #expect(beta.first { $0.role == .archive }?.totalCount == 1)
            #expect(try await service.listMailboxes(accountID: nil).count == 6)
            #expect(try await service.listMailboxes(accountID: "missing").isEmpty)

            // Mailboxes with no messages are registered too.
            try await store.upsertMailboxes([
                SourceMailbox(rowID: 99, url: url(accountB, "imap.beta.test", "Trash"), totalCount: 0, unreadCount: 0)
            ])
            let trash = try await service.listMailboxes(accountID: accountB).first { $0.role == .trash }
            #expect(trash?.totalCount == 0)
        }
    }

    @Test func getMessagesAndLimits() async throws {
        try await withDataset { _, service in
            let ids = try await service.search(SearchRequest(query: "is:unread", sort: .oldest)).items.map(\.id)
            #expect(ids.count == 3)
            let details = try await service.getMessages(ids: ids)
            #expect(details.map(\.summary.id) == ids)
            #expect(details.allSatisfy { $0.raw == nil && !$0.rawTruncated })

            await #expect(throws: MailServiceError.invalidArgument(field: "ids", reason: "must hold 1 to 25 IDs")) {
                _ = try await service.getMessages(ids: [])
            }
            await #expect(throws: MailServiceError.invalidArgument(field: "ids", reason: "must hold 1 to 25 IDs")) {
                _ = try await service.getMessages(ids: Array(repeating: ids[0], count: 26))
            }
            _ = try await service.getMessages(ids: Array(repeating: ids[0], count: 25))
            await #expect(throws: MailServiceError.notFound(id: "msg_missing")) {
                _ = try await service.getMessages(ids: [ids[0], "msg_missing"])
            }
        }
    }

    /// Without a message file reader, content the index does not hold is a typed refusal (MessageContentTests cover
    /// the reader path).
    @Test func contentThatTheIndexDoesNotHoldIsATypedError() async throws {
        try await withDataset { _, service in
            let id = try await service.search(SearchRequest(query: "invoice has:attachment")).items[0].id
            for format in [MessageFormat.rawHeaders, .source] {
                await #expect(
                    throws: MailServiceError.invalidArgument(
                        field: "format", reason: "message files are not available to this server")
                ) {
                    _ = try await service.getMessage(id: id, mailboxID: nil, format: format)
                }
            }
            await #expect(throws: MailServiceError.notFound(id: "msg_missing")) {
                _ = try await service.getAttachment(messageID: "msg_missing", index: 0, mode: .text)
            }
            await #expect(
                throws: MailServiceError.invalidArgument(field: "index", reason: "no attachment at this index")
            ) {
                _ = try await service.getAttachment(messageID: id, index: 1, mode: .text)
            }
            await #expect(
                throws: MailServiceError.invalidArgument(
                    field: "mode", reason: "saving attachments is not enabled on this server")
            ) {
                _ = try await service.getAttachment(messageID: id, index: 0, mode: .save)
            }
        }
    }

    @Test func draftsAreMessagesInDraftsMailboxes() async throws {
        try await withDataset { _, service in
            let all = try await service.listDrafts(accountID: nil)
            let alpha = try await service.listDrafts(accountID: accountA)
            let beta = try await service.listDrafts(accountID: accountB)
            #expect(all.map(\.subject.text) == ["Draft proposal"])
            #expect(alpha.count == 1)
            #expect(beta.isEmpty)
        }
    }

    @Test func statusCountsAndSourceSchema() async throws {
        try await withTemporaryDirectory { dir in
            let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
            let store = try makeStore(in: dir, clock: clock)
            let service = MailIndexService(
                store: store,
                info: ServerStatusInfo(
                    serverVersion: "9.9.9", permissions: [.fullDiskAccess: .granted], mailDataVersion: "V10"),
                timeZone: utc)
            let empty = try await service.status()
            #expect(empty.indexedMessages == 0 && empty.indexAsOf == nil && empty.schemaFingerprint == nil)
            #expect(!empty.schemaSupported)

            _ = try await store.ingest(dataset.map(\.item))
            try await store.recordSourceSchema(fingerprint: "abc123", supported: true)
            let status = try await service.status()
            #expect(status.indexedMessages == 7)
            #expect(status.quarantinedMessages == 0)
            #expect(status.indexAsOf == clock.now)
            #expect(status.schemaFingerprint == "abc123" && status.schemaSupported)
            #expect(status.serverVersion == "9.9.9" && status.mailDataVersion == "V10")
            #expect(status.permissions == [.fullDiskAccess: .granted])
            #expect(status.readOnly && !status.sendPolicyEnabled)
        }
    }

    @Test func untrustedMarkerSurvivesEncoding() async throws {
        try await withDataset { _, service in
            let page = try await service.search(SearchRequest(query: "invoice", limit: 1))
            let json = try String(decoding: JSONEncoder().encode(page.items[0]), as: UTF8.self)
            #expect(json.contains("\"untrusted_content\":true"))
            #expect(page.items[0].snippet?.untrustedContent == true)
        }
    }

    @Test func snippetsAreShortAndWhitespaceCollapsed() {
        let body = "  one \n\n two\t three  " + String(repeating: "word ", count: 100)
        let snippet = MailIndexStore.snippet(of: body)
        #expect(snippet.hasPrefix("one two three word"))
        #expect(snippet.count <= MailIndexLimits.snippetCharacters)
        #expect(!snippet.contains("\n") && !snippet.contains("  "))
        #expect(MailIndexStore.snippet(of: "   \n ") == "")
    }

    @Test func mailboxURLPartsFollowTheDocumentedRules() {
        let parts = MailboxURLParts(url: "imap://ACC-1@mail.example.com/%5BGmail%5D/Sent%20Mail")
        #expect(parts?.accountID == "ACC-1" && parts?.accountName == "mail.example.com")
        #expect(parts?.path == "[Gmail]/Sent Mail" && parts?.role == .sent)
        #expect(MailboxURLParts(url: "local://LOCAL-ID/Trash")?.accountID == "LOCAL-ID")
        #expect(MailboxURLParts(url: "ews://U@h/Deleted%20Items")?.role == .trash)
        #expect(MailboxURLParts(url: "imap://@host/INBOX") == nil)
        #expect(MailboxURLParts(url: "no-scheme") == nil)
        #expect(MailboxURLParts(url: "imap:///INBOX") == nil)
    }
}

extension ServiceTests {
    @Test func aMessageIDResolvesToItsThread() async throws {
        try await withDataset { _, service in
            let hit = try #require(try await service.search(SearchRequest(query: "invoice")).items.first)
            let threadID = try #require(hit.threadID)
            let byThread = try await service.getThread(id: threadID)
            let byMessage = try await service.getThread(id: hit.id)
            #expect(byMessage.id == threadID)
            #expect(byMessage.messages.map(\.id) == byThread.messages.map(\.id))
            await #expect(throws: MailServiceError.notFound(id: "msg_missing")) {
                _ = try await service.getThread(id: "msg_missing")
            }
        }
    }
}
