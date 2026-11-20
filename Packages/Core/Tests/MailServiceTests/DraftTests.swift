import Foundation
import MailModel
import MailPolicy
import MailScripting
import Testing

@testable import MailService

@Suite struct DraftTests {
    let bob = Address(name: nil, email: "bob@example.net")

    // createDraft
    @Test func createDraftSavesVerifiesAndAudits() async throws {
        try await withHarness { h in
            let result = try await h.service.createDraft(
                DraftInput(accountID: accA, to: [bob], subject: "Hi", body: "Hello"))
            #expect(result.verification.allMatch)
            #expect(result.draft.id == mid(accA, "new1@mail.test"))
            #expect(result.draft.accountID == accA)
            #expect(result.draft.subject.text == "Hi")
            #expect(h.calls(.composeNew).count == 1)
            #expect(h.refreshes == 1)
            #expect(await h.audit.outcomes(.createDraft) == [.allowed, .verified])
        }
    }

    @Test func createDraftAcceptsAttachmentFromFolder() async throws {
        try await withHarness { h in
            let path = h.folder + "/notes.txt"
            let result = try await h.service.createDraft(
                DraftInput(accountID: accA, to: [bob], subject: "S", body: "B", attachmentPaths: [path]))
            #expect(result.verification.attachmentsMatch)
            #expect(h.calls(.composeNew).first?.parameters[7] == .list([.string(path)]))
        }
    }

