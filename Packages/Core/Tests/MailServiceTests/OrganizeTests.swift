import Foundation
import MailModel
import MailPolicy
import MailScripting
import Testing

@testable import MailService

@Suite struct OrganizeTests {
    let archive = bid(accA, archiveURL)

    // moveMessages
    @Test func moveReportsEachIDAndNeverStopsAtTheFirstFailure() async throws {
        try await withHarness { h in
            let ambiguous = mid(accA, "orig3@x")
            let ids = [mid(accA, "orig1@x"), "msg_unknown", ambiguous, mid(accA, "orig2@x")]
            let result = try await h.service.moveMessages(ids: ids, toMailboxID: archive)
            let byID = Dictionary(uniqueKeysWithValues: result.outcomes.map { ($0.id, $0) })
            #expect(result.outcomes.map(\.id) == ids)
            #expect(byID[ids[0]]?.status == .verified && byID[ids[3]]?.status == .verified)
            #expect(byID["msg_unknown"]?.error == .notFound(id: "msg_unknown"))
            #expect(byID[ambiguous]?.status == .failed)
            if case .ambiguous = byID[ambiguous]?.error {} else { Issue.record("expected ambiguous") }
            #expect(h.calls(.moveMessage).count == 2)
            #expect(h.refreshes == 1)
            let call = try #require(h.calls(.moveMessage).first)
            #expect(call.parameters[0] == .list([.string(accA), .list([.string("INBOX")]), .string("orig1@x")]))
            #expect(call.parameters[1] == .list([.string(accA), .list([.string("Archive")])]))
        }
    }

    @Test func moveIntoTheSameMailboxIsUnchangedWithoutCallingMail() async throws {
        try await withHarness { h in
            let result = try await h.service.moveMessages(ids: [mid(accA, "a1@x")], toMailboxID: archive)
            #expect(result.outcomes.map(\.status) == [.unchanged])
            #expect(h.calls.isEmpty && h.refreshes == 0)
        }
    }

    @Test func moveFromMailBecomesAFailedOutcome() async throws {
        let missing: Override = { _ in .list([.string("not_found")]) }
        try await withHarness(overrides: [.moveMessage: missing]) { h in
            let id = mid(accA, "orig1@x")
            let result = try await h.service.moveMessages(ids: [id], toMailboxID: archive)
            #expect(result.outcomes == [WriteOutcome(id: id, status: .failed, error: .notFound(id: id))])
            #expect(h.refreshes == 0)
            #expect(await h.audit.outcomes(.moveMessages) == [.allowed, .failed])
        }
    }

