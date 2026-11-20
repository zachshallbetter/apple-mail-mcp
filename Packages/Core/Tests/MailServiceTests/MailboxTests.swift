import Foundation
import MailModel
import MailPolicy
import MailScripting
import Testing

@testable import MailService

@Suite struct MailboxTests {
    // createMailbox
    @Test func createMailboxReturnsTheMailboxWithItsProjectID() async throws {
        try await withHarness { h in
            let mailbox = try await h.service.createMailbox(accountID: accA, path: "Receipts/2026")
            #expect(mailbox.id == bid(accA, base + "Receipts/2026"))
            #expect(mailbox.path == "Receipts/2026" && mailbox.accountID == accA)
            let call = try #require(h.calls(.makeMailbox).first)
            #expect(call.parameters[0] == .list([.string(accA), .list([.string("Receipts"), .string("2026")])]))
            #expect(h.refreshes == 1)
            #expect(await h.audit.outcomes(.createMailbox) == [.allowed, .verified])
        }
    }

    @Test func createMailboxInOnMyMacAddressesNoAccount() async throws {
        try await withHarness { h in
            let mailbox = try await h.service.createMailbox(accountID: local1, path: "Projects")
            #expect(mailbox.id == bid(local1, "local://LOCAL-1/Projects"))
            #expect(h.calls(.makeMailbox).first?.parameters[0] == .list([.string(""), .list([.string("Projects")])]))
        }
    }

    @Test func createMailboxRefusesBadInput() async throws {
        let exists: Override = { _ in .list([.string("exists")]) }
        try await withHarness(overrides: [.makeMailbox: exists]) { h in
            await #expect(throws: MailServiceError.notFound(id: "ZZZ")) {
                _ = try await h.service.createMailbox(accountID: "ZZZ", path: "X")
            }
            await #expect(
                throws: MailServiceError.invalidArgument(
                    field: "path", reason: "must be non-empty names separated by '/'")
            ) { _ = try await h.service.createMailbox(accountID: accA, path: "a//b") }
            await #expect(
                throws: MailServiceError.invalidArgument(
                    field: "path", reason: "a mailbox with that name already exists")
            ) { _ = try await h.service.createMailbox(accountID: accA, path: "Archive") }
            #expect(h.refreshes == 0)
        }
    }

    @Test func createMailboxInReadOnlyModeNeverCallsMail() async throws {
        try await withHarness(settings: policy(readOnly: true)) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.createMailbox(accountID: accA, path: "X")
            }
            #expect(h.calls.isEmpty)
        }
    }

    // renameMailbox
    @Test func renameMailboxRenamesInPlace() async throws {
        try await withHarness { h in
            let mailbox = try await h.service.renameMailbox(id: bid(accA, archiveURL), newPath: "Archive 2")
            #expect(mailbox.path == "Archive 2")
            #expect(mailbox.id == bid(accA, base + "Archive%202"))
            let call = try #require(h.calls(.renameMailbox).first)
            #expect(call.parameters[0] == .list([.string(accA), .list([.string("Archive")])]))
            #expect(call.parameters[1] == .string("Archive 2"))
        }
    }

    @Test func renameMailboxAcceptsTheFullPathOnlyWhenTheParentIsKept() async throws {
        try await withHarness { h in
            let renamed = try await h.service.renameMailbox(id: bid(accA, allMailURL), newPath: "[Gmail]/Everything")
            #expect(renamed.path == "[Gmail]/Everything")
            await #expect(
                throws: MailServiceError.invalidArgument(
                    field: "new_path", reason: "a mailbox can only be renamed in place, not moved to another parent")
            ) { _ = try await h.service.renameMailbox(id: bid(accA, allMailURL), newPath: "Other/Everything") }
            #expect(h.calls(.renameMailbox).count == 1)
        }
    }

    @Test func renameMailboxUnknownIDAndReadOnly() async throws {
        try await withHarness(settings: policy(readOnly: true)) { h in
            await #expect(throws: MailServiceError.notFound(id: "mbx_nope")) {
                _ = try await h.service.renameMailbox(id: "mbx_nope", newPath: "X")
            }
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.renameMailbox(id: bid(accA, archiveURL), newPath: "X")
            }
            #expect(h.calls.isEmpty)
        }
    }

    // deleteMailbox
    @Test func deleteMailboxReportsVerified() async throws {
        try await withHarness { h in
            let id = bid(accA, archiveURL)
            let outcome = try await h.service.deleteMailbox(id: id)
            #expect(outcome == WriteOutcome(id: id, status: .verified))
            #expect(
                h.calls(.deleteMailbox).first?.parameters[0] == .list([.string(accA), .list([.string("Archive")])]))
        }
    }

    @Test func deleteMailboxRefusesNonEmptyAndUnsupported() async throws {
        let notEmpty: Override = { _ in .list([.string("not_empty")]) }
        let unsupported: Override = { _ in .list([.string("delete_unsupported")]) }
        try await withHarness(overrides: [.deleteMailbox: notEmpty]) { h in
            await #expect(
                throws: MailServiceError.policyDenied(
                    reason: "mailbox is not empty; only empty mailboxes can be deleted")
            ) { _ = try await h.service.deleteMailbox(id: bid(accA, archiveURL)) }
            #expect(h.refreshes == 0)
            #expect(await h.audit.outcomes(.deleteMailbox) == [.allowed, .denied])
        }
        try await withHarness(overrides: [.deleteMailbox: unsupported]) { h in
            await #expect(
                throws: MailServiceError.mailUnavailable(
                    reason:
                        "Mail's scripting interface cannot delete mailboxes on this macOS; delete it in Mail instead")
            ) { _ = try await h.service.deleteMailbox(id: bid(accA, archiveURL)) }
        }
    }

    @Test func deleteMailboxInReadOnlyModeNeverCallsMail() async throws {
        try await withHarness(settings: policy(readOnly: true)) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.deleteMailbox(id: bid(accA, archiveURL))
            }
            #expect(h.calls.isEmpty)
        }
    }
}
