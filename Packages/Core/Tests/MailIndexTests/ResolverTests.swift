import Foundation
import MailIdentity
import MailModel
import Testing

@testable import MailIndex

@Suite struct ResolverTests {
    static let localInbox = "local://LOCAL-1/Notes%2FOld%20Stuff/Child"
    static let trashA = "imap://CCCC-3333@imap.gamma.test/Trash"
    static let trashB = "imap://CCCC-3333@imap.gamma.test/Deleted%20Messages"

    func extra() -> [Spec] {
        [
            Spec(
                rowID: 20, mailbox: alphaInbox, messageID: nil, subject: "No header",
                from: (nil, "x@example.com"), to: ["alice@example.com"], body: "no id here",
                received: date("2024-03-14T12:00:00Z")),
            Spec(
                rowID: 21, mailbox: Self.localInbox, messageID: "local1@x", subject: "On my mac",
                from: (nil, "x@example.com"), to: ["alice@example.com"], body: "local",
                received: date("2024-03-15T12:00:00Z")),
            Spec(
                rowID: 22, mailbox: Self.trashA, messageID: "gt1@x", subject: "Gamma trash a",
                from: (nil, "x@example.com"), to: ["alice@example.com"], body: "t",
                received: date("2024-03-15T12:00:00Z")),
            Spec(
                rowID: 23, mailbox: Self.trashB, messageID: "gt2@x", subject: "Gamma trash b",
                from: (nil, "x@example.com"), to: ["alice@example.com"], body: "t",
                received: date("2024-03-15T12:00:00Z")),
        ]
    }

    func withResolver(_ body: (MailResolver, MailIndexStore) async throws -> Void) async throws {
        try await withTemporaryDirectory { directory in
            let store = try makeStore(in: directory)
            _ = try await store.ingest((dataset + extra()).map(\.item))
            try await body(MailResolver(store: store), store)
        }
    }

    func messageID(_ account: String, _ header: String) throws -> String {
        try MessageID(accountID: account, messageIDHeader: header, fallbackHeaders: nil).rawValue
    }

    func mailboxID(_ account: String, _ url: String) throws -> String {
        try MailboxID(accountID: account, mailboxURL: url).rawValue
    }

    @Test func resolvesSingleCopy() async throws {
        try await withResolver { resolver, _ in
            let message = try await resolver.message(id: try messageID(accountA, "m1@x"), mailboxID: nil)
            #expect(message.messageIDHeader == "m1@x")
            #expect(message.accountID == accountA)
            #expect(message.mailbox.path == ["INBOX"])
            #expect(message.mailbox.kind == "imap")
            #expect(message.mailbox.role == .inbox)
            #expect(message.mailbox.id == (try mailboxID(accountA, alphaInbox)))
            #expect(!message.mailbox.isLocal)
        }
    }