    @Test func moveInReadOnlyModeRefusesTheCallAndNeverCallsMail() async throws {
        try await withHarness(settings: policy(readOnly: true)) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.moveMessages(ids: [mid(accA, "orig1@x")], toMailboxID: archive)
            }
            #expect(h.calls.isEmpty)
            #expect(await h.audit.outcomes(.moveMessages) == [.denied])
        }
    }

    @Test func accountAllowlistAppliesPerIDAndToTheDestination() async throws {
        try await withHarness(settings: policy(allowlist: [accA])) { h in
            let ids = [mid(accA, "orig1@x"), mid(local1, "loc1@x")]
            let result = try await h.service.moveMessages(ids: ids, toMailboxID: archive)
            #expect(result.outcomes.map(\.status) == [.verified, .failed])
            #expect(result.outcomes[1].error == .policyDenied(reason: "account_not_allowed"))
            // Destination in a second account that is not allowed.
            let across = try await h.service.moveMessages(
                ids: [mid(accA, "orig2@x")], toMailboxID: bid(local1, localURL))
            #expect(across.outcomes.first?.error == .policyDenied(reason: "account_not_allowed"))
            #expect(h.calls(.moveMessage).count == 1)
        }
    }

    @Test func moveValidatesIDsAndDestination() async throws {
        try await withHarness { h in
            await #expect(throws: MailServiceError.invalidArgument(field: "ids", reason: "must hold 1 to 50 IDs")) {
                _ = try await h.service.moveMessages(ids: [], toMailboxID: archive)
            }
            let tooMany = (0...WriteResult.maxIDs).map { "msg_\($0)" }
            await #expect(throws: MailServiceError.invalidArgument(field: "ids", reason: "must hold 1 to 50 IDs")) {
                _ = try await h.service.moveMessages(ids: tooMany, toMailboxID: archive)
            }
            await #expect(throws: MailServiceError.invalidArgument(field: "ids", reason: "duplicate IDs")) {
                _ = try await h.service.moveMessages(ids: ["msg_a", "msg_a"], toMailboxID: archive)
            }
            await #expect(throws: MailServiceError.notFound(id: "mbx_nope")) {
                _ = try await h.service.moveMessages(ids: [mid(accA, "orig1@x")], toMailboxID: "mbx_nope")
            }
            #expect(h.calls.isEmpty)
        }
    }

    @Test func aFailingAuditWriteStopsThatIDBeforeMailIsCalled() async throws {
        try await withHarness { h in
            await h.audit.setFailing(true)
            let id = mid(accA, "orig1@x")
            let result = try await h.service.moveMessages(ids: [id], toMailboxID: archive)
            #expect(result.outcomes.first?.error == .internalError(reason: "audit log unavailable"))
            #expect(h.calls.isEmpty)
        }
    }

    // copyMessages
    @Test func copyKeepsTheOriginalAndVerifies() async throws {
        try await withHarness { h in
            let result = try await h.service.copyMessages(ids: [mid(accA, "orig1@x")], toMailboxID: archive)
            #expect(result.outcomes.map(\.status) == [.verified])
            #expect(h.calls(.copyMessage).count == 1 && h.refreshes == 1)
        }
    }

    @Test func copyIntoTheMessagesOwnMailboxFails() async throws {
        try await withHarness { h in
            let id = mid(accA, "orig1@x")
            let result = try await h.service.copyMessages(ids: [id], toMailboxID: bid(accA, inboxURL))
            #expect(
                result.outcomes.first?.error
                    == .invalidArgument(field: "mailbox_id", reason: "the message is already in that mailbox"))
            #expect(h.calls.isEmpty)
        }
    }

    // setMessageState
    @Test func setStateVerifiesTheReadBackFlags() async throws {
        try await withHarness { h in
            let id = mid(accA, "orig1@x")
            let result = try await h.service.setMessageState(ids: [id], change: MessageStateChange(read: true))
            #expect(result.outcomes == [WriteOutcome(id: id, status: .verified)])
            #expect(h.calls(.setState).first?.parameters[1] == .bool(true))
            // The refresh names the message, so the sync engine reads it on the next pass.
            #expect(h.state.touched.withLock { $0 } == [id])
        }
    }

    /// A message with copies in Inbox and All Mail: without a mailbox, both copies change and one outcome comes back
    /// (owner choice, 2026-11-17). A move of the same message still asks which copy.
    @Test func setStateChangesEveryCopy() async throws {
        try await withHarness { h in
            let id = mid(accA, "orig3@x")
            let result = try await h.service.setMessageState(ids: [id], change: MessageStateChange(read: true))
            #expect(result.outcomes == [WriteOutcome(id: id, status: .verified)])
            let targets = h.calls(.setState).map { $0.parameters[0] }
            #expect(targets.count == 2)
            #expect(
                Set(targets) == [
                    .list([.string(accA), .list([.string("INBOX")]), .string("orig3@x")]),
                    .list([.string(accA), .list([.string("[Gmail]"), .string("All Mail")]), .string("orig3@x")]),
                ])
            #expect(h.state.touched.withLock { $0 } == [id])
            let moved = try await h.service.moveMessages(ids: [id], toMailboxID: archive)
            if case .ambiguous = moved.outcomes.first?.error {
            } else {
                Issue.record("a move must still ask which copy")
            }
        }
    }

    @Test func setStateReportsUnverifiedAndUnchangedFromTheReadBack() async throws {
        let notApplied: Override = { _ in .list([.string("ok"), flags(read: false), flags(read: false)]) }
        let already: Override = { _ in .list([.string("ok"), flags(read: true), flags(read: true)]) }
        try await withHarness(overrides: [.setState: notApplied]) { h in
            let result = try await h.service.setMessageState(
                ids: [mid(accA, "orig1@x")], change: MessageStateChange(read: true))
            #expect(result.outcomes.map(\.status) == [.unverified])
            #expect(await h.audit.outcomes(.setMessageState) == [.allowed, .unverified])
        }
        try await withHarness(overrides: [.setState: already]) { h in
            let result = try await h.service.setMessageState(
                ids: [mid(accA, "orig1@x")], change: MessageStateChange(read: true))
            #expect(result.outcomes.map(\.status) == [.unchanged])
        }
    }

    @Test func setStateRejectsEmptyAndInvalidChanges() async throws {
        try await withHarness { h in
            await #expect(
                throws: MailServiceError.invalidArgument(field: "change", reason: "no state change requested")
            ) {
                _ = try await h.service.setMessageState(ids: [mid(accA, "orig1@x")], change: MessageStateChange())
            }
            let result = try await h.service.setMessageState(
                ids: [mid(accA, "orig1@x")], change: MessageStateChange(flagColor: 9))
            #expect(
                result.outcomes.first?.error == .invalidArgument(field: "flag_color", reason: "must be 0 through 6"))
            #expect(h.calls.isEmpty)
        }
    }

    // archiveMessages
    @Test func archiveMovesToTheAccountsArchiveMailbox() async throws {
        try await withHarness { h in
            let result = try await h.service.archiveMessages(ids: [mid(accA, "orig2@x"), mid(accA, "a1@x")])
            #expect(result.outcomes.map(\.status) == [.verified, .unchanged])
            #expect(h.calls(.archiveMessage).count == 1)
            #expect(
                h.calls(.archiveMessage).first?.parameters[1] == .list([.string(accA), .list([.string("Archive")])]))
        }
    }

    @Test func archiveFailsForAnAccountWithoutAnArchiveMailbox() async throws {
        try await withHarness { h in
            let id = mid(local1, "loc1@x")
            let result = try await h.service.archiveMessages(ids: [id])
            #expect(result.outcomes.first?.error == .notFound(id: "archive mailbox of account \(local1)"))
            #expect(h.calls.isEmpty)
        }
    }

    // trashMessages
    @Test func trashMovesToTheAccountsTrash() async throws {
        try await withHarness { h in
            let result = try await h.service.trashMessages(ids: [mid(accA, "orig2@x"), mid(accA, "t1@x")])
            #expect(result.outcomes.map(\.status) == [.verified, .unchanged])
            #expect(h.calls(.trashMessage).count == 1)
            #expect(h.calls(.trashMessage).first?.parameters[1] == .list([.string(accA), .list([.string("Trash")])]))
        }
    }

    @Test func trashWithoutATrashMailboxUsesMailsOwn() async throws {
        try await withHarness { h in
            let result = try await h.service.trashMessages(ids: [mid(local1, "loc1@x")])
            #expect(result.outcomes.map(\.status) == [.verified])
            let call = try #require(h.calls(.trashMessage).first)
            #expect(call.parameters[0] == .list([.string(""), .list([.string("Notes")]), .string("loc1@x")]))
            #expect(call.parameters[1] == .list([]))
        }
    }

    @Test func trashInReadOnlyModeNeverCallsMail() async throws {
        try await withHarness(settings: policy(readOnly: true)) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.trashMessages(ids: [mid(accA, "orig2@x")])
            }
            #expect(h.calls.isEmpty)
        }
    }
}
