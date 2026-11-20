import Foundation
import MailModel
import MailPolicy
import MailScripting
import Testing

@testable import MailService

@Suite struct SendTests {
    let draft = mid(accA, "d1@x")
    let sendOn = policy(send: true)

    @Test func sendIsRefusedWhileTheSendPolicyIsOff() async throws {
        try await withHarness { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "send_disabled")) {
                _ = try await h.service.requestSend(draftID: draft)
            }
            #expect(h.calls.isEmpty)
            #expect(await h.audit.outcomes(.requestSend) == [.denied])
        }
    }

    @Test func sendIsRefusedInReadOnlyModeAndOutsideTheAllowlist() async throws {
        try await withHarness(settings: policy(send: true, readOnly: true)) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.requestSend(draftID: draft)
            }
            #expect(h.calls.isEmpty)
        }
        try await withHarness(settings: policy(send: true, allowlist: [local1])) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "account_not_allowed")) {
                _ = try await h.service.requestSend(draftID: draft)
            }
            #expect(h.calls.isEmpty)
        }
    }

    @Test func requestSendReadsTheDraftBackAndWaitsForTheHostApp() async throws {
        try await withHarness(settings: sendOn) { h in
            let status = try await h.service.requestSend(draftID: draft)
            #expect(status.state == .pendingConfirmation && status.draftID == draft)
            #expect(status.draftDigest.count == 64)
            #expect(status.recipients == [Address(name: nil, email: "bob@example.net")])
            #expect(h.calls.map(\.handler) == [.readMessage])
            let same = try await h.service.sendStatus(confirmationID: status.confirmationID)
            #expect(same.state == .pendingConfirmation)
        }
    }

    @Test func confirmSendRereadsTheDraftSendsItAndRecordsTheResult() async throws {
        try await withHarness(settings: sendOn) { h in
            let pending = try await h.service.requestSend(draftID: draft)
            let status = try await h.service.confirmSend(confirmationID: pending.confirmationID)
            #expect(status.state == .sent && status.confirmationID == pending.confirmationID)
            #expect(h.calls.map(\.handler) == [.readMessage, .readMessage, .composeNew])
            let send = try #require(h.calls(.composeNew).first)
            #expect(send.parameters[8] == .string("send"))
            #expect(send.parameters[2] == .list([pair(nil, "bob@example.net")]))
            #expect(send.parameters[5] == .string("Draft subject") && send.parameters[6] == .string("Draft body"))
            #expect(send.parameters[9] == .list([.string(accA), .list([.string("Drafts")]), .string("d1@x")]))
            #expect(h.refreshes == 1)
            #expect(try await h.service.sendStatus(confirmationID: pending.confirmationID).state == .sent)
            await #expect(throws: MailServiceError.policyDenied(reason: "confirmation is sent")) {
                _ = try await h.service.confirmSend(confirmationID: pending.confirmationID)
            }
            #expect(h.calls(.composeNew).count == 1)
        }
    }

    @Test func aDraftEditedAfterTheRequestDeclinesTheConfirmationAndSendsNothing() async throws {
        try await withHarness(settings: sendOn) { h in
            let pending = try await h.service.requestSend(draftID: draft)
            h.state.fixtures.withLock { $0["d1@x"]?.body = "Changed after the request" }
            await #expect(
                throws: MailServiceError.policyDenied(reason: "draft changed after the confirmation was requested")
            ) {
                _ = try await h.service.confirmSend(confirmationID: pending.confirmationID)
            }
            #expect(h.calls(.composeNew).isEmpty)
            #expect(try await h.service.sendStatus(confirmationID: pending.confirmationID).state == .declined)
        }
    }

    @Test func trustedRecipientsSendWithoutTheDialog() async throws {
        try await withHarness(settings: policy(send: true, trusted: ["example.net"])) { h in
            let status = try await h.service.requestSend(draftID: draft)
            #expect(status.state == .sent)
            #expect(h.calls.map(\.handler) == [.readMessage, .composeNew])
            #expect(h.calls(.composeNew).first?.parameters[8] == .string("send"))
        }
    }

    /// A reply draft is sent as a reply to its original so threading survives (In-Reply-To, References).
    @Test func aReplyDraftIsSentAsAReplyToItsOriginal() async throws {
        try await withHarness(settings: policy(send: true, trusted: ["example.net"])) { h in
            h.state.fixtures.withLock {
                $0["d1@x"]?.headers = "Subject: Re: Hello one\nIn-Reply-To:\n <orig1@x>\nReferences: <orig1@x>\n"
                $0["d1@x"]?.body = "Yes.\n\nOn a day, Alice wrote:\n> Hello"
            }
            let status = try await h.service.requestSend(draftID: draft)
            #expect(status.state == .sent)
            #expect(h.calls(.composeNew).isEmpty)
            let reply = try #require(h.calls(.composeReply).first)
            #expect(reply.parameters[0] == .list([.string(accA), .list([.string("INBOX")]), .string("orig1@x")]))
            #expect(reply.parameters[2] == .string("Yes.\n\nOn a day, Alice wrote:\n> Hello"))
            #expect(reply.parameters[4] == .string("send"))
            #expect(reply.parameters[7] == .bool(false))
            #expect(reply.parameters[8] == .list([.list([pair(nil, "bob@example.net")]), .list([]), .list([])]))
        }
    }

    @Test func aReplyToAMessageOutsideTheIndexIsSentAsNew() async throws {
        try await withHarness(settings: policy(send: true, trusted: ["example.net"])) { h in
            h.state.fixtures.withLock { $0["d1@x"]?.headers = "In-Reply-To: <unknown@elsewhere>\n" }
            let status = try await h.service.requestSend(draftID: draft)
            #expect(status.state == .sent)
            #expect(h.calls(.composeReply).isEmpty && h.calls(.composeNew).count == 1)
        }
    }

    @Test func inReplyToParsing() {
        #expect(AppleMailWriteService.inReplyTo("From: a\nin-reply-to: <x@y>\n") == "x@y")
        #expect(AppleMailWriteService.inReplyTo("In-Reply-To:\r\n\t<folded@y>\r\n") == "folded@y")
        #expect(AppleMailWriteService.inReplyTo("Subject: none\n") == nil)
        #expect(AppleMailWriteService.inReplyTo("In-Reply-To: <>\n") == nil)
    }

    @Test func aMixedRecipientListStillNeedsTheDialog() async throws {
        try await withHarness(settings: policy(send: true, trusted: ["example.net"])) { h in
            h.state.fixtures.withLock { $0["d1@x"]?.to = [pair(nil, "bob@example.net"), pair(nil, "eve@other.test")] }
            let status = try await h.service.requestSend(draftID: draft)
            #expect(status.state == .pendingConfirmation)
            #expect(h.calls(.composeNew).isEmpty)
        }
    }

    @Test func aSendMailDoesNotConfirmIsRecordedAsFailed() async throws {
        let notSent: Override = { _ in .list([.string("sent"), .bool(false), .null, .null]) }
        try await withHarness(
            settings: policy(send: true, trusted: ["example.net"]), overrides: [.composeNew: notSent]
        ) { h in
            let status = try await h.service.requestSend(draftID: draft)
            #expect(status.state == .failed)
            #expect(
                status.error == .verificationFailed(id: draft, reason: "Mail did not report the send as successful"))
        }
    }

    @Test func attachmentsAreReattachedFromTheFolderAndCoveredByTheDigest() async throws {
        try await withHarness(settings: sendOn) { h in
            h.state.fixtures.withLock { $0["d1@x"]?.attachments = ["report.pdf"] }
            let first = try await h.service.requestSend(draftID: draft)
            let confirmed = try await h.service.confirmSend(confirmationID: first.confirmationID)
            #expect(confirmed.state == .sent)
            #expect(h.calls(.composeNew).first?.parameters[7] == .list([.string(h.folder + "/report.pdf")]))
        }
    }

    @Test func aSameNameSameSizeSwapBetweenRequestAndConfirmDeclinesTheSend() async throws {
        try await withHarness(settings: sendOn) { h in
            h.state.fixtures.withLock { $0["d1@x"]?.attachments = ["report.pdf"] }
            let pending = try await h.service.requestSend(draftID: draft)
            // "pdf" -> "PDF": same name, same size, different bytes.
            try Data("PDF".utf8).write(to: URL(fileURLWithPath: h.folder + "/report.pdf"))
            await #expect(
                throws: MailServiceError.policyDenied(reason: "draft changed after the confirmation was requested")
            ) {
                _ = try await h.service.confirmSend(confirmationID: pending.confirmationID)
            }
            #expect(h.calls(.composeNew).isEmpty)
            #expect(try await h.service.sendStatus(confirmationID: pending.confirmationID).state == .declined)
        }
    }

    @Test func aSwapAfterTheConfirmationButBeforeDeliveryIsRefusedAndRecordedFailed() async throws {
        try await withHarness(settings: policy(send: true, trusted: ["example.net"])) { h in
            h.state.fixtures.withLock { $0["d1@x"]?.attachments = ["report.pdf"] }
            let path = h.folder + "/report.pdf"
            // The trusted-recipient path confirms inside requestSend; swap the file right after that audit entry.
            await h.audit.onAppend { entry in
                if entry.operation == .confirmSend, entry.outcome == .confirmed {
                    try? Data("PDF".utf8).write(to: URL(fileURLWithPath: path))
                }
            }
            let status = try await h.service.requestSend(draftID: draft)
            #expect(status.state == .failed)
            #expect(status.error == .policyDenied(reason: "attachment changed after the confirmation was requested"))
            #expect(h.calls(.composeNew).isEmpty && h.calls(.composeReply).isEmpty)
            #expect(try await h.service.sendStatus(confirmationID: status.confirmationID).state == .failed)
        }
    }

    @Test func aDraftWithAnAttachmentOutsideTheFolderIsRefused() async throws {
        try await withHarness(settings: sendOn) { h in
            h.state.fixtures.withLock { $0["d1@x"]?.attachments = ["secret.txt"] }
            await #expect(throws: MailServiceError.policyDenied(reason: "attachment path rejected: not_found")) {
                _ = try await h.service.requestSend(draftID: draft)
            }
            #expect(h.calls.map(\.handler) == [.readMessage])
        }
    }

    @Test func sendRefusesANonDraftAndUnknownConfirmations() async throws {
        try await withHarness(settings: sendOn) { h in
            await #expect(
                throws: MailServiceError.invalidArgument(
                    field: "draft_id", reason: "message is not in a drafts mailbox")
            ) {
                _ = try await h.service.requestSend(draftID: mid(accA, "orig1@x"))
            }
            await #expect(throws: MailServiceError.notFound(id: "cfm_missing")) {
                _ = try await h.service.sendStatus(confirmationID: "cfm_missing")
            }
            await #expect(throws: MailServiceError.notFound(id: "cfm_missing")) {
                _ = try await h.service.confirmSend(confirmationID: "cfm_missing")
            }
            #expect(h.calls.isEmpty)
        }
    }
}