    @Test func severalCopiesAreAmbiguousUntilMailboxIsNamed() async throws {
        try await withResolver { resolver, _ in
            let id = try messageID(accountA, "m2@x")
            let inbox = try mailboxID(accountA, alphaInbox)
            let allMail = try mailboxID(accountA, alphaAllMail)
            await #expect(throws: MailServiceError.ambiguous(id: id, candidateMailboxIDs: [inbox, allMail].sorted())) {
                _ = try await resolver.message(id: id, mailboxID: nil)
            }
            let chosen = try await resolver.message(id: id, mailboxID: allMail)
            #expect(chosen.mailbox.path == ["[Gmail]", "All Mail"])
            #expect(chosen.mailbox.role == .allMail)
            #expect(chosen.copies.count == 2)
            await #expect(throws: MailServiceError.notFound(id: id)) {
                _ = try await resolver.message(id: id, mailboxID: try mailboxID(accountB, betaInbox))
            }
        }
    }

    @Test func unknownMessageIsNotFound() async throws {
        try await withResolver { resolver, _ in
            await #expect(throws: MailServiceError.notFound(id: "msg_nope")) {
                _ = try await resolver.message(id: "msg_nope", mailboxID: nil)
            }
        }
    }

    @Test func messageWithoutHeaderCannotBeAddressed() async throws {
        try await withResolver { resolver, store in
            let page = try await makeService(store).search(SearchRequest(query: "\"No header\"", limit: 5))
            let id = try #require(page.items.first?.id)
            await #expect(
                throws: MailServiceError.invalidArgument(
                    field: "id", reason: "message has no Message-ID header, so Mail cannot address it")
            ) { _ = try await resolver.message(id: id, mailboxID: nil) }
        }
    }

    @Test func draftsResolveToTheDraftsCopyOnly() async throws {
        try await withResolver { resolver, _ in
            let draft = try await resolver.draft(id: try messageID(accountA, "m4@x"))
            #expect(draft.mailbox.role == .drafts)
            await #expect(
                throws: MailServiceError.invalidArgument(
                    field: "draft_id", reason: "message is not in a drafts mailbox")
            ) { _ = try await resolver.draft(id: try messageID(accountA, "m1@x")) }
        }
    }

    @Test func localMailboxKeepsEncodedSlashInsideOneComponent() async throws {
        try await withResolver { resolver, _ in
            let message = try await resolver.message(id: try messageID("LOCAL-1", "local1@x"), mailboxID: nil)
            #expect(message.mailbox.isLocal)
            #expect(message.mailbox.kind == "local")
            #expect(message.mailbox.path == ["Notes/Old Stuff", "Child"])
            #expect(message.mailbox.pathString == "Notes/Old Stuff/Child")
            #expect(message.accountID == "LOCAL-1")
        }
    }

    @Test func mailboxAndAccountLookups() async throws {
        try await withResolver { resolver, _ in
            let mailbox = try await resolver.mailbox(id: try mailboxID(accountA, alphaSent))
            #expect(mailbox.path == ["Sent Messages"] && mailbox.role == .sent)
            await #expect(throws: MailServiceError.notFound(id: "mbx_nope")) {
                _ = try await resolver.mailbox(id: "mbx_nope")
            }
            let account = try await resolver.account(id: "LOCAL-1")
            #expect(account.isLocal)
            await #expect(throws: MailServiceError.notFound(id: "ZZZ")) { _ = try await resolver.account(id: "ZZZ") }
            let byPath = try await resolver.mailbox(accountID: accountA, path: ["[Gmail]", "All Mail"])
            #expect(byPath?.id == (try mailboxID(accountA, alphaAllMail)))
            #expect(try await resolver.mailbox(accountID: accountA, path: ["Nope"]) == nil)
        }
    }

    @Test func specialMailboxByRole() async throws {
        try await withResolver { resolver, _ in
            let archive = try await resolver.specialMailbox(accountID: accountB, role: .archive)
            #expect(archive?.path == ["Archive"])
            #expect(try await resolver.specialMailbox(accountID: accountA, role: .trash) == nil)
            let ids = [try mailboxID("CCCC-3333", Self.trashA), try mailboxID("CCCC-3333", Self.trashB)].sorted()
            await #expect(throws: MailServiceError.ambiguous(id: "CCCC-3333:trash", candidateMailboxIDs: ids)) {
                _ = try await resolver.specialMailbox(accountID: "CCCC-3333", role: .trash)
            }
        }
    }

    @Test func newMailboxMatchesTheIDTheIndexWillAssign() async throws {
        try await withResolver { resolver, store in
            let planned = try await resolver.newMailbox(accountID: accountA, path: ["Receipts", "2026 Q1"])
            #expect(planned.url == "imap://AAAA-1111@imap.alpha.test/Receipts/2026%20Q1")
            #expect(planned.path == ["Receipts", "2026 Q1"])
            // The same mailbox as the index later stores it.
            _ = try await store.ingest([
                Spec(
                    rowID: 30, mailbox: planned.url, messageID: "r1@x", subject: "Receipt",
                    from: (nil, "x@example.com"),
                    to: ["alice@example.com"], body: "r", received: date("2024-03-16T12:00:00Z")
                ).item
            ])
            let indexed = try await resolver.mailbox(id: planned.id)
            #expect(indexed.path == planned.path)
            // An existing mailbox is returned as indexed.
            let existing = try await resolver.newMailbox(accountID: accountA, path: ["[Gmail]", "All Mail"])
            #expect(existing.id == (try mailboxID(accountA, alphaAllMail)))
            await #expect(throws: MailServiceError.notFound(id: "ZZZ")) {
                _ = try await resolver.newMailbox(accountID: "ZZZ", path: ["X"])
            }
        }
    }

    @Test func renamedMailboxReplacesTheLastComponent() async throws {
        try await withResolver { resolver, _ in
            let nested = try await resolver.mailbox(accountID: accountA, path: ["[Gmail]", "All Mail"])
            let renamed = try resolver.renamedMailbox(try #require(nested), leaf: "Everything")
            #expect(renamed.path == ["[Gmail]", "Everything"])
            #expect(renamed.url == "imap://AAAA-1111@imap.alpha.test/%5BGmail%5D/Everything")
        }
    }

    @Test func findsMessagesByHeader() async throws {
        try await withResolver { resolver, _ in
            let keys = try await resolver.messages(header: "<m1@x>")
            #expect(keys == [IndexedMessageKey(id: try messageID(accountA, "m1@x"), accountID: accountA)])
            #expect(try await resolver.messages(header: "absent@x").isEmpty)
            #expect(try await resolver.messages(header: " ").isEmpty)
        }
    }
}
