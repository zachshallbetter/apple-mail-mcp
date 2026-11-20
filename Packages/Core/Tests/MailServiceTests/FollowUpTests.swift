import Foundation
import MailIndex
import MailModel
import MailPolicy
import MailScripting
import Testing

@testable import MailService

let snoozedURL = base + "Snoozed"
let sentURL = base + "Sent%20Messages"

/// A message in a conversation, dated relative to the harness clock.
func threadItem(
    row: Int64, url: String, header: String, root: String, from: String, secondsFromNow: Double, subject: String
) -> IngestItem {
    let text =
        "Message-ID: <\(header)>\r\nFrom: \(from)\r\nTo: me@example.com\r\nSubject: \(subject)\r\n"
        + "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nBody\r\n"
    return IngestItem(
        source: SourceMessage(
            rowID: row, mailboxURL: url, messageIDHeader: "<\(header)>", subject: subject,
            from: Address(name: nil, email: from), to: [Address(name: nil, email: "me@example.com")],
            dateReceived: Date(timeIntervalSince1970: 1_800_000_000 + secondsFromNow), read: true,
            conversationRootMessageID: "<\(root)>"),
        payload: .rfc822(Array(text.utf8)))
}

/// Decision 0022: follow-ups change no mail; a snooze is confirmed, moves mail to Snoozed and back at its time.
@Suite struct FollowUpTests {
    // MARK: Follow-ups

    @Test func followUpIsWaitingThenDueThenAnswered() async throws {
        try await withHarness { h in
            _ = try await h.store.ingest([
                threadItem(
                    row: 30, url: sentURL, header: "ask@x", root: "ask@x", from: "me@example.com",
                    secondsFromNow: -3_600, subject: "Lease question")
            ])
            let due = h.clock.now().addingTimeInterval(86_400)
            let set = try await h.service.setFollowUp(
                FollowUpRequest(threadID: mid(accA, "ask@x"), due: due, note: "Chase the landlord"))
            #expect(set.state == .waiting && set.subject.text == "Lease question" && set.reminderID == nil)
            #expect(set.id.hasPrefix("fup_") && set.id.count == 36)
            #expect(h.calls.isEmpty)

            h.clock.advance(86_401)
            let dueNow = try await h.service.listFollowUps()
            #expect(dueNow.followUps.map(\.state) == [.due])

            _ = try await h.store.ingest([
                threadItem(
                    row: 31, url: inboxURL, header: "answer@x", root: "ask@x", from: "landlord@example.com",
                    secondsFromNow: 90_000, subject: "Re: Lease question")
            ])
            let answered = try await h.service.listFollowUps()
            #expect(answered.followUps.map(\.state) == [.answered])
            #expect(await h.audit.outcomes(.setFollowUp) == [.verified])
        }
    }