/// Decision 0017: the app's dialog gets the same safe content as the direct-mode dialog, field by field.
@Suite struct ConfirmationPromptTests {
    @Test func promptCarriesSafeFieldsAndTheDigest() throws {
        let draft = DraftSnapshot(
            draftID: "d1", accountID: "A", from: "me@example.com",
            to: (1...12).map { Address(name: nil, email: "p\($0)@example.com") },
            cc: [Address(name: nil, email: "c@example.com")], subject: "Hi\u{202E}there\nnext",
            body: String(repeating: "x", count: 600),
            attachments: [AttachmentSnapshot(name: "a.pdf", size: 2_048, sha256: String(repeating: "c", count: 64))])
        let expires = Date(timeIntervalSince1970: 1_800_000_000)
        let prompt = try #require(ConfirmationDialog.prompt(for: draft, confirmationID: "cfm_9", expiresAt: expires))
        #expect(prompt.digest == (try draft.digest()))
        #expect(prompt.to.count == 11 && prompt.to.last == "+2 more")
        #expect(prompt.cc == ["c@example.com"] && prompt.bcc.isEmpty)
        #expect(!prompt.subject.contains("\u{202E}") && !prompt.subject.contains("\n"))
        #expect(prompt.attachments == ["a.pdf (2.0 KB)"])
        #expect(prompt.bodyExcerpt.count == 500 && prompt.bodyTruncated)
        #expect(prompt.confirmationID == "cfm_9" && prompt.expiresAt == expires)
    }
}
