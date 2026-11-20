import Foundation
import MailModel
import Testing

@testable import MailScripting

/// One test per MailWriteService operation: the right handler is called with the right parameters, and what Mail
/// reports is decoded.
@Suite struct OperationTests {
    // createDraft
    @Test func createDraftCallsComposeNewSave() async throws {
        let to = [Address(name: "Ann", email: "ann@example.com")]
        let (bridge, executor) = makeBridge { _ in
            savedResult(snapshotValue(subject: "S", to: [pairValue("Ann", "ann@example.com")], body: "B"))
        }
        let result = try await bridge.composeNew(
            DraftInput(accountID: "ACC-1", to: to, subject: "S", body: "B"), disposition: .save)
        let call = try #require(executor.calls.first)
        #expect(call.handler == .composeNew)
        #expect(call.timeoutSeconds == 30)
        #expect(call.parameters[8] == .string("save"))
        #expect(call.parameters[9] == .list([]) && call.parameters[10] == .list([]))
        #expect(result.draft?.subject == "S")
        #expect(result.draft?.to == to)
        #expect(result.draft?.messageIDHeader == "draft-1@example.com")
        #expect(result.sent == nil)
    }

    // updateDraft
    @Test func updateDraftReplacesAndReportsDiscard() async throws {
        let old = MessageRef(
            messageIDHeader: "old@example.com", mailbox: MailboxRef(accountID: "ACC-1", path: ["Drafts"]))
        let (bridge, executor) = makeBridge { _ in
            savedResult(snapshotValue(header: "new@example.com"), discarded: true)
        }
        let result = try await bridge.composeNew(
            DraftInput(subject: "S"), disposition: .save, replacing: old, trash: trashMailbox)
        let call = try #require(executor.calls.first)
        #expect(call.parameters[9] == .list([.string("ACC-1"), stringList(["Drafts"]), .string("old@example.com")]))
        #expect(call.parameters[10] == trashMailbox.scriptValue)
        #expect(result.replacedDraftDiscarded == true)
        #expect(result.draft?.messageIDHeader == "new@example.com")
    }