    @Test func createDraftRejectsAttachmentOutsideFolderWithoutCallingMail() async throws {
        try await withHarness { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "attachment path rejected: outside_folder")) {
                _ = try await h.service.createDraft(
                    DraftInput(accountID: accA, to: [bob], subject: "S", body: "B", attachmentPaths: ["/etc/hosts"]))
            }
            #expect(h.calls.isEmpty)
            #expect(await h.audit.outcomes(.createDraft) == [.allowed, .denied])
        }
    }

    @Test func createDraftInReadOnlyModeNeverCallsMail() async throws {
        try await withHarness(settings: policy(readOnly: true)) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.createDraft(DraftInput(accountID: accA, to: [bob], subject: "S"))
            }
            #expect(h.calls.isEmpty && h.refreshes == 0)
            let entry = await h.audit.entries.first
            #expect(entry?.outcome == .denied && entry?.reason == .readOnly)
        }
    }

    @Test func createDraftNeedsAnAccountWhenAllowlistIsSet() async throws {
        try await withHarness(settings: policy(allowlist: [accA])) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "account_unspecified")) {
                _ = try await h.service.createDraft(DraftInput(to: [bob], subject: "S"))
            }
            #expect(h.calls.isEmpty)
        }
    }

    @Test func createDraftReportsReadBackMismatchAsVerificationFailure() async throws {
        let wrong: Override = { call in
            .list([
                .string("saved"), .bool(false),
                snapshotValue(header: "bad@x", subject: "Wrong", to: call.parameters[2].listValue ?? [], body: "B"),
                .null,
            ])
        }
        try await withHarness(overrides: [.composeNew: wrong]) { h in
            await #expect(
                throws: MailServiceError.verificationFailed(id: "bad@x", reason: "read-back differs: subject")
            ) { _ = try await h.service.createDraft(DraftInput(accountID: accA, to: [bob], subject: "S", body: "B")) }
            let entries = await h.audit.entries
            #expect(entries.map(\.outcome) == [.allowed, .failed])
            #expect(entries.last?.reason == .verificationFailed)
            #expect(h.refreshes == 1)
        }
    }

    @Test func createDraftDoesNotCallMailWhenTheAuditWriteFails() async throws {
        try await withHarness { h in
            await h.audit.setFailing(true)
            await #expect(throws: MailServiceError.internalError(reason: "audit log unavailable")) {
                _ = try await h.service.createDraft(DraftInput(accountID: accA, to: [bob], subject: "S"))
            }
            #expect(h.calls.isEmpty)
        }
    }

    // updateDraft
    @Test func updateDraftReplacesTheOldDraftAndMergesFields() async throws {
        try await withHarness { h in
            let result = try await h.service.updateDraft(
                id: mid(accA, "d1@x"), patch: DraftPatch(subject: "New subject"))
            #expect(result.verification.allMatch)
            #expect(result.draft.subject.text == "New subject")
            #expect(h.calls.map(\.handler) == [.readMessage, .composeNew])
            let compose = try #require(h.calls(.composeNew).first)
            #expect(compose.parameters[5] == .string("New subject"))
            #expect(compose.parameters[6] == .string("Draft body"))
            #expect(compose.parameters[2] == .list([pair(nil, "bob@example.net")]))
            #expect(compose.parameters[9] == .list([.string(accA), .list([.string("Drafts")]), .string("d1@x")]))
            #expect(compose.parameters[10] == .list([.string(accA), .list([.string("Trash")])]))
            #expect(await h.audit.outcomes(.updateDraft) == [.allowed, .verified])
        }
    }

    @Test func updateDraftRefusesAMessageThatIsNotADraft() async throws {
        try await withHarness { h in
            await #expect(
                throws: MailServiceError.invalidArgument(
                    field: "draft_id", reason: "message is not in a drafts mailbox")
            ) { _ = try await h.service.updateDraft(id: mid(accA, "orig1@x"), patch: DraftPatch(body: "x")) }
            #expect(h.calls.isEmpty)
        }
    }

    @Test func updateDraftReportsAnUndiscardedOldDraft() async throws {
        let kept: Override = { call in
            let p = call.parameters
            return .list([
                .string("saved"), .bool(false),
                snapshotValue(
                    header: "n@x", subject: p[5].stringValue ?? "", to: p[2].listValue ?? [],
                    body: p[6].stringValue ?? ""), .bool(false),
            ])
        }
        try await withHarness(overrides: [.composeNew: kept]) { h in
            await #expect(
                throws: MailServiceError.verificationFailed(
                    id: "n@x", reason: "the previous draft was not moved to Trash")
            ) { _ = try await h.service.updateDraft(id: mid(accA, "d1@x"), patch: DraftPatch(subject: "S")) }
        }
    }

    @Test func updateDraftKeepsAttachmentsMailAlreadyHolds() async throws {
        try await withHarness { h in
            h.state.fixtures.withLock { $0["d1@x"]?.attachments = ["report.pdf"] }
            let result = try await h.service.updateDraft(id: mid(accA, "d1@x"), patch: DraftPatch(body: "More"))
            #expect(result.verification.attachmentsMatch)
            #expect(h.calls(.composeNew).first?.parameters[7] == .list([.string(h.folder + "/report.pdf")]))
        }
    }

    // createReplyDraft
    @Test func replyDraftIsVerifiedWithThreadingHeaders() async throws {
        try await withHarness { h in
            let result = try await h.service.createReplyDraft(
                messageID: mid(accA, "orig2@x"), mailboxID: nil, replyAll: true, body: "Thanks", attachmentPaths: [])
            #expect(result.verification.threadingHeadersMatch == true && result.verification.allMatch)
            let call = try #require(h.calls(.composeReply).first)
            #expect(call.parameters[0] == .list([.string(accA), .list([.string("INBOX")]), .string("orig2@x")]))
            #expect(call.parameters[1] == .bool(true))
        }
    }

    @Test func replyDraftRefusesAnAmbiguousMessage() async throws {
        try await withHarness { h in
            let id = mid(accA, "orig3@x")
            let candidates = [bid(accA, inboxURL), bid(accA, allMailURL)].sorted()
            await #expect(throws: MailServiceError.ambiguous(id: id, candidateMailboxIDs: candidates)) {
                _ = try await h.service.createReplyDraft(
                    messageID: id, mailboxID: nil, replyAll: false, body: "x", attachmentPaths: [])
            }
            #expect(h.calls.isEmpty)
            let named = try await h.service.createReplyDraft(
                messageID: id, mailboxID: bid(accA, allMailURL), replyAll: false, body: "x", attachmentPaths: [])
            #expect(named.verification.allMatch)
        }
    }

    @Test func replyDraftWithoutThreadingHeadersFailsVerification() async throws {
        let unthreaded: Override = { call in
            .list([
                .string("saved"), .bool(false),
                snapshotValue(
                    header: "r@x", subject: "Re: x", to: [pair(nil, "alice@example.com")],
                    body: (call.parameters[2].stringValue ?? "") + " quoted",
                    source: plainSource(call.parameters[2].stringValue ?? "")), .null,
            ])
        }
        try await withHarness(overrides: [.composeReply: unthreaded]) { h in
            await #expect(
                throws: MailServiceError.verificationFailed(id: "r@x", reason: "read-back differs: threading headers")
            ) {
                _ = try await h.service.createReplyDraft(
                    messageID: mid(accA, "orig2@x"), mailboxID: nil, replyAll: false, body: "Hi", attachmentPaths: [])
            }
        }
    }

    /// A reply whose saved text appears only quoted names text placement in the error, not a blank list.
    @Test func replyDraftWithQuotedTextNamesTextPlacement() async throws {
        let quoted: Override = { call in
            let body = call.parameters[2].stringValue ?? ""
            return .list([
                .string("saved"), .bool(false),
                snapshotValue(
                    header: "q@x", subject: "Re: x", to: [pair(nil, "alice@example.com")], body: body,
                    headers: "In-Reply-To: <orig2@x>\nReferences: <orig2@x>\n", source: plainSource("> " + body)),
                .null,
            ])
        }
        try await withHarness(overrides: [.composeReply: quoted]) { h in
            await #expect(
                throws: MailServiceError.verificationFailed(id: "q@x", reason: "read-back differs: text placement")
            ) {
                _ = try await h.service.createReplyDraft(
                    messageID: mid(accA, "orig2@x"), mailboxID: nil, replyAll: false, body: "Hi", attachmentPaths: [])
            }
        }
    }

    // createForwardDraft
    @Test func forwardDraftChecksTheOriginalAttachmentsCameAlong() async throws {
        try await withHarness { h in
            let result = try await h.service.createForwardDraft(
                messageID: mid(accA, "orig1@x"), mailboxID: nil, to: [bob], body: "FYI", includeAttachments: true)
            #expect(result.verification.attachmentsMatch && result.verification.allMatch)
            #expect(h.calls(.composeForward).first?.parameters[3] == .bool(true))
        }
    }

    @Test func forwardDraftThatDroppedAttachmentsFailsVerification() async throws {
        let dropped: Override = { call in
            .list([
                .string("saved"), .bool(false),
                snapshotValue(
                    header: "f@x", subject: "Fwd: x", to: call.parameters[1].listValue ?? [],
                    body: (call.parameters[2].stringValue ?? "") + " forwarded",
                    source: plainSource(call.parameters[2].stringValue ?? "")), .null,
            ])
        }
        try await withHarness(overrides: [.composeForward: dropped]) { h in
            await #expect(
                throws: MailServiceError.verificationFailed(id: "f@x", reason: "read-back differs: attachments")
            ) {
                _ = try await h.service.createForwardDraft(
                    messageID: mid(accA, "orig1@x"), mailboxID: nil, to: [bob], body: "FYI", includeAttachments: true)
            }
        }
    }

    // createRedirectDraft
    @Test func redirectDraftIsVerified() async throws {
        try await withHarness { h in
            let result = try await h.service.createRedirectDraft(
                messageID: mid(accA, "orig1@x"), mailboxID: nil, to: [bob])
            #expect(result.verification.recipientsMatch)
            #expect(h.calls(.composeRedirect).first?.parameters[1] == .list([pair(nil, "bob@example.net")]))
        }
    }

    @Test func redirectDraftIsDeniedForAnAccountOutsideTheAllowlist() async throws {
        try await withHarness(settings: policy(allowlist: [local1])) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "account_not_allowed")) {
                _ = try await h.service.createRedirectDraft(messageID: mid(accA, "orig2@x"), mailboxID: nil, to: [bob])
            }
            #expect(h.calls.isEmpty)
            #expect(await h.audit.outcomes(.createRedirectDraft) == [.denied])
        }
    }

    // discardDraft
    @Test func discardDraftMovesItToTrash() async throws {
        try await withHarness { h in
            let outcome = try await h.service.discardDraft(id: mid(accA, "d1@x"))
            #expect(outcome == WriteOutcome(id: mid(accA, "d1@x"), status: .verified))
            let call = try #require(h.calls(.discardDraft).first)
            #expect(call.parameters[1] == .list([.string(accA), .list([.string("Trash")])]))
            #expect(await h.audit.outcomes(.discardDraft) == [.allowed, .verified])
        }
    }

    @Test func discardDraftRefusesANonDraftAndReportsUnverifiedMoves() async throws {
        let stayed: Override = { _ in relocation(before: 0, after: 0, remaining: 1) }
        try await withHarness(overrides: [.discardDraft: stayed]) { h in
            await #expect(
                throws: MailServiceError.invalidArgument(
                    field: "draft_id", reason: "message is not in a drafts mailbox")
            ) {
                _ = try await h.service.discardDraft(id: mid(accA, "orig1@x"))
            }
            #expect(h.calls.isEmpty)
            let outcome = try await h.service.discardDraft(id: mid(accA, "d1@x"))
            #expect(outcome.status == .unverified)
            #expect(await h.audit.outcomes(.discardDraft) == [.allowed, .unverified])
        }
    }
}