    @Test func remindAddsAReminderAndCancelRemovesIt() async throws {
        try await withHarness { h in
            let due = h.clock.now().addingTimeInterval(3_600)
            let set = try await h.service.setFollowUp(
                FollowUpRequest(threadID: mid(accA, "orig1@x"), due: due, remind: true))
            #expect(set.reminderID == "x-apple-reminder://R1")
            let call = try #require(h.calls(.createReminder).first)
            #expect(call.parameters[0] == .string("Follow up: Hello one"))
            #expect(call.parameters[1].stringValue?.hasPrefix("message://%3Corig1@x%3E") == true)
            #expect(call.parameters[2] == .int(3_600))

            #expect(try await h.service.cancelFollowUp(id: set.id).status == .verified)
            #expect(h.calls(.deleteReminder).first?.parameters == [.string("x-apple-reminder://R1")])
            let left = try await h.service.listFollowUps()
            #expect(left.followUps.isEmpty)
            await #expect(throws: MailServiceError.notFound(id: set.id)) {
                _ = try await h.service.cancelFollowUp(id: set.id)
            }
        }
    }

    @Test func invalidFollowUpsAreRefusedAndReadOnlyDenies() async throws {
        try await withHarness { h in
            let thread = mid(accA, "orig1@x")
            for request in [
                FollowUpRequest(threadID: thread, due: h.clock.now().addingTimeInterval(-1)),
                FollowUpRequest(threadID: thread, due: h.clock.now().addingTimeInterval(400 * 86_400)),
                FollowUpRequest(threadID: thread, due: h.clock.now().addingTimeInterval(60), note: "a\u{0}b"),
            ] {
                await #expect(throws: MailServiceError.self) { _ = try await h.service.setFollowUp(request) }
            }
            await #expect(throws: MailServiceError.notFound(id: "msg_nothing")) {
                _ = try await h.service.setFollowUp(
                    FollowUpRequest(threadID: "msg_nothing", due: h.clock.now().addingTimeInterval(60)))
            }
        }
        try await withHarness(settings: policy(readOnly: true)) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.setFollowUp(
                    FollowUpRequest(threadID: mid(accA, "orig1@x"), due: h.clock.now().addingTimeInterval(60)))
            }
            #expect(await h.audit.outcomes(.setFollowUp) == [.denied])
        }
    }

    // MARK: Snooze

    private func snoozeReady(_ h: Harness) async throws {
        // The Snoozed mailbox already exists in the index, as it does after the first snooze in an account.
        _ = try await h.store.ingest([ingestItem(row: 40, url: snoozedURL, header: "s0@x", subject: "Already snoozed")])
    }

    @Test func snoozeWaitsForConfirmationThenMovesAndComesBack() async throws {
        try await withHarness { h in
            try await snoozeReady(h)
            let id = mid(accA, "orig1@x")
            let until = h.clock.now().addingTimeInterval(7_200)
            let pending = try await h.service.requestSnooze(SnoozeRequest(ids: [id], until: until))
            #expect(pending.state == .pendingConfirmation && h.calls.isEmpty)
            let prompt = try #require(await h.service.snoozePrompt(confirmationID: pending.confirmationID))
            #expect(prompt.messages == ["alice@example.com — Hello one"] && prompt.until == until)

            let applied = try #require(await h.service.applySnooze(confirmationID: pending.confirmationID))
            #expect(applied.state == .applied && applied.outcomes.map(\.status) == [.verified])
            let move = try #require(h.calls(.moveMessage).first)
            #expect(move.parameters[1] == .list([.string(accA), .list([.string("Snoozed")])]))
            let snoozed = try await h.service.listSnoozed()
            #expect(snoozed.map(\.state) == [.snoozed] && snoozed.first?.subject.text == "Hello one")
            #expect(await h.audit.outcomes(.snoozeMessages) == [.pending, .verified])

            // Mail has moved it: the index sees it in Snoozed.
            _ = try await h.store.ingest([ingestItem(row: 1, url: snoozedURL, header: "orig1@x", subject: "Hello one")])
            #expect(await h.service.returnDueSnoozes().isEmpty)
            h.clock.advance(7_201)
            let returned = await h.service.returnDueSnoozes()
            #expect(returned.map(\.status) == [.verified])
            let back = try #require(h.calls(.moveMessage).last)
            #expect(back.parameters[1] == .list([.string(accA), .list([.string("INBOX")])]))
            // Marked unread in Snoozed, where the index has it, then moved back.
            let unread = try #require(h.calls(.setState).last)
            #expect(unread.parameters[1] == .bool(false) && unread.parameters[2] == .null)
            #expect(unread.parameters[0].listValue?[1] == .list([.string("Snoozed")]))
            let order = h.calls.map(\.handler).suffix(2)
            #expect(Array(order) == [.setState, .moveMessage])
            let after = try await h.service.listSnoozed()
            #expect(after.map(\.state) == [.returned])
            #expect(await h.service.returnDueSnoozes().isEmpty)
        }
    }

    @Test func aMessageMovedOutOfSnoozedIsLeftWhereItIs() async throws {
        try await withHarness { h in
            try await snoozeReady(h)
            let id = mid(accA, "orig2@x")
            let pending = try await h.service.requestSnooze(
                SnoozeRequest(ids: [id], until: h.clock.now().addingTimeInterval(600)))
            _ = await h.service.applySnooze(confirmationID: pending.confirmationID)
            // The index still has it in the Inbox: someone moved it back before its time.
            h.clock.advance(601)
            let moves = h.calls(.moveMessage).count
            #expect(await h.service.returnDueSnoozes().map(\.status) == [.unchanged])
            #expect(h.calls(.moveMessage).count == moves)
            let listed = try await h.service.listSnoozed()
            #expect(listed.map(\.state) == [.movedAway])
        }
    }

    @Test func gmailCopiesSnoozeTheInboxCopy() async throws {
        try await withHarness { h in
            try await snoozeReady(h)
            let pending = try await h.service.requestSnooze(
                SnoozeRequest(ids: [mid(accA, "orig3@x")], until: h.clock.now().addingTimeInterval(600)))
            _ = await h.service.applySnooze(confirmationID: pending.confirmationID)
            let move = try #require(h.calls(.moveMessage).first)
            #expect(move.parameters[0].listValue?[1] == .list([.string("INBOX")]))
        }
    }

    @Test func declinedOrExpiredSnoozesMoveNothing() async throws {
        try await withHarness { h in
            let first = try await h.service.requestSnooze(
                SnoozeRequest(ids: [mid(accA, "orig1@x")], until: h.clock.now().addingTimeInterval(600)))
            await h.service.declineSnooze(confirmationID: first.confirmationID)
            #expect(await h.service.applySnooze(confirmationID: first.confirmationID) == nil)
            let declined = try await h.service.snoozeStatus(confirmationID: first.confirmationID)
            #expect(declined.state == .declined)

            let second = try await h.service.requestSnooze(
                SnoozeRequest(ids: [mid(accA, "orig2@x")], until: h.clock.now().addingTimeInterval(7_200)))
            h.clock.advance(PolicySettings.defaultConfirmationTimeout + 1)
            #expect(await h.service.snoozePrompt(confirmationID: second.confirmationID) == nil)
            let expired = try await h.service.snoozeStatus(confirmationID: second.confirmationID)
            #expect(expired.state == .expired)
            #expect(h.calls(.moveMessage).isEmpty)
        }
    }

    @Test func invalidSnoozesAreRefused() async throws {
        try await withHarness { h in
            let id = mid(accA, "orig1@x")
            for request in [
                SnoozeRequest(ids: [], until: h.clock.now().addingTimeInterval(600)),
                SnoozeRequest(ids: [id, id], until: h.clock.now().addingTimeInterval(600)),
                SnoozeRequest(ids: [id], until: h.clock.now().addingTimeInterval(30)),
                SnoozeRequest(ids: [id], until: h.clock.now().addingTimeInterval(400 * 86_400)),
            ] {
                await #expect(throws: MailServiceError.self) { _ = try await h.service.requestSnooze(request) }
            }
        }
        try await withHarness(settings: policy(readOnly: true)) { h in
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.requestSnooze(
                    SnoozeRequest(ids: [mid(accA, "orig1@x")], until: h.clock.now().addingTimeInterval(600)))
            }
        }
    }

    @Test func snoozeDigestCoversTimeAndPlaces() throws {
        let until = Date(timeIntervalSince1970: 1_800_000_600)
        let a = try AppleMailWriteService.snoozeDigest(until: until, targets: [("m1", "b1"), ("m2", "b2")])
        #expect(a == (try AppleMailWriteService.snoozeDigest(until: until, targets: [("m1", "b1"), ("m2", "b2")])))
        #expect(a != (try AppleMailWriteService.snoozeDigest(until: until, targets: [("m2", "b2"), ("m1", "b1")])))
        #expect(
            a != (try AppleMailWriteService.snoozeDigest(until: until + 60, targets: [("m1", "b1"), ("m2", "b2")])))
        #expect(a.count == 64)
    }
}

