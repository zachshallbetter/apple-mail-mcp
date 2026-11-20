import Foundation
import MailModel
import Testing

@testable import MailIndex

/// A thread whose latest message is the user's (in Sent) and old enough is awaiting a reply; one with a newer reply,
/// one too recent, and one outside the window are not.
@Suite struct AwaitingReplyTests {
    private func item(
        _ row: Int64, mailbox: String, header: String, root: String?, subject: String, daysAgo: Double
    ) -> IngestItem {
        let received = Date().addingTimeInterval(-daysAgo * 86_400)
        let spec = Spec(
            rowID: row, mailbox: mailbox, messageID: header, subject: subject,
            from: (name: nil, email: "me@alpha.test"), to: ["you@example.com"], body: subject, received: received,
            root: root)
        return spec.item
    }

    @Test func findsOnlyThreadsWaitingOnSomeoneElse() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            _ = try await store.ingest([
                item(1, mailbox: alphaSent, header: "w1@x", root: "w1@x", subject: "Waiting five days", daysAgo: 5),
                item(2, mailbox: alphaSent, header: "a1@x", root: "a1@x", subject: "Answered", daysAgo: 6),
                item(3, mailbox: alphaInbox, header: "a2@x", root: "a1@x", subject: "Re: Answered", daysAgo: 4),
                item(4, mailbox: alphaSent, header: "r1@x", root: "r1@x", subject: "Too recent", daysAgo: 1),
                item(5, mailbox: alphaSent, header: "o1@x", root: "o1@x", subject: "Too old", daysAgo: 60),
                item(6, mailbox: alphaInbox, header: "i1@x", root: "i1@x", subject: "Inbound only", daysAgo: 5),
            ])
            let service = makeService(store)
            let found = try await service.findAwaitingReply(AwaitingReplyRequest(days: 3, withinDays: 30))
            #expect(found.map(\.subject.text) == ["Waiting five days"])
            let wider = try await service.findAwaitingReply(AwaitingReplyRequest(days: 0, withinDays: 90))
            #expect(Set(wider.map(\.subject.text)) == ["Waiting five days", "Too recent", "Too old"])
        }
    }

    @Test func invalidRequestsAreRefused() async throws {
        try await withTemporaryDirectory { dir in
            let service = makeService(try makeStore(in: dir))
            await #expect(throws: MailServiceError.self) {
                _ = try await service.findAwaitingReply(AwaitingReplyRequest(days: 10, withinDays: 5))
            }
            await #expect(throws: MailServiceError.self) {
                _ = try await service.findAwaitingReply(AwaitingReplyRequest(limit: 0))
            }
        }
    }
}