    // createReplyDraft
    @Test func replyDraftCallsComposeReply() async throws {
        let (bridge, executor) = makeBridge { _ in savedResult(snapshotValue()) }
        _ = try await bridge.composeReply(
            to: sampleRef, replyAll: true, body: "thanks", attachmentPaths: ["/a/b.txt"], disposition: .save)
        let call = try #require(executor.calls.first)
        #expect(call.handler == .composeReply)
        #expect(call.parameters[0] == sampleRef.scriptValue)
        #expect(call.parameters[0] == .list([.string("ACC-1"), stringList(["INBOX"]), .string("orig-1@example.com")]))
        #expect(
            Array(call.parameters[1...4]) == [
                .bool(true), .string("thanks"), stringList(["/a/b.txt"]), .string("save"),
            ])
    }

    // list_accounts addresses (decision 0016)
    @Test func accountAddressesDecodePerAccount() async throws {
        let (bridge, executor) = makeBridge { _ in
            .list([
                .string("ok"),
                .list([
                    .list([.string("ACC-1"), stringList(["a@example.com", "b@example.com"])]),
                    .list([.string("ACC-2"), .list([])]),
                ]),
            ])
        }
        let addresses = try await bridge.accountAddresses()
        #expect(addresses == ["ACC-1": ["a@example.com", "b@example.com"], "ACC-2": []])
        #expect(executor.calls.first?.handler == .accountAddresses && executor.calls.first?.parameters == [])
    }

    @Test func accountAddressesRejectAnUnexpectedShape() async {
        let (bridge, _) = makeBridge { _ in .list([.string("ok"), .list([.string("ACC-1")])]) }
        await #expect(throws: MailServiceError.internalError(reason: "account addresses returned an unexpected shape"))
        {
            _ = try await bridge.accountAddresses()
        }
    }

    // createForwardDraft
    @Test func forwardDraftCallsComposeForward() async throws {
        let (bridge, executor) = makeBridge { _ in savedResult(snapshotValue()) }
        _ = try await bridge.composeForward(
            sampleRef, to: [Address(name: nil, email: "bob@example.com")], body: "fyi", includeAttachments: false,
            disposition: .save)
        let call = try #require(executor.calls.first)
        #expect(call.handler == .composeForward)
        #expect(call.parameters[1] == .list([pairValue(nil, "bob@example.com")]))
        #expect(Array(call.parameters[2...4]) == [.string("fyi"), .bool(false), .string("save")])
    }

    // createRedirectDraft
    @Test func redirectDraftCallsComposeRedirect() async throws {
        let (bridge, executor) = makeBridge { _ in savedResult(snapshotValue()) }
        _ = try await bridge.composeRedirect(
            sampleRef, to: [Address(name: nil, email: "carol@example.com")], disposition: .save)
        let call = try #require(executor.calls.first)
        #expect(call.handler == .composeRedirect)
        #expect(call.parameters[1] == .list([pairValue(nil, "carol@example.com")]))
        #expect(call.parameters[2] == .string("save"))
    }

    // requestSend / send
    @Test func sendUsesSendDispositionAndReportsResult() async throws {
        let (bridge, executor) = makeBridge { _ in .list([.string("sent"), .bool(true), .null, .bool(true)]) }
        let result = try await bridge.composeNew(
            DraftInput(to: [Address(name: nil, email: "a@example.com")], subject: "S"), disposition: .send,
            replacing: sampleRef, trash: nil)
        #expect(executor.calls.first?.parameters[8] == .string("send"))
        #expect(result.sent == true)
        #expect(result.draft == nil)
        #expect(result.replacedDraftDiscarded == true)
    }

    @Test func sendReportedFalseIsNotSuccess() async throws {
        let (bridge, _) = makeBridge { _ in .list([.string("sent"), .bool(false), .null, .null]) }
        let result = try await bridge.composeNew(DraftInput(), disposition: .send)
        #expect(result.sent == false)
    }

    // discardDraft
    @Test func discardDraftMovesToTrash() async throws {
        let (bridge, executor) = makeBridge { _ in relocationResult(before: 0, after: 1, remaining: 0) }
        let back = try await bridge.discardDraft(sampleRef, trash: trashMailbox)
        #expect(executor.calls.first?.handler == .discardDraft)
        #expect(executor.calls.first?.parameters[1] == trashMailbox.scriptValue)
        #expect(WriteVerifier.moveOutcome(id: "m", readBack: back).status == .verified)
    }

    // moveMessages
    @Test func moveCallsMoveHandler() async throws {
        let (bridge, executor) = makeBridge { _ in relocationResult(before: 0, after: 1, remaining: 0, library: 77) }
        let back = try await bridge.moveMessage(sampleRef, to: archiveMailbox)
        let call = try #require(executor.calls.first)
        #expect(call.handler == .moveMessage)
        #expect(call.parameters[1] == archiveMailbox.scriptValue)
        #expect(
            back == RelocationReadBack(destinationBefore: 0, destinationAfter: 1, remainingInSource: 0, libraryID: 77))
    }

    // copyMessages
    @Test func copyCallsCopyHandler() async throws {
        let (bridge, executor) = makeBridge { _ in relocationResult(before: 0, after: 1, remaining: 1) }
        let back = try await bridge.copyMessage(sampleRef, to: archiveMailbox)
        #expect(executor.calls.first?.handler == .copyMessage)
        #expect(WriteVerifier.copyOutcome(id: "m", readBack: back).status == .verified)
    }

    // setMessageState
    @Test func setStateSendsMissingValueForUnchangedFields() async throws {
        let (bridge, executor) = makeBridge { _ in
            .list([
                .string("ok"), flagsValue(read: false, flagged: false, index: -1, junk: false),
                flagsValue(read: true, flagged: true, index: 2, junk: false),
            ])
        }
        let back = try await bridge.setState(sampleRef, change: MessageStateChange(read: true, flagColor: 2))
        let call = try #require(executor.calls.first)
        #expect(call.handler == .setState)
        #expect(Array(call.parameters[1...4]) == [.bool(true), .null, .int(2), .null])
        #expect(back.after == MessageFlags(read: true, flagged: true, flagColor: 2, junk: false))
        #expect(back.before.flagColor == nil)
    }

    @Test func setStateRejectsBadColourAndContradiction() async {
        let (bridge, executor) = makeBridge()
        await #expect(throws: MailServiceError.invalidArgument(field: "flag_color", reason: "must be 0 through 6")) {
            try await bridge.setState(sampleRef, change: MessageStateChange(flagColor: 7))
        }
        await #expect(throws: MailServiceError.self) {
            try await bridge.setState(sampleRef, change: MessageStateChange(flagged: false, flagColor: 1))
        }
        #expect(executor.calls.isEmpty)
    }

    // archiveMessages
    @Test func archiveCallsArchiveHandlerWithResolvedMailbox() async throws {
        let (bridge, executor) = makeBridge { _ in relocationResult(before: 0, after: 1, remaining: 0) }
        _ = try await bridge.archiveMessage(sampleRef, archive: archiveMailbox)
        #expect(executor.calls.first?.handler == .archiveMessage)
        #expect(executor.calls.first?.parameters[1] == archiveMailbox.scriptValue)
    }

    // trashMessages
    @Test func trashCallsTrashHandlerAndDefaultsToTopLevelTrash() async throws {
        let (bridge, executor) = makeBridge { _ in relocationResult(before: 0, after: 1, remaining: 0) }
        _ = try await bridge.trashMessage(sampleRef, trash: nil)
        #expect(executor.calls.first?.handler == .trashMessage)
        #expect(executor.calls.first?.parameters[1] == .list([]))
    }

    // createMailbox
    @Test func createMailboxCallsMakeMailbox() async throws {
        let (bridge, executor) = makeBridge { _ in .list([.string("ok"), .list([.int(0), .int(0)])]) }
        let back = try await bridge.createMailbox(MailboxRef(accountID: "ACC-1", path: ["Projects", "Alpha"]))
        #expect(executor.calls.first?.handler == .makeMailbox)
        #expect(executor.calls.first?.parameters[0] == .list([.string("ACC-1"), stringList(["Projects", "Alpha"])]))
        #expect(back == MailboxReadBack(totalCount: 0, unreadCount: 0))
    }

    @Test func createMailboxRejectsSeparatorAndEmptyNames() async {
        let (bridge, executor) = makeBridge()
        await #expect(throws: MailServiceError.self) {
            try await bridge.createMailbox(MailboxRef(accountID: "A", path: ["a/b"]))
        }
        await #expect(throws: MailServiceError.self) {
            try await bridge.createMailbox(MailboxRef(accountID: "A", path: [""]))
        }
        await #expect(throws: MailServiceError.self) {
            try await bridge.createMailbox(MailboxRef(accountID: "A", path: []))
        }
        #expect(executor.calls.isEmpty)
    }

    // renameMailbox
    @Test func renameMailboxCallsRenameHandler() async throws {
        let (bridge, executor) = makeBridge { _ in .list([.string("ok"), .list([.int(5), .int(2)])]) }
        let back = try await bridge.renameMailbox(MailboxRef(accountID: "ACC-1", path: ["Old"]), newName: "New")
        #expect(executor.calls.first?.handler == .renameMailbox)
        #expect(executor.calls.first?.parameters[1] == .string("New"))
        #expect(back == MailboxReadBack(totalCount: 5, unreadCount: 2))
        await #expect(throws: MailServiceError.self) {
            try await bridge.renameMailbox(MailboxRef(accountID: "ACC-1", path: ["Old"]), newName: "a/b")
        }
    }

    // deleteMailbox
    @Test func deleteMailboxCallsDeleteHandler() async throws {
        let (bridge, executor) = makeBridge { _ in .list([.string("ok")]) }
        try await bridge.deleteMailbox(MailboxRef(accountID: "ACC-1", path: ["Empty"]))
        #expect(executor.calls.first?.handler == .deleteMailbox)
    }

    @Test func deleteNonEmptyMailboxIsPolicyDenied() async {
        let (bridge, _) = makeBridge { _ in .list([.string("not_empty"), .int(3), .int(0)]) }
        await #expect(throws: MailServiceError.self) {
            try await bridge.deleteMailbox(MailboxRef(accountID: "ACC-1", path: ["Full"]))
        }
        do throws(MailServiceError) {
            try await bridge.deleteMailbox(MailboxRef(accountID: "ACC-1", path: ["Full"]))
        } catch {
            guard case .policyDenied = error else {
                Issue.record("wrong error \(error)")
                return
            }
        }
    }

    // read-back read
    @Test func readMessageDecodesSnapshot() async throws {
        let (bridge, executor) = makeBridge { _ in
            .list([
                .string("ok"), snapshotValue(header: "<h@x>", attachments: ["a.pdf"], headers: "In-Reply-To: <o@x>"),
            ])
        }
        let snapshot = try await bridge.readMessage(sampleRef)
        #expect(executor.calls.first?.handler == .readMessage)
        #expect(snapshot.messageIDHeader == "h@x")
        #expect(snapshot.attachmentNames == ["a.pdf"])
    }

    // typed not_found / ambiguous
    @Test func statusesMapToTypedErrors() async {
        func check(_ status: String, expect: MailServiceError) async {
            let (bridge, _) = makeBridge { _ in .list([.string(status)]) }
            do throws(MailServiceError) {
                _ = try await bridge.moveMessage(sampleRef, to: archiveMailbox)
                Issue.record("no error for \(status)")
            } catch { #expect(error == expect, "status \(status)") }
        }
        await check("not_found", expect: .notFound(id: "msg-1"))
        await check("mailbox_not_found", expect: .notFound(id: "mbx-inbox"))
        await check("target_not_found", expect: .notFound(id: "mbx-archive"))
        await check("ambiguous", expect: .ambiguous(id: "msg-1", candidateMailboxIDs: ["mbx-inbox"]))
        await check("surprise", expect: .internalError(reason: "unexpected status surprise"))
    }

    @Test func composeStatusesMapToTypedErrors() async {
        func check(_ result: ScriptValue, expect: MailServiceError) async {
            let (bridge, _) = makeBridge { _ in result }
            do throws(MailServiceError) {
                _ = try await bridge.composeReply(
                    to: sampleRef, replyAll: false, body: "", attachmentPaths: [], disposition: .save,
                    replacing: MessageRef(messageIDHeader: "d", mailbox: sourceMailbox, id: "draft-9"))
                Issue.record("no error")
            } catch { #expect(error == expect) }
        }
        await check(.list([.string("not_found")]), expect: .notFound(id: "msg-1"))
        await check(.list([.string("replace_not_found")]), expect: .notFound(id: "draft-9"))
        await check(
            .list([.string("replace_ambiguous")]), expect: .ambiguous(id: "draft-9", candidateMailboxIDs: ["mbx-inbox"])
        )
        await check(
            .list([.string("attachment_missing"), .int(2)]),
            expect: .invalidArgument(field: "attachment_paths", reason: "file 2 does not exist or is unreadable"))
        await check(
            .list([.string("draft_not_located"), .bool(false), .null, .null]),
            expect: .verificationFailed(id: "msg-1", reason: "saved draft not found in Drafts"))
        await check(.list([.string("trash_not_found")]), expect: .notFound(id: "trash"))
    }

    @Test func senderRefusalsMapToInvalidArgument() async {
        for (status, reason) in [
            ("from_requires_account", "a sender address needs an account_id"),
            ("from_not_allowed", "not an address of the chosen account"),
        ] {
            let (bridge, _) = makeBridge { _ in .list([.string(status)]) }
            do throws(MailServiceError) {
                _ = try await bridge.composeNew(
                    DraftInput(accountID: "acc", from: "x@y.z", to: [Address(name: nil, email: "a@b.c")]),
                    disposition: .save)
                Issue.record("no error")
            } catch { #expect(error == .invalidArgument(field: "from", reason: reason)) }
        }
    }

    @Test func malformedResultsAreInternalErrors() async {
        for bad: ScriptValue in [.null, .string("ok"), .list([]), .list([.int(1)])] {
            let (bridge, _) = makeBridge { _ in bad }
            await #expect(throws: MailServiceError.self) { try await bridge.readMessage(sampleRef) }
        }
    }
}