/// The store keeps follow-ups and snoozes apart from the index.
@Suite struct TimedActionStoreTests {
    @Test func followUpsAndSnoozesRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("timed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("actions.sqlite").path
        let store = try TimedActionStore(path: path)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try await store.addFollowUp(
            .init(
                id: "fup_b", threadID: "t", messageID: "m", accountID: "a", setAt: now, due: now + 20, note: nil,
                reminderID: "r"))
        try await store.addFollowUp(
            .init(
                id: "fup_a", threadID: "t", messageID: "m", accountID: "a", setAt: now, due: now + 10, note: "n",
                reminderID: nil))
        let rows = try await store.followUps()
        #expect(rows.map(\.id) == ["fup_a", "fup_b"])
        #expect(try await store.removeFollowUp(id: "fup_a")?.note == "n")
        #expect(try await store.removeFollowUp(id: "fup_a") == nil)

        try await store.addSnoozes([
            .init(
                messageID: "m1", accountID: "a", snoozedMailboxID: "s", returnMailboxID: "i", until: now + 5,
                state: .snoozed, createdAt: now),
            .init(
                messageID: "m2", accountID: "a", snoozedMailboxID: "s", returnMailboxID: "i", until: now + 50,
                state: .snoozed, createdAt: now),
        ])
        let due = try await store.dueSnoozes(at: now + 10)
        #expect(due.map(\.messageID) == ["m1"])
        try await store.settleSnooze(messageID: "m1", state: .returned)
        let none = try await store.dueSnoozes(at: now + 10)
        #expect(none.isEmpty)
        // A second open of the same file keeps everything.
        let reopened = try TimedActionStore(path: path)
        let kept = try await reopened.snoozes()
        #expect(Set(kept.map(\.state)) == [.returned, .snoozed])
    }
}
